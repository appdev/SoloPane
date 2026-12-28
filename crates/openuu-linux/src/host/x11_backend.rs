//! Native X11 Host backend (targeting Linux Mint 22.3 Cinnamon & all Xorg desktops).
//! Supports BOTH:
//! 1. Full-Screen Host (`XGetImage` / `XRandR` + `XFixes` cursor sync + `XTest` input)
//! 2. Single-App Window Mode:
//!    - EWMH `_NET_CLIENT_LIST_STACKING`, `_NET_WM_PID`, `WM_CLASS`, `_NET_WM_NAME`
//!    - `_GTK_FRAME_EXTENTS` client-side shadow cropping & click coordinate compensation
//!    - `XCompositeRedirectWindow(Automatic)` + `XCompositeNameWindowPixmap` off-screen capture
//!      (cleanly captures windows even when occluded behind other desktop windows!)
//!    - Automatic unminimize-on-attach so minimized windows resume rendering
//!    - Dynamic `WM_TRANSIENT_FOR` dialog & `override_redirect` popup/right-click menu tracking
//!    - Remote window resize (`ResizeWindowRequest` & Snug `MobileViewportRequest`), focus, close
//!    - `XTest` hardware key/mouse/wheel injection + dynamic X11 keysym remap for CJK `TextCommitEvent`!

use std::collections::{HashMap, HashSet};
use std::sync::Mutex;

use x11rb::connection::Connection;
use x11rb::protocol::composite::{self, ConnectionExt as _, Redirect};
use x11rb::protocol::randr::ConnectionExt as _;
use x11rb::protocol::xfixes::ConnectionExt as _;
use x11rb::protocol::xproto::{
    Atom, AtomEnum, ClientMessageEvent, ConfigureWindowAux, ConnectionExt as _, EventMask,
    ImageFormat, InputFocus, MapState, Window, CLIENT_MESSAGE_EVENT,
};
use x11rb::protocol::xtest::ConnectionExt as _;
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;

use crate::host::displays::HostDisplay;
use crate::host::platform::{CapturedBgrxFrame, HostWindowSnapshot};
use crate::i18n::tr;
use crate::models::MAX_FULL_DESKTOP_DISPLAYS;
use crate::host::wayland_portal::unicode_to_xkb_keysym;
use crate::keycode::{cg_keycode_to_x11_keycode, normalize_host_modifiers_for_linux};

x11rb::atom_manager! {
    pub Atoms: AtomsCookie {
        _NET_CLIENT_LIST,
        _NET_CLIENT_LIST_STACKING,
        _NET_ACTIVE_WINDOW,
        _NET_CLOSE_WINDOW,
        _NET_WM_NAME,
        _NET_WM_PID,
        _NET_WM_STATE,
        _NET_WM_STATE_HIDDEN,
        _NET_WM_STATE_FULLSCREEN,
        _NET_WM_STATE_MAXIMIZED_VERT,
        _NET_WM_STATE_MAXIMIZED_HORZ,
        _NET_WM_WINDOW_TYPE,
        _NET_WM_WINDOW_TYPE_DESKTOP,
        _NET_WM_WINDOW_TYPE_DOCK,
        _NET_WM_WINDOW_TYPE_DIALOG,
        _NET_WM_WINDOW_TYPE_MENU,
        _NET_WM_WINDOW_TYPE_DROPDOWN_MENU,
        _NET_WM_WINDOW_TYPE_POPUP_MENU,
        _NET_WM_WINDOW_TYPE_TOOLTIP,
        _NET_WM_WINDOW_TYPE_COMBO,
        _NET_WM_WINDOW_TYPE_UTILITY,
        _GTK_FRAME_EXTENTS,
        WM_CLIENT_LEADER,
        UTF8_STRING,
        GTK_APPLICATION_ID,
    }
}

struct X11Inner {
    conn: RustConnection,
    root: Window,
    atoms: Atoms,
    redirected_windows: HashSet<Window>,
    composite_available: bool,
    scratch_keycode: u8,
}

pub struct X11HostBackend {
    inner: Mutex<X11Inner>,
}

impl X11HostBackend {
    pub fn connect() -> Result<Self, String> {
        let (conn, screen_num) =
            x11rb::connect(None).map_err(|e| format!("X11 connect failed: {e}"))?;
        let screen = &conn.setup().roots[screen_num];
        let root = screen.root;
        let atoms = Atoms::new(&conn)
            .map_err(|e| format!("X11 atoms cookie failed: {e}"))?
            .reply()
            .map_err(|e| format!("X11 atoms reply failed: {e}"))?;

        let composite_available = composite::query_version(&conn, 0, 4)
            .ok()
            .and_then(|c| c.reply().ok())
            .is_some();

        let _ = conn.xfixes_query_version(5, 0);
        let scratch_keycode = find_scratch_keycode(&conn).unwrap_or(247);

        Ok(Self {
            inner: Mutex::new(X11Inner {
                conn,
                root,
                atoms,
                redirected_windows: HashSet::new(),
                composite_available,
                scratch_keycode,
            }),
        })
    }

    pub fn screen_dimensions(&self) -> Result<(u32, u32), String> {
        let g = self.inner.lock().map_err(|_| "lock poisoned".to_string())?;
        let geom = g
            .conn
            .get_geometry(g.root)
            .map_err(|e| e.to_string())?
            .reply()
            .map_err(|e| e.to_string())?;
        Ok((geom.width.max(1) as u32, geom.height.max(1) as u32))
    }

    /// Connected displays, primary first and then from left to right. Empty when the server cannot be asked.
    pub fn displays(&self) -> Vec<HostDisplay> {
        let Ok((root_w, root_h)) = self.screen_dimensions() else {
            return Vec::new();
        };
        let mut found = self.randr_monitors().unwrap_or_default();
        if found.len() > 1 {
            found.sort_by_key(|(primary, d)| (!primary, d.x, d.y));
            found.truncate(MAX_FULL_DESKTOP_DISPLAYS as usize);
            return found.into_iter().map(|(_, d)| d).collect();
        }
        // Virtual servers may report no monitor at all, or one smaller than the desktop.
        let name = found
            .pop()
            .map(|(_, d)| d.name)
            .unwrap_or_else(|| tr("屏幕", "Display").to_string());
        vec![HostDisplay { name, x: 0, y: 0, width: root_w, height: root_h }]
    }

    fn randr_monitors(&self) -> Option<Vec<(bool, HostDisplay)>> {
        let g = self.inner.lock().ok()?;
        let reply = g.conn.randr_get_monitors(g.root, true).ok()?.reply().ok()?;
        let mut out: Vec<(bool, HostDisplay)> = Vec::new();
        for m in reply.monitors {
            let display = HostDisplay {
                name: g
                    .conn
                    .get_atom_name(m.name)
                    .ok()
                    .and_then(|c| c.reply().ok())
                    .map(|r| String::from_utf8_lossy(&r.name).into_owned())
                    .unwrap_or_default(),
                x: m.x.into(),
                y: m.y.into(),
                width: m.width.into(),
                height: m.height.into(),
            };
            // Mirrored outputs cover the same area and count as one display.
            let mirrored = out.iter().any(|(_, d)| {
                (d.x, d.y, d.width, d.height) == (display.x, display.y, display.width, display.height)
            });
            if !mirrored && display.width >= 16 && display.height >= 16 {
                out.push((m.primary, display));
            }
        }
        Some(out)
    }

    /// Captures one part of the X11 root desktop as BGRx pixels.
    pub fn capture_area(&self, area: &HostDisplay) -> Result<CapturedBgrxFrame, String> {
        let g = self.inner.lock().map_err(|_| "lock poisoned".to_string())?;
        let w = area.width & !1;
        let h = area.height & !1;
        if w < 16 || h < 16 {
            return Err("display too small".to_string());
        }
        let img = g
            .conn
            .get_image(
                ImageFormat::Z_PIXMAP,
                g.root,
                area.x as i16,
                area.y as i16,
                w as u16,
                h as u16,
                !0,
            )
            .map_err(|e| e.to_string())?
            .reply()
            .map_err(|e| e.to_string())?;

        let bgrx = normalize_zpixmap_to_bgrx(&img.data, img.depth, w, h);
        Ok(CapturedBgrxFrame {
            width: w,
            height: h,
            bgrx,
        })
    }

    /// Lists all managed top-level windows plus any active `override_redirect` popups/menus
    /// belonging to `tracked_pids` (if non-empty).
    pub fn list_windows(&self, tracked_pids: &HashSet<u32>) -> Result<Vec<HostWindowSnapshot>, String> {
        let g = self.inner.lock().map_err(|_| "lock poisoned".to_string())?;
        let conn = &g.conn;
        let atoms = &g.atoms;

        let mut list = read_window_array_prop(conn, g.root, atoms._NET_CLIENT_LIST_STACKING);
        if list.is_empty() {
            list = read_window_array_prop(conn, g.root, atoms._NET_CLIENT_LIST);
        }

        let mut out = Vec::new();
        let mut known_set = HashSet::new();
        let mut main_by_pid: HashMap<u32, u32> = HashMap::new();
        let mut main_by_leader: HashMap<u32, u32> = HashMap::new();

        for (z_idx, &win) in list.iter().enumerate() {
            known_set.insert(win);
            if let Some(snap) = inspect_managed_window(conn, g.root, atoms, win, z_idx as u32) {
                if snap.kind == 0 {
                    if snap.pid > 0 {
                        main_by_pid.insert(snap.pid, snap.window_id);
                    }
                    if let Some(leader) = read_u32_prop(conn, win, atoms.WM_CLIENT_LEADER) {
                        if leader > 0 {
                            main_by_leader.insert(leader, snap.window_id);
                        }
                    }
                }
                out.push(snap);
            }
        }

        // Resolve parent_window_id for managed dialogs whose WM_TRANSIENT_FOR wasn't set directly
        for item in &mut out {
            if item.kind != 0 && item.parent_window_id == 0 && item.pid > 0 {
                if let Some(&parent_wid) = main_by_pid.get(&item.pid) {
                    if parent_wid != item.window_id {
                        item.parent_window_id = parent_wid;
                    }
                }
            }
        }

        // Scan mapped `override_redirect` children of root (context menus, combo dropdowns, tooltips)
        if !tracked_pids.is_empty() {
            if let Ok(tree_cookie) = conn.query_tree(g.root) {
                if let Ok(tree) = tree_cookie.reply() {
                    let mut z_extra = out.len() as u32;
                    for child in tree.children {
                        if known_set.contains(&child) {
                            continue;
                        }
                        if let Some(pop) = inspect_override_redirect_popup(
                            conn,
                            g.root,
                            atoms,
                            child,
                            tracked_pids,
                            &main_by_pid,
                            &main_by_leader,
                            z_extra,
                        ) {
                            z_extra += 1;
                            out.push(pop);
                        }
                    }
                }
            }
        }

        Ok(out)
    }

    /// Captures a single X11 window off-screen via `XComposite` (cropping `_GTK_FRAME_EXTENTS`
    /// CSD shadow borders so the streamed window has crisp, exact borders).
    pub fn capture_window(&self, window_id: u32) -> Result<CapturedBgrxFrame, String> {
        let mut g = self.inner.lock().map_err(|_| "lock poisoned".to_string())?;
        let win = window_id as Window;

        if g.composite_available && !g.redirected_windows.contains(&win) {
            if g.conn
                .composite_redirect_window(win, Redirect::AUTOMATIC)
                .is_ok()
            {
                let _ = g.conn.flush();
                g.redirected_windows.insert(win);
            }
        }

        let geom = g
            .conn
            .get_geometry(win)
            .map_err(|e| format!("get_geometry({win}) failed: {e}"))?
            .reply()
            .map_err(|e| format!("get_geometry reply failed: {e}"))?;

        let (ext_l, ext_r, ext_t, ext_b) = read_gtk_frame_extents(&g.conn, win, g.atoms._GTK_FRAME_EXTENTS);
        let crop_x = ext_l.max(0) as i16;
        let crop_y = ext_t.max(0) as i16;
        let vis_w = ((geom.width as i32 - ext_l - ext_r).max(16) as u32) & !1;
        let vis_h = ((geom.height as i32 - ext_t - ext_b).max(16) as u32) & !1;

        // Try off-screen XComposite pixmap first so occluded windows capture cleanly
        if g.composite_available {
            if let Ok(pixmap) = g.conn.generate_id() {
                if g.conn.composite_name_window_pixmap(win, pixmap).is_ok() {
                    let img_res = g
                        .conn
                        .get_image(
                            ImageFormat::Z_PIXMAP,
                            pixmap,
                            crop_x,
                            crop_y,
                            vis_w as u16,
                            vis_h as u16,
                            !0,
                        )
                        .ok()
                        .and_then(|c| c.reply().ok());
                    let _ = g.conn.free_pixmap(pixmap);
                    if let Some(img) = img_res {
                        let bgrx = normalize_zpixmap_to_bgrx(&img.data, img.depth, vis_w, vis_h);
                        return Ok(CapturedBgrxFrame {
                            width: vis_w,
                            height: vis_h,
                            bgrx,
                        });
                    }
                }
            }
        }

        // Direct drawable fallback (for non-composited X servers or unredirected popups)
        let img = g
            .conn
            .get_image(
                ImageFormat::Z_PIXMAP,
                win,
                crop_x,
                crop_y,
                vis_w as u16,
                vis_h as u16,
                !0,
            )
            .map_err(|e| format!("XGetImage({win}) failed: {e}"))?
            .reply()
            .map_err(|e| format!("XGetImage reply failed: {e}"))?;

        let bgrx = normalize_zpixmap_to_bgrx(&img.data, img.depth, vis_w, vis_h);
        Ok(CapturedBgrxFrame {
            width: vis_w,
            height: vis_h,
            bgrx,
        })
    }

    pub fn focus_and_unminimize_window(&self, window_id: u32) {
        let Ok(g) = self.inner.lock() else {
            return;
        };
        let win = window_id as Window;
        let _ = g.conn.map_window(win);
        let ev = ClientMessageEvent::new(
            32,
            win,
            g.atoms._NET_ACTIVE_WINDOW,
            [2, x11rb::CURRENT_TIME, 0, 0, 0],
        );
        let _ = g.conn.send_event(
            false,
            g.root,
            EventMask::SUBSTRUCTURE_REDIRECT | EventMask::SUBSTRUCTURE_NOTIFY,
            ev,
        );
        let _ = g
            .conn
            .set_input_focus(InputFocus::PARENT, win, x11rb::CURRENT_TIME);
        let _ = g.conn.sync();
    }

    pub fn resize_window(&self, window_id: u32, width: u32, height: u32) {
        let Ok(g) = self.inner.lock() else {
            return;
        };
        let win = window_id as Window;
        clear_maximized_state(&g.conn, g.root, &g.atoms, win);
        let (ext_l, ext_r, ext_t, ext_b) = read_gtk_frame_extents(&g.conn, win, g.atoms._GTK_FRAME_EXTENTS);
        let raw_w = (width as i32 + ext_l + ext_r).max(64) as u32;
        let raw_h = (height as i32 + ext_t + ext_b).max(48) as u32;
        let aux = ConfigureWindowAux::new().width(raw_w).height(raw_h);
        let _ = g.conn.configure_window(win, &aux);
        let _ = g.conn.flush();
    }

    pub fn move_resize_window(&self, window_id: u32, x: i32, y: i32, width: u32, height: u32) {
        let Ok(g) = self.inner.lock() else {
            return;
        };
        let win = window_id as Window;
        clear_maximized_state(&g.conn, g.root, &g.atoms, win);
        let (ext_l, ext_r, ext_t, ext_b) = read_gtk_frame_extents(&g.conn, win, g.atoms._GTK_FRAME_EXTENTS);
        let raw_x = x - ext_l;
        let raw_y = y - ext_t;
        let raw_w = (width as i32 + ext_l + ext_r).max(64) as u32;
        let raw_h = (height as i32 + ext_t + ext_b).max(48) as u32;
        let aux = ConfigureWindowAux::new()
            .x(raw_x)
            .y(raw_y)
            .width(raw_w)
            .height(raw_h);
        let _ = g.conn.configure_window(win, &aux);
        let _ = g.conn.flush();
    }

    pub fn close_window(&self, window_id: u32) {
        let Ok(g) = self.inner.lock() else {
            return;
        };
        let win = window_id as Window;
        let ev = ClientMessageEvent::new(
            32,
            win,
            g.atoms._NET_CLOSE_WINDOW,
            [x11rb::CURRENT_TIME, 2, 0, 0, 0],
        );
        let _ = g.conn.send_event(
            false,
            g.root,
            EventMask::SUBSTRUCTURE_REDIRECT | EventMask::SUBSTRUCTURE_NOTIFY,
            ev,
        );
        let _ = g.conn.flush();
    }

    /// Resolves a window-local logical coordinate `(lx, ly)` to X11 root screen `(gx, gy)`.
    pub fn window_point_to_root(&self, window_id: u32, lx: f32, ly: f32) -> Option<(i16, i16)> {
        let g = self.inner.lock().ok()?;
        let win = window_id as Window;
        let (ext_l, _, ext_t, _) = read_gtk_frame_extents(&g.conn, win, g.atoms._GTK_FRAME_EXTENTS);
        let trans = g
            .conn
            .translate_coordinates(win, g.root, (lx.round() as i16) + ext_l as i16, (ly.round() as i16) + ext_t as i16)
            .ok()?
            .reply()
            .ok()?;
        Some((trans.dst_x, trans.dst_y))
    }

    pub fn inject_mouse(&self, root_x: i16, root_y: i16, event_type: i32, wire_button: u32) {
        let Ok(g) = self.inner.lock() else {
            return;
        };
        // MOTION_NOTIFY = 6, BUTTON_PRESS = 4, BUTTON_RELEASE = 5
        let _ = g
            .conn
            .xtest_fake_input(6, 0, x11rb::CURRENT_TIME, g.root, root_x, root_y, 0);

        let x_btn: u8 = match wire_button {
            1 => 3, // Right
            2 => 2, // Middle
            _ => 1, // Left
        };
        if event_type == 1 {
            let _ = g
                .conn
                .xtest_fake_input(4, x_btn, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
        } else if event_type == 2 {
            let _ = g
                .conn
                .xtest_fake_input(5, x_btn, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
        }
        let _ = g.conn.flush();
    }

    pub fn inject_scroll(&self, root_x: i16, root_y: i16, delta_x: f32, delta_y: f32) {
        let Ok(g) = self.inner.lock() else {
            return;
        };
        let _ = g
            .conn
            .xtest_fake_input(6, 0, x11rb::CURRENT_TIME, g.root, root_x, root_y, 0);

        let steps_y = ((delta_y.abs() / 28.0).round() as i32).clamp(1, 6);
        if delta_y.abs() > 1.0 {
            let btn = if delta_y > 0.0 { 4u8 } else { 5u8 }; // 4 = Wheel Up, 5 = Wheel Down
            for _ in 0..steps_y {
                let _ = g
                    .conn
                    .xtest_fake_input(4, btn, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
                let _ = g
                    .conn
                    .xtest_fake_input(5, btn, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
        }

        let steps_x = ((delta_x.abs() / 28.0).round() as i32).clamp(1, 6);
        if delta_x.abs() > 1.0 {
            let btn = if delta_x > 0.0 { 6u8 } else { 7u8 };
            for _ in 0..steps_x {
                let _ = g
                    .conn
                    .xtest_fake_input(4, btn, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
                let _ = g
                    .conn
                    .xtest_fake_input(5, btn, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
        }
        let _ = g.conn.flush();
    }

    pub fn inject_key(&self, cg_keycode: u32, is_down: bool, wire_modifiers: u32) {
        let Some(x_kc) = cg_keycode_to_x11_keycode(cg_keycode) else {
            return;
        };
        let Ok(g) = self.inner.lock() else {
            return;
        };

        let (shift, ctrl, alt, meta) = normalize_host_modifiers_for_linux(cg_keycode, wire_modifiers);
        // X11 modifier keycodes (`evdev + 8`): Shift_L=50, Control_L=37, Alt_L=64, Super_L=133
        let is_mod_self = matches!(x_kc, 50 | 62 | 37 | 105 | 64 | 108 | 133 | 134);

        if is_down && !is_mod_self {
            if ctrl {
                let _ = g.conn.xtest_fake_input(2, 37, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
            if shift {
                let _ = g.conn.xtest_fake_input(2, 50, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
            if alt {
                let _ = g.conn.xtest_fake_input(2, 64, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
            if meta {
                let _ = g.conn.xtest_fake_input(2, 133, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
        }

        // KEY_PRESS = 2, KEY_RELEASE = 3
        let ev_type = if is_down { 2 } else { 3 };
        let _ = g
            .conn
            .xtest_fake_input(ev_type, x_kc, x11rb::CURRENT_TIME, g.root, 0, 0, 0);

        if !is_down && !is_mod_self {
            if meta {
                let _ = g.conn.xtest_fake_input(3, 133, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
            if alt {
                let _ = g.conn.xtest_fake_input(3, 64, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
            if shift {
                let _ = g.conn.xtest_fake_input(3, 50, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
            if ctrl {
                let _ = g.conn.xtest_fake_input(3, 37, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
            }
        }
        let _ = g.conn.flush();
    }

    /// Injects arbitrary UTF-8 / CJK IME text (`TextCommitEvent`):
    /// - Uses native X11 keycodes directly for characters already in the active keymap (zero `MappingNotify` race).
    /// - Dynamically binds `scratch_keycode` to Unicode keysyms (`0x01000000 | codepoint`) with synchronization
    ///   for CJK / emoji characters so target X11 clients process `MappingNotify` cleanly before `KeyPress`.
    pub fn inject_text_commit(&self, text: &str) {
        if text.is_empty() {
            return;
        }
        let Ok(g) = self.inner.lock() else {
            return;
        };
        let existing_map = query_existing_keysym_map(&g.conn);
        let kc = g.scratch_keycode;
        let mut used_scratch = false;

        for ch in text.chars() {
            let sym = unicode_to_xkb_keysym(ch) as u32;
            if let Some(&(mapped_kc, need_shift)) = existing_map.get(&sym) {
                if need_shift {
                    let _ = g.conn.xtest_fake_input(2, 50, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
                }
                let _ = g
                    .conn
                    .xtest_fake_input(2, mapped_kc, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
                let _ = g
                    .conn
                    .xtest_fake_input(3, mapped_kc, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
                if need_shift {
                    let _ = g.conn.xtest_fake_input(3, 50, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
                }
                let _ = g.conn.flush();
            } else {
                used_scratch = true;
                let syms = [sym, sym, sym, sym];
                if g.conn.change_keyboard_mapping(1, kc, 4, &syms).is_ok() {
                    let _ = g.conn.sync();
                    std::thread::sleep(std::time::Duration::from_millis(12));
                    let _ = g
                        .conn
                        .xtest_fake_input(2, kc, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
                    let _ = g
                        .conn
                        .xtest_fake_input(3, kc, x11rb::CURRENT_TIME, g.root, 0, 0, 0);
                    let _ = g.conn.sync();
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
            }
        }
        if used_scratch {
            let _ = g.conn.change_keyboard_mapping(1, kc, 4, &[0, 0, 0, 0]);
            let _ = g.conn.sync();
        }
    }
}

fn query_existing_keysym_map(conn: &RustConnection) -> HashMap<u32, (u8, bool)> {
    let mut map = HashMap::new();
    let min_kc = conn.setup().min_keycode;
    let max_kc = conn.setup().max_keycode;
    let count = max_kc.saturating_sub(min_kc).saturating_add(1);
    let Some(reply) = conn
        .get_keyboard_mapping(min_kc, count)
        .ok()
        .and_then(|c| c.reply().ok())
    else {
        return map;
    };
    let per = reply.keysyms_per_keycode as usize;
    if per == 0 {
        return map;
    }
    for kc in min_kc..=max_kc {
        let base = (kc - min_kc) as usize * per;
        if base < reply.keysyms.len() {
            let unshifted = reply.keysyms[base];
            if unshifted != 0 {
                map.entry(unshifted).or_insert((kc, false));
            }
        }
        if per >= 2 && base + 1 < reply.keysyms.len() {
            let shifted = reply.keysyms[base + 1];
            if shifted != 0 {
                map.entry(shifted).or_insert((kc, true));
            }
        }
    }
    map
}

fn find_scratch_keycode(conn: &RustConnection) -> Option<u8> {
    let min_kc = conn.setup().min_keycode;
    let max_kc = conn.setup().max_keycode;
    let count = max_kc.saturating_sub(min_kc).saturating_add(1);
    let reply = conn.get_keyboard_mapping(min_kc, count).ok()?.reply().ok()?;
    let per = reply.keysyms_per_keycode as usize;
    if per == 0 {
        return None;
    }
    for kc in (min_kc..=max_kc).rev() {
        let idx = (kc - min_kc) as usize * per;
        if idx + per <= reply.keysyms.len() && reply.keysyms[idx..idx + per].iter().all(|&s| s == 0) {
            return Some(kc);
        }
    }
    Some(max_kc)
}

fn clear_maximized_state(conn: &RustConnection, root: Window, atoms: &Atoms, win: Window) {
    let ev = ClientMessageEvent {
        response_type: CLIENT_MESSAGE_EVENT,
        format: 32,
        sequence: 0,
        window: win,
        type_: atoms._NET_WM_STATE,
        data: [
            0, // _NET_WM_STATE_REMOVE
            atoms._NET_WM_STATE_MAXIMIZED_HORZ,
            atoms._NET_WM_STATE_MAXIMIZED_VERT,
            2,
            0,
        ]
        .into(),
    };
    let _ = conn.send_event(
        false,
        root,
        EventMask::SUBSTRUCTURE_REDIRECT | EventMask::SUBSTRUCTURE_NOTIFY,
        ev,
    );
}

fn inspect_managed_window(
    conn: &RustConnection,
    root: Window,
    atoms: &Atoms,
    win: Window,
    z_order: u32,
) -> Option<HostWindowSnapshot> {
    let attrs = conn.get_window_attributes(win).ok()?.reply().ok()?;
    let geom = conn.get_geometry(win).ok()?.reply().ok()?;

    let wtypes = read_atom_array_prop(conn, win, atoms._NET_WM_WINDOW_TYPE);
    if wtypes
        .iter()
        .any(|&a| a == atoms._NET_WM_WINDOW_TYPE_DESKTOP || a == atoms._NET_WM_WINDOW_TYPE_DOCK)
    {
        return None;
    }

    let states = read_atom_array_prop(conn, win, atoms._NET_WM_STATE);
    let is_minimized =
        states.contains(&atoms._NET_WM_STATE_HIDDEN) || attrs.map_state != MapState::VIEWABLE;
    let is_fullscreen = states.contains(&atoms._NET_WM_STATE_FULLSCREEN);
    let is_maximized = states.contains(&atoms._NET_WM_STATE_MAXIMIZED_HORZ)
        && states.contains(&atoms._NET_WM_STATE_MAXIMIZED_VERT);

    let (ext_l, ext_r, ext_t, ext_b) = read_gtk_frame_extents(conn, win, atoms._GTK_FRAME_EXTENTS);
    let vis_w = (geom.width as i32 - ext_l - ext_r).max(0) as u32;
    let vis_h = (geom.height as i32 - ext_t - ext_b).max(0) as u32;
    if vis_w < 32 || vis_h < 24 {
        return None;
    }

    let trans_coords = conn
        .translate_coordinates(win, root, ext_l as i16, ext_t as i16)
        .ok()
        .and_then(|c| c.reply().ok());
    let (rx, ry) = trans_coords
        .map(|t| (t.dst_x as i32, t.dst_y as i32))
        .unwrap_or((geom.x as i32 + ext_l, geom.y as i32 + ext_t));

    let pid = read_u32_prop(conn, win, atoms._NET_WM_PID).unwrap_or(0);
    let wm_class = read_wm_class(conn, win);
    let gtk_app_id =
        read_utf8_prop(conn, win, atoms.GTK_APPLICATION_ID, atoms.UTF8_STRING).unwrap_or_default();
    let title = read_utf8_prop(conn, win, atoms._NET_WM_NAME, atoms.UTF8_STRING)
        .or_else(|| read_latin1_prop(conn, win, AtomEnum::WM_NAME.into()))
        .unwrap_or_default();

    let transient_for = read_u32_prop(conn, win, AtomEnum::WM_TRANSIENT_FOR.into()).unwrap_or(0);

    let mut kind = 0;
    if wtypes.iter().any(|&a| {
        a == atoms._NET_WM_WINDOW_TYPE_MENU
            || a == atoms._NET_WM_WINDOW_TYPE_DROPDOWN_MENU
            || a == atoms._NET_WM_WINDOW_TYPE_POPUP_MENU
            || a == atoms._NET_WM_WINDOW_TYPE_COMBO
            || a == atoms._NET_WM_WINDOW_TYPE_TOOLTIP
    }) {
        kind = 2;
    } else if transient_for != 0
        || wtypes.iter().any(|&a| {
            a == atoms._NET_WM_WINDOW_TYPE_DIALOG || a == atoms._NET_WM_WINDOW_TYPE_UTILITY
        })
    {
        kind = 1;
    }

    Some(HostWindowSnapshot {
        window_id: win,
        parent_window_id: transient_for,
        kind,
        pid,
        wm_class,
        gtk_app_id,
        title,
        x: rx,
        y: ry,
        width: vis_w,
        height: vis_h,
        frame_extents: (ext_l, ext_r, ext_t, ext_b),
        is_minimized,
        is_fullscreen,
        is_maximized,
        z_order,
    })
}

#[allow(clippy::too_many_arguments)]
fn inspect_override_redirect_popup(
    conn: &RustConnection,
    root: Window,
    atoms: &Atoms,
    win: Window,
    tracked_pids: &HashSet<u32>,
    main_by_pid: &HashMap<u32, u32>,
    main_by_leader: &HashMap<u32, u32>,
    z_order: u32,
) -> Option<HostWindowSnapshot> {
    let attrs = conn.get_window_attributes(win).ok()?.reply().ok()?;
    if !attrs.override_redirect || attrs.map_state != MapState::VIEWABLE {
        return None;
    }
    let geom = conn.get_geometry(win).ok()?.reply().ok()?;
    if geom.width < 20 || geom.height < 16 {
        return None;
    }

    let pid = read_u32_prop(conn, win, atoms._NET_WM_PID).unwrap_or(0);
    let transient = read_u32_prop(conn, win, AtomEnum::WM_TRANSIENT_FOR.into()).unwrap_or(0);
    let leader = read_u32_prop(conn, win, atoms.WM_CLIENT_LEADER).unwrap_or(0);

    let parent_id = if transient != 0 && transient != root {
        transient
    } else if leader != 0 {
        main_by_leader.get(&leader).copied().unwrap_or(0)
    } else if pid != 0 && tracked_pids.contains(&pid) {
        main_by_pid.get(&pid).copied().unwrap_or(0)
    } else {
        0
    };

    if parent_id == 0 {
        return None;
    }

    let (ext_l, ext_r, ext_t, ext_b) = read_gtk_frame_extents(conn, win, atoms._GTK_FRAME_EXTENTS);
    let vis_w = (geom.width as i32 - ext_l - ext_r).max(16) as u32;
    let vis_h = (geom.height as i32 - ext_t - ext_b).max(16) as u32;

    Some(HostWindowSnapshot {
        window_id: win,
        parent_window_id: parent_id,
        kind: 2, // Floating popup / menu
        pid,
        wm_class: read_wm_class(conn, win),
        gtk_app_id: String::new(),
        title: String::new(),
        x: geom.x as i32 + ext_l,
        y: geom.y as i32 + ext_t,
        width: vis_w,
        height: vis_h,
        frame_extents: (ext_l, ext_r, ext_t, ext_b),
        is_minimized: false,
        is_fullscreen: false,
        is_maximized: false,
        z_order,
    })
}

fn read_window_array_prop(conn: &RustConnection, win: Window, prop: Atom) -> Vec<Window> {
    conn.get_property(false, win, prop, AtomEnum::WINDOW, 0, 1024)
        .ok()
        .and_then(|c| c.reply().ok())
        .and_then(|r| r.value32().map(|it| it.collect()))
        .unwrap_or_default()
}

fn read_atom_array_prop(conn: &RustConnection, win: Window, prop: Atom) -> Vec<Atom> {
    conn.get_property(false, win, prop, AtomEnum::ATOM, 0, 64)
        .ok()
        .and_then(|c| c.reply().ok())
        .and_then(|r| r.value32().map(|it| it.collect()))
        .unwrap_or_default()
}

fn read_u32_prop(conn: &RustConnection, win: Window, prop: Atom) -> Option<u32> {
    conn.get_property(false, win, prop, AtomEnum::ANY, 0, 1)
        .ok()
        .and_then(|c| c.reply().ok())
        .and_then(|r| r.value32().and_then(|mut it| it.next()))
}

fn read_gtk_frame_extents(conn: &RustConnection, win: Window, atom: Atom) -> (i32, i32, i32, i32) {
    let vals: Vec<u32> = conn
        .get_property(false, win, atom, AtomEnum::CARDINAL, 0, 4)
        .ok()
        .and_then(|c| c.reply().ok())
        .and_then(|r| r.value32().map(|it| it.collect()))
        .unwrap_or_default();
    if vals.len() == 4 {
        (
            (vals[0] as i32).clamp(0, 120),
            (vals[1] as i32).clamp(0, 120),
            (vals[2] as i32).clamp(0, 120),
            (vals[3] as i32).clamp(0, 120),
        )
    } else {
        (0, 0, 0, 0)
    }
}

fn read_utf8_prop(conn: &RustConnection, win: Window, prop: Atom, utf8: Atom) -> Option<String> {
    let reply = conn.get_property(false, win, prop, utf8, 0, 1024).ok()?.reply().ok()?;
    if reply.value.is_empty() {
        None
    } else {
        Some(String::from_utf8_lossy(&reply.value).trim_matches('\0').to_string())
    }
}

fn read_latin1_prop(conn: &RustConnection, win: Window, prop: Atom) -> Option<String> {
    let reply = conn
        .get_property(false, win, prop, AtomEnum::STRING, 0, 1024)
        .ok()?
        .reply()
        .ok()?;
    if reply.value.is_empty() {
        None
    } else {
        Some(String::from_utf8_lossy(&reply.value).trim_matches('\0').to_string())
    }
}

fn read_wm_class(conn: &RustConnection, win: Window) -> String {
    let Ok(cookie) = conn.get_property(false, win, AtomEnum::WM_CLASS, AtomEnum::STRING, 0, 256) else {
        return String::new();
    };
    let Ok(reply) = cookie.reply() else {
        return String::new();
    };
    if reply.value.is_empty() {
        return String::new();
    }
    // WM_CLASS is "instance\0Class\0"; prefer the capitalized Class second part
    let parts: Vec<&[u8]> = reply
        .value
        .split(|&b| b == 0)
        .filter(|s| !s.is_empty())
        .collect();
    if let Some(cls) = parts.get(1).or_else(|| parts.first()) {
        String::from_utf8_lossy(cls).to_string()
    } else {
        String::new()
    }
}

fn normalize_zpixmap_to_bgrx(raw: &[u8], _depth: u8, w: u32, h: u32) -> Vec<u8> {
    let expected = (w as usize) * (h as usize) * 4;
    if raw.len() >= expected {
        let mut out = raw[..expected].to_vec();
        // Force unused X byte to 0xFF so downstream videoconvert treats alpha cleanly
        for px in out.chunks_exact_mut(4) {
            px[3] = 0xFF;
        }
        out
    } else {
        let mut out = vec![0u8; expected];
        let copy_len = raw.len().min(expected);
        out[..copy_len].copy_from_slice(&raw[..copy_len]);
        out
    }
}
