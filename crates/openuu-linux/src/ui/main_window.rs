//! Main GTK4 / Libadwaita window for OpenUU Linux: a sidebar of devices with the page of the selected
//! one next to it, plus the settings window (permissions, network, updates and link diagnostics).

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use gtk4::gdk;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;

use crate::bridge::CoreBridge;
use crate::client::device_book::DeviceBookStore;
use crate::client::proxy_window::{SessionPhase, SessionWindowController};
use crate::client::session::RemotePeerSession;
use crate::host::platform::{
    detect_host_environment, install_and_enable_gnome_extension, HostBackendKind,
};
use crate::i18n::{is_chinese, set_language, tr, AppLanguage};
use crate::models::{
    app_config_dir, DeviceProbeQuery, DeviceProbeResult, KeyboardInputMode, LinuxPrefs,
    SavedDevice, WanConfigModel,
};
use crate::ui::tray::{spawn_system_tray, TrayCommand};
use crate::ui::widgets::{adaptive_grid, dot, install_styles, section_title};

/// Trait allowing `MainWindow` to control the local Host coordinator cleanly.
pub trait HostUiController: Send + Sync {
    fn active_pin(&self) -> String;
    fn active_port(&self) -> u16;
    fn is_running(&self) -> bool;
    fn set_enabled(&self, enabled: bool) -> Result<(), String>;
    fn regenerate_pin(&self, strong: bool) -> String;
    fn set_stream_tuning(&self, target_fps: u32, dynamic_res: bool);
    fn set_lock_on_disconnect(&self, enabled: bool);
    fn set_auto_unlock_prefs(
        &self,
        enabled: bool,
        method: crate::models::AutoUnlockMethod,
        relock: bool,
    );
    fn set_peer_auto_unlock(&self, device_id: &str, allowed: bool) -> bool;
    fn save_unlock_secret(&self, password: &str) -> Result<(), String>;
    fn clear_unlock_secret(&self);
    fn has_unlock_secret(&self) -> bool;
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Selection {
    ThisMachine,
    /// ID in the device book, or of a session whose device is not saved.
    Device(String),
}

struct SidebarRow {
    id: String,
    dot: gtk4::Box,
    title: gtk4::Label,
    subtitle: gtk4::Label,
}

/// What the page of a device without a running session shows.
#[derive(Debug, Clone, PartialEq, Eq)]
struct IdleDevice {
    id: String,
    target: String,
    os: String,
    error: String,
}

struct DeviceHeader {
    title: gtk4::Label,
    chip: gtk4::Label,
    subtitle: gtk4::Label,
    host_btn: gtk4::Button,
    connect_btn: gtk4::Button,
    disconnect_btn: gtk4::Button,
    diagnose_btn: gtk4::Button,
    more_btn: gtk4::MenuButton,
    reload_item: gtk4::Button,
    edit_item: gtk4::Button,
    copy_item: gtk4::Button,
    delete_item: gtk4::Button,
}

pub struct MainWindow {
    app: gtk4::Application,
    win: adw::ApplicationWindow,
    core: Arc<CoreBridge>,
    host_ctrl: Arc<dyn HostUiController>,
    device_book: Arc<DeviceBookStore>,
    prefs: Rc<RefCell<LinuxPrefs>>,
    sessions: RefCell<HashMap<String, Rc<SessionWindowController>>>,
    online: RefCell<HashSet<String>>,
    probe_generation: Cell<u64>,
    selection: RefCell<Selection>,
    /// Set while the code changes a selection or switch itself.
    syncing: Cell<bool>,
    refresh_queued: Cell<bool>,
    /// Closed while remote windows were still open.
    parked: Cell<bool>,

    search_entry: gtk4::SearchEntry,
    device_list: gtk4::ListBox,
    device_rows: RefCell<Vec<SidebarRow>>,
    empty_btn: gtk4::Button,
    lan_section: gtk4::Box,
    lan_list: gtk4::Box,
    lan_shown: RefCell<Vec<(String, String)>>,
    host_list: gtk4::ListBox,
    host_dot: gtk4::Box,
    host_code: gtk4::Label,

    header: DeviceHeader,
    toasts: adw::ToastOverlay,
    pages: gtk4::Stack,
    device_slot: gtk4::Box,
    idle_shown: RefCell<Option<IdleDevice>>,

    code_label: gtk4::Label,
    pin_label: gtk4::Label,
    pin_revealed: Cell<bool>,
    host_status_label: gtk4::Label,
    discover_sw: gtk4::Switch,
    lock_sw: gtk4::Switch,
    trusted_list_box: gtk4::ListBox,
    perm_summary_label: gtk4::Label,
}

impl MainWindow {
    pub fn build(
        app: &gtk4::Application,
        core: Arc<CoreBridge>,
        host_ctrl: Arc<dyn HostUiController>,
        prefs: LinuxPrefs,
    ) -> Rc<Self> {
        install_styles();
        let _ = core.start_discovery();
        let snap = core.identity_snapshot();

        let win = adw::ApplicationWindow::builder()
            .application(app)
            .title(tr("串门", "SoloPane"))
            .default_width(1000)
            .default_height(680)
            .width_request(760)
            .height_request(540)
            .build();

        let search_entry = gtk4::SearchEntry::new();
        search_entry.set_placeholder_text(Some(tr("设备码 / IP / 票据", "Code / IP / ticket")));
        search_entry.set_tooltip_text(Some("Ctrl+K"));

        let device_list = gtk4::ListBox::new();
        let host_list = gtk4::ListBox::new();
        for list in [&device_list, &host_list] {
            list.add_css_class("navigation-sidebar");
            list.add_css_class("sp-sidebar");
            list.set_selection_mode(gtk4::SelectionMode::Single);
        }

        let code_label = gtk4::Label::new(None);
        code_label.add_css_class("sp-code");
        code_label.set_xalign(0.0);
        code_label.set_selectable(true);
        let pin_label = gtk4::Label::new(None);
        pin_label.add_css_class("sp-pin");
        pin_label.set_xalign(0.0);
        let host_status_label = gtk4::Label::new(None);
        host_status_label.set_xalign(0.0);
        host_status_label.set_wrap(true);
        host_status_label.add_css_class("caption");
        host_status_label.add_css_class("dim-label");

        let trusted_list_box = gtk4::ListBox::new();
        trusted_list_box.set_selection_mode(gtk4::SelectionMode::None);
        trusted_list_box.add_css_class("boxed-list");
        let perm_summary_label = gtk4::Label::new(None);
        perm_summary_label.set_xalign(0.0);
        perm_summary_label.set_wrap(true);

        let mw = Rc::new(Self {
            app: app.clone(),
            win,
            core,
            host_ctrl,
            device_book: Arc::new(DeviceBookStore::load()),
            prefs: Rc::new(RefCell::new(prefs)),
            sessions: RefCell::default(),
            online: RefCell::default(),
            probe_generation: Cell::new(0),
            selection: RefCell::new(Selection::ThisMachine),
            syncing: Cell::new(false),
            refresh_queued: Cell::new(false),
            parked: Cell::new(false),
            search_entry,
            device_list,
            device_rows: RefCell::default(),
            empty_btn: gtk4::Button::new(),
            lan_section: gtk4::Box::new(gtk4::Orientation::Vertical, 2),
            lan_list: gtk4::Box::new(gtk4::Orientation::Vertical, 0),
            lan_shown: RefCell::default(),
            host_list,
            host_dot: dot(""),
            host_code: gtk4::Label::new(None),
            header: DeviceHeader::new(),
            toasts: adw::ToastOverlay::new(),
            pages: gtk4::Stack::new(),
            device_slot: gtk4::Box::new(gtk4::Orientation::Vertical, 0),
            idle_shown: RefCell::default(),
            code_label,
            pin_label,
            pin_revealed: Cell::new(false),
            host_status_label,
            discover_sw: gtk4::Switch::new(),
            lock_sw: gtk4::Switch::new(),
            trusted_list_box,
            perm_summary_label,
        });

        mw.device_slot.set_vexpand(true);
        mw.pages.set_vexpand(true);
        mw.pages.add_named(&mw.build_host_page(), Some("host"));
        mw.pages.add_named(&mw.device_slot, Some("device"));
        mw.toasts.set_child(Some(&mw.pages));

        let content = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        content.set_hexpand(true);
        content.append(&mw.build_header());
        content.append(&gtk4::Separator::new(gtk4::Orientation::Horizontal));
        content.append(&mw.toasts);
        let split = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        split.append(&mw.build_sidebar());
        split.append(&gtk4::Separator::new(gtk4::Orientation::Vertical));
        split.append(&content);
        mw.win.set_content(Some(&split));

        {
            let m = mw.clone();
            let shortcut = gtk4::Shortcut::new(
                gtk4::ShortcutTrigger::parse_string("<Control>k"),
                Some(gtk4::CallbackAction::new(move |_, _| {
                    m.search_entry.grab_focus();
                    glib::Propagation::Stop
                })),
            );
            let keys = gtk4::ShortcutController::new();
            keys.add_shortcut(shortcut);
            mw.win.add_controller(keys);
        }
        {
            let m = mw.clone();
            mw.win.connect_close_request(move |win| {
                let sessions: Vec<_> = m.sessions.borrow().values().cloned().collect();
                if sessions.iter().any(|s| s.open_window_count() > 0) {
                    // Remote windows stay usable, the workspace returns with the last one of them.
                    m.parked.set(true);
                    win.set_visible(false);
                    return glib::Propagation::Stop;
                }
                for session in sessions {
                    session.close_all();
                }
                glib::Propagation::Proceed
            });
        }

        mw.device_book.sync_trusted(&snap.trusted_peers);
        mw.pick_initial_selection();
        mw.refresh_identity_and_status();
        mw.refresh_lan_peers();
        mw.refresh_workspace();
        mw.probe_devices();

        // Background refresh for identity (9-digit WAN code) and LAN mDNS peers
        {
            let m = mw.clone();
            let ticks = Cell::new(0u32);
            glib::timeout_add_local(Duration::from_millis(2500), move || {
                m.refresh_identity_and_status();
                m.refresh_lan_peers();
                ticks.set(ticks.get() + 1);
                // Every two minutes like the macOS app, to stay within the public quota.
                if ticks.get() % 48 == 0 && m.win.is_visible() {
                    m.probe_devices();
                }
                glib::ControlFlow::Continue
            });
        }

        // Spawn Freedesktop D-Bus system tray
        let (tray_tx, tray_rx) = async_channel::bounded::<TrayCommand>(16);
        let _tray = spawn_system_tray(snap.formatted_code, tray_tx);
        {
            let m = mw.clone();
            glib::MainContext::default().spawn_local(async move {
                while let Ok(cmd) = tray_rx.recv().await {
                    match cmd {
                        TrayCommand::ShowMainWindow => m.win.present(),
                        TrayCommand::CopyDeviceCode => m.copy_to_clipboard(&m.code_label.text()),
                        TrayCommand::RefreshPin => m.regenerate_pin(),
                        TrayCommand::Quit => m.app.quit(),
                    }
                }
            });
        }

        mw.win.present();
        mw
    }

    // Sidebar

    fn build_sidebar(self: &Rc<Self>) -> gtk4::Box {
        let sidebar = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        sidebar.set_size_request(248, -1);
        sidebar.set_hexpand(false);

        let bar = adw::HeaderBar::new();
        bar.add_css_class("flat");
        bar.set_show_end_title_buttons(false);
        let brand = gtk4::Label::new(Some(tr("串门", "SoloPane")));
        brand.add_css_class("heading");
        brand.set_tooltip_text(Some(&format!("v{}", CoreBridge::core_version())));
        bar.set_title_widget(Some(&brand));
        sidebar.append(&bar);

        self.search_entry.set_margin_start(12);
        self.search_entry.set_margin_end(12);
        self.search_entry.set_margin_bottom(10);
        sidebar.append(&self.search_entry);
        {
            let m = self.clone();
            self.search_entry.connect_search_changed(move |_| m.refresh_sidebar());
            let m = self.clone();
            self.search_entry.connect_activate(move |_| m.submit_search());
            let m = self.clone();
            self.search_entry.connect_stop_search(move |entry| {
                entry.set_text("");
                m.device_list.grab_focus();
            });
        }

        let lists = gtk4::Box::new(gtk4::Orientation::Vertical, 14);
        lists.set_margin_start(12);
        lists.set_margin_end(12);

        let devices = gtk4::Box::new(gtk4::Orientation::Vertical, 2);
        let title_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        let title = section_title(tr("设备", "Devices"));
        title.set_hexpand(true);
        title.set_margin_start(8);
        title_row.append(&title);
        let tools: [(&str, &str, fn(&Rc<Self>)); 3] = [
            ("view-refresh-symbolic", tr("检查在线状态", "Check online status"), |m| m.probe_devices()),
            ("network-transmit-receive-symbolic", tr("快速连接", "Quick connect"), |m| m.show_quick_connect("", "")),
            ("list-add-symbolic", tr("添加设备", "Add device"), |m| m.show_device_editor(None)),
        ];
        for (icon, label, action) in tools {
            let button = icon_button(icon, label);
            let m = self.clone();
            button.connect_clicked(move |_| action(&m));
            title_row.append(&button);
        }
        devices.append(&title_row);
        devices.append(&self.device_list);
        self.empty_btn.add_css_class("flat");
        {
            let m = self.clone();
            self.empty_btn.connect_clicked(move |_| {
                if m.search_entry.text().trim().is_empty() {
                    m.show_quick_connect("", "");
                } else {
                    m.submit_search();
                }
            });
        }
        devices.append(&self.empty_btn);
        lists.append(&devices);

        let lan_title = section_title(tr("局域网设备", "On This Network"));
        lan_title.set_margin_start(8);
        self.lan_section.append(&lan_title);
        self.lan_section.append(&self.lan_list);
        lists.append(&self.lan_section);

        let scroller = gtk4::ScrolledWindow::builder()
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .vexpand(true)
            .child(&lists)
            .build();
        sidebar.append(&scroller);
        sidebar.append(&gtk4::Separator::new(gtk4::Orientation::Horizontal));

        let footer = gtk4::Box::new(gtk4::Orientation::Horizontal, 6);
        footer.set_margin_top(8);
        footer.set_margin_bottom(8);
        footer.set_margin_start(12);
        footer.set_margin_end(12);
        let host_title = gtk4::Label::new(Some(tr("本机", "This Computer")));
        self.host_code.add_css_class("monospace");
        self.host_list
            .append(&sidebar_row(&self.host_dot, &host_title, &self.host_code));
        self.host_list.set_hexpand(true);
        footer.append(&self.host_list);
        let settings_btn = icon_button("emblem-system-symbolic", tr("设置", "Settings"));
        settings_btn.set_valign(gtk4::Align::Center);
        {
            let m = self.clone();
            settings_btn.connect_clicked(move |_| m.show_settings("general"));
        }
        footer.append(&settings_btn);
        sidebar.append(&footer);

        {
            let m = self.clone();
            self.device_list.connect_row_selected(move |_, row| {
                let Some(row) = row.filter(|_| !m.syncing.get()) else { return };
                let id = m.device_rows.borrow().get(row.index() as usize).map(|r| r.id.clone());
                if let Some(id) = id {
                    m.select(Selection::Device(id));
                }
            });
        }
        {
            let m = self.clone();
            self.host_list.connect_row_selected(move |_, row| {
                if row.is_some() && !m.syncing.get() {
                    m.select(Selection::ThisMachine);
                }
            });
        }
        sidebar
    }

    fn select(self: &Rc<Self>, selection: Selection) {
        self.selection.replace(selection);
        self.queue_refresh();
    }

    fn pick_initial_selection(&self) {
        let connected = self
            .sessions
            .borrow()
            .iter()
            .find(|(_, s)| s.phase() == SessionPhase::Connected)
            .map(|(id, _)| id.clone());
        let next = connected.or_else(|| self.sorted_devices().first().map(|d| d.id.clone()));
        self.selection
            .replace(next.map_or(Selection::ThisMachine, Selection::Device));
    }

    fn submit_search(self: &Rc<Self>) {
        let query = self.search_entry.text().trim().to_string();
        if query.is_empty() {
            return;
        }
        let matched = self.device_rows.borrow().first().map(|r| r.id.clone());
        self.search_entry.set_text("");
        match matched {
            Some(id) => self.select(Selection::Device(id)),
            None => self.show_quick_connect(&query, ""),
        }
    }

    /// Connected devices first, then the ones known to be online.
    fn sorted_devices(&self) -> Vec<SavedDevice> {
        let sessions = self.sessions.borrow();
        let online = self.online.borrow();
        let mut devices = self.device_book.list();
        devices.sort_by_cached_key(|d| {
            let connected = sessions
                .get(&d.id)
                .is_some_and(|s| s.phase() == SessionPhase::Connected);
            (!connected, !online.contains(&d.id), d.alias.to_lowercase())
        });
        devices
    }

    /// Session events arrive in bursts and from inside widget callbacks.
    fn queue_refresh(self: &Rc<Self>) {
        if self.refresh_queued.replace(true) {
            return;
        }
        let m = self.clone();
        glib::idle_add_local_once(move || {
            m.refresh_queued.set(false);
            m.refresh_workspace();
        });
    }

    fn refresh_workspace(self: &Rc<Self>) {
        self.sessions
            .borrow_mut()
            .retain(|_, s| s.phase() != SessionPhase::Closed);
        if let Selection::Device(id) = self.selection.borrow().clone() {
            if !self.sessions.borrow().contains_key(&id) && self.device_book.find(&id).is_none() {
                self.pick_initial_selection();
            }
        }
        let has_remote_windows =
            self.sessions.borrow().values().any(|s| s.open_window_count() > 0);
        if self.parked.get() && !has_remote_windows {
            self.parked.set(false);
            self.win.present();
        }
        self.refresh_sidebar();
        self.refresh_header();
        self.refresh_page();
    }

    fn refresh_sidebar(self: &Rc<Self>) {
        let query = self.search_entry.text().trim().to_lowercase();
        let compact: String = query.split_whitespace().collect();
        let sessions = self.sessions.borrow();
        let mut rows: Vec<(String, String, String, &str)> = Vec::new();
        let describe = |session: Option<&Rc<SessionWindowController>>, idle: &str| {
            let Some(session) = session else { return (idle.to_string(), "") };
            match session.phase() {
                SessionPhase::Connected => {
                    let count = session.open_window_count();
                    let badge = session.link_badge();
                    let text = if count > 0 && is_chinese() {
                        format!("已打开 {count} 个窗口")
                    } else if count > 0 {
                        format!("{count} window(s) open")
                    } else if badge.is_empty() {
                        tr("已连接", "Connected").to_string()
                    } else {
                        badge
                    };
                    (text, "on")
                }
                SessionPhase::Connecting => (tr("正在连接…", "Connecting…").to_string(), "busy"),
                _ => (idle.to_string(), ""),
            }
        };
        let devices = self.sorted_devices();
        for (id, session) in sessions.iter() {
            if !devices.iter().any(|d| d.id == *id) {
                let (subtitle, state) = describe(Some(session), session.target());
                rows.push((id.clone(), session.target().to_string(), subtitle, state));
            }
        }
        for dev in &devices {
            let target = dev.target.to_lowercase();
            let matches = query.is_empty()
                || dev.alias.to_lowercase().contains(&query)
                || target.split_whitespace().collect::<String>().contains(&compact);
            if !matches {
                continue;
            }
            let (subtitle, state) = describe(sessions.get(&dev.id), &dev.target);
            let state = if state.is_empty() && self.online.borrow().contains(&dev.id) {
                "ok"
            } else {
                state
            };
            rows.push((dev.id.clone(), dev.alias.clone(), subtitle, state));
        }
        drop(sessions);

        self.syncing.set(true);
        let unchanged = {
            let shown = self.device_rows.borrow();
            shown.len() == rows.len() && shown.iter().zip(&rows).all(|(a, b)| a.id == b.0)
        };
        if !unchanged {
            while let Some(child) = self.device_list.first_child() {
                self.device_list.remove(&child);
            }
            let built = rows
                .iter()
                .map(|(id, ..)| {
                    let row = SidebarRow {
                        id: id.clone(),
                        dot: dot(""),
                        title: gtk4::Label::new(None),
                        subtitle: gtk4::Label::new(None),
                    };
                    self.device_list
                        .append(&sidebar_row(&row.dot, &row.title, &row.subtitle));
                    row
                })
                .collect();
            self.device_rows.replace(built);
        }
        for (row, (_, title, subtitle, state)) in self.device_rows.borrow().iter().zip(&rows) {
            row.title.set_text(title);
            row.subtitle.set_text(subtitle);
            set_state_class(&row.dot, state);
        }

        self.device_list.set_visible(!rows.is_empty());
        self.empty_btn.set_visible(rows.is_empty());
        self.empty_btn.set_label(if query.is_empty() {
            tr("还没有设备，点这里连接", "No devices yet. Click to connect")
        } else {
            tr("没有匹配的设备，按回车直接连接", "No match. Press Enter to connect")
        });

        let selection = self.selection.borrow().clone();
        let index = match &selection {
            Selection::Device(id) => rows.iter().position(|r| r.0 == *id),
            Selection::ThisMachine => None,
        };
        let row = index.and_then(|i| self.device_list.row_at_index(i as i32));
        if self.device_list.selected_row() != row {
            self.device_list.select_row(row.as_ref());
        }
        let host_row = self
            .host_list
            .row_at_index(0)
            .filter(|_| selection == Selection::ThisMachine);
        if self.host_list.selected_row() != host_row {
            self.host_list.select_row(host_row.as_ref());
        }
        self.syncing.set(false);
    }

    fn refresh_lan_peers(self: &Rc<Self>) {
        let peers: Vec<(String, String)> = self
            .core
            .list_discovered_peers()
            .iter()
            .map(|p| (p.device_name.clone(), p.preferred_target()))
            .collect();
        self.lan_section.set_visible(!peers.is_empty());
        if *self.lan_shown.borrow() == peers {
            return;
        }
        while let Some(child) = self.lan_list.first_child() {
            self.lan_list.remove(&child);
        }
        for (name, target) in &peers {
            let content = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
            content.append(&dot("on"));
            let label = gtk4::Label::new(Some(name));
            label.set_xalign(0.0);
            label.set_hexpand(true);
            label.set_ellipsize(gtk4::pango::EllipsizeMode::End);
            content.append(&label);
            let tag = gtk4::Label::new(Some("LAN"));
            tag.add_css_class("caption");
            tag.add_css_class("dim-label");
            content.append(&tag);
            let button = gtk4::Button::new();
            button.set_child(Some(&content));
            button.add_css_class("flat");
            button.add_css_class("sp-switch");
            button.set_tooltip_text(Some(target));
            let m = self.clone();
            let (name, target) = (name.clone(), target.clone());
            button.connect_clicked(move |_| {
                let saved = m.device_book.list().into_iter().find(|d| d.target == target);
                match saved {
                    Some(dev) => m.connect_saved(&dev, false),
                    None => m.show_quick_connect(&target, &name),
                }
            });
            self.lan_list.append(&button);
        }
        self.lan_shown.replace(peers);
    }

    fn probe_devices(self: &Rc<Self>) {
        let generation = self.probe_generation.get().wrapping_add(1);
        self.probe_generation.set(generation);
        let queries: Vec<DeviceProbeQuery> = self
            .device_book
            .list()
            .into_iter()
            .map(|d| DeviceProbeQuery {
                id: d.id,
                target: d.target,
                pin: d.pin,
                endpoint_id: d.endpoint_id,
            })
            .collect();
        if queries.is_empty() {
            return;
        }
        let m = self.clone();
        glib::MainContext::default().spawn_local(async move {
            let json = m.core.probe_devices_online(&queries).await;
            if generation != m.probe_generation.get() {
                return;
            }
            let Ok(results) = serde_json::from_str::<Vec<DeviceProbeResult>>(&json) else {
                return;
            };
            m.online
                .replace(results.into_iter().filter(|r| r.online).map(|r| r.id).collect());
            m.queue_refresh();
        });
    }

    // Header

    fn build_header(self: &Rc<Self>) -> adw::HeaderBar {
        let h = &self.header;
        let bar = adw::HeaderBar::new();
        bar.add_css_class("flat");
        bar.set_size_request(-1, 54);
        bar.set_show_title(false);
        bar.set_show_start_title_buttons(false);
        for label in [&h.title, &h.chip, &h.subtitle] {
            bar.pack_start(label);
        }
        for button in [
            h.more_btn.upcast_ref::<gtk4::Widget>(),
            h.diagnose_btn.upcast_ref(),
            h.connect_btn.upcast_ref(),
            h.disconnect_btn.upcast_ref(),
            h.host_btn.upcast_ref(),
        ] {
            bar.pack_end(button);
        }

        let on = |button: &gtk4::Button, action: fn(&Rc<Self>)| {
            let m = self.clone();
            button.connect_clicked(move |_| {
                m.header.more_btn.popdown();
                action(&m);
            });
        };
        on(&h.host_btn, |m| m.set_host_enabled(!m.host_ctrl.is_running()));
        on(&h.connect_btn, |m| m.connect_selected(None, false));
        on(&h.disconnect_btn, |m| {
            if let Some(session) = m.selected_session() {
                session.close_all();
            }
        });
        on(&h.diagnose_btn, |m| m.show_settings("diag"));
        on(&h.reload_item, |m| {
            if let Some(session) = m.selected_session() {
                session.reload_apps();
            }
        });
        on(&h.edit_item, |m| {
            if let Some(dev) = m.selected_device() {
                m.show_device_editor(Some(dev));
            }
        });
        on(&h.copy_item, |m| {
            if let Some(dev) = m.selected_device() {
                m.copy_to_clipboard(&dev.target);
            }
        });
        on(&h.delete_item, |m| {
            if let Some(dev) = m.selected_device() {
                m.confirm_delete_device(dev);
            }
        });
        bar
    }

    fn confirm_delete_device(self: &Rc<Self>, dev: SavedDevice) {
        let dialog = adw::MessageDialog::new(
            Some(&self.win),
            Some(tr("删除设备", "Delete Device")),
            Some(&format!(
                "{}\n{}",
                dev.alias,
                tr(
                    "已保存的密码会一并删除，正在进行的连接会断开。",
                    "Its saved password is deleted too, and any active connection ends."
                )
            )),
        );
        dialog.add_response("cancel", tr("取消", "Cancel"));
        dialog.add_response("delete", tr("删除", "Delete"));
        dialog.set_response_appearance("delete", adw::ResponseAppearance::Destructive);
        dialog.set_default_response(Some("cancel"));
        dialog.set_close_response("cancel");
        let weak = Rc::downgrade(self);
        dialog.connect_response(Some("delete"), move |_, _| {
            let Some(m) = weak.upgrade() else { return };
            // The selection may have moved on while the dialog was open.
            let session = m.sessions.borrow().get(&dev.id).cloned();
            if let Some(session) = session {
                session.close_all();
            }
            m.device_book.remove(&dev.id);
            m.queue_refresh();
        });
        dialog.present();
    }

    fn selected_id(&self) -> Option<String> {
        match &*self.selection.borrow() {
            Selection::Device(id) => Some(id.clone()),
            Selection::ThisMachine => None,
        }
    }

    fn selected_device(&self) -> Option<SavedDevice> {
        self.device_book.find(&self.selected_id()?)
    }

    fn selected_session(&self) -> Option<Rc<SessionWindowController>> {
        self.sessions.borrow().get(&self.selected_id()?).cloned()
    }

    fn refresh_header(&self) {
        let h = &self.header;
        let Some(id) = self.selected_id() else {
            let running = self.host_ctrl.is_running();
            h.title.set_text(tr("本机", "This Computer"));
            h.chip.set_text(if running {
                tr("可被连接", "Sharing on")
            } else {
                tr("已关闭", "Sharing off")
            });
            set_state_class(&h.chip, if running { "ok" } else { "" });
            h.subtitle.set_text("");
            h.host_btn.set_label(if running {
                tr("关闭", "Turn Off")
            } else {
                tr("开启", "Turn On")
            });
            h.host_btn.set_visible(true);
            for button in [&h.connect_btn, &h.disconnect_btn, &h.diagnose_btn] {
                button.set_visible(false);
            }
            h.more_btn.set_visible(false);
            return;
        };
        let device = self.selected_device();
        let session = self.selected_session();
        let phase = session.as_ref().map(|s| s.phase());
        let connected = phase == Some(SessionPhase::Connected);
        let connecting = phase == Some(SessionPhase::Connecting);
        let online = self.online.borrow().contains(&id);
        let target = device
            .as_ref()
            .map(|d| d.target.clone())
            .or_else(|| session.as_ref().map(|s| s.target().to_string()))
            .unwrap_or_default();

        h.title
            .set_text(device.as_ref().map_or(target.as_str(), |d| d.alias.as_str()));
        let (chip, state) = if connected {
            (tr("已连接", "Connected"), "on")
        } else if connecting {
            (tr("正在连接", "Connecting"), "")
        } else if online {
            (tr("在线", "Online"), "ok")
        } else {
            (tr("离线", "Offline"), "")
        };
        h.chip.set_text(chip);
        set_state_class(&h.chip, state);
        let badge = session.as_ref().map(|s| s.link_badge()).unwrap_or_default();
        h.subtitle
            .set_text(if connected && !badge.is_empty() { &badge } else { &target });

        h.host_btn.set_visible(false);
        h.connect_btn.set_visible(!connected);
        h.connect_btn.set_sensitive(!connecting);
        h.disconnect_btn.set_visible(connected);
        h.diagnose_btn.set_visible(device.is_some());
        h.more_btn.set_visible(device.is_some() || connected);
        h.reload_item.set_visible(connected);
        for item in [&h.edit_item, &h.copy_item, &h.delete_item] {
            item.set_visible(device.is_some());
        }
    }

    // Device page

    fn refresh_page(self: &Rc<Self>) {
        let Some(id) = self.selected_id() else {
            self.pages.set_visible_child_name("host");
            return;
        };
        self.pages.set_visible_child_name("device");
        let session = self.selected_session();
        let live = session.as_ref().filter(|s| s.is_active());
        if let Some(session) = live {
            self.idle_shown.replace(None);
            self.show_in_slot(session.page().upcast_ref());
            return;
        }
        let device = self.selected_device();
        let idle = IdleDevice {
            id,
            target: device
                .as_ref()
                .map(|d| d.target.clone())
                .or_else(|| session.as_ref().map(|s| s.target().to_string()))
                .unwrap_or_default(),
            os: device.map(|d| d.os).unwrap_or_default(),
            error: match session.map(|s| s.phase()) {
                Some(SessionPhase::Failed(reason)) => reason,
                _ => String::new(),
            },
        };
        // Rebuilding would drop a password being typed.
        if self.idle_shown.borrow().as_ref() == Some(&idle) {
            return;
        }
        let page = self.build_idle_page(&idle);
        self.show_in_slot(page.upcast_ref());
        self.idle_shown.replace(Some(idle));
    }

    fn show_in_slot(&self, page: &gtk4::Widget) {
        if self.device_slot.first_child().as_ref() == Some(page) {
            return;
        }
        while let Some(child) = self.device_slot.first_child() {
            self.device_slot.remove(&child);
        }
        self.device_slot.append(page);
    }

    fn build_idle_page(self: &Rc<Self>, idle: &IdleDevice) -> gtk4::ScrolledWindow {
        let (scroller, page) = scrolled_page(18);

        if !idle.error.is_empty() {
            let banner = gtk4::Box::new(gtk4::Orientation::Vertical, 10);
            banner.add_css_class("sp-banner");
            banner.add_css_class("error");
            let message = gtk4::Label::new(Some(&idle.error));
            message.set_xalign(0.0);
            message.set_wrap(true);
            message.set_selectable(true);
            let retry_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
            let pin = pin_entry(tr("验证码有变时在这里重新输入", "Enter a new PIN if it changed"));
            pin.set_hexpand(true);
            let retry = gtk4::Button::with_label(tr("重试", "Retry"));
            let submit = {
                let m = self.clone();
                let pin = pin.downgrade();
                Rc::new(move || {
                    let typed = pin.upgrade().map(|p| p.text().trim().to_string());
                    m.connect_selected(typed.filter(|t| !t.is_empty()), false);
                })
            };
            let s = submit.clone();
            retry.connect_clicked(move |_| s());
            pin.connect_activate(move |_| submit());
            retry_row.append(&pin);
            retry_row.append(&retry);
            banner.append(&message);
            banner.append(&retry_row);
            page.append(&banner);
        }

        let modes = adaptive_grid();
        modes.set_column_spacing(14);
        modes.set_row_spacing(14);
        modes.append(&self.mode_card(
            "view-app-grid-symbolic",
            tr("连接并选择应用", "Connect & Pick Apps"),
            tr("远程应用各自成窗，和本机应用一起用", "Each remote app gets its own window"),
            true,
            false,
        ));
        modes.append(&self.mode_card(
            "video-display-symbolic",
            tr("打开整屏桌面", "Open Full Desktop"),
            tr("在一个窗口里查看对方整个屏幕", "See the whole remote screen in one window"),
            false,
            true,
        ));
        page.append(&modes);

        let info = gtk4::ListBox::new();
        info.set_selection_mode(gtk4::SelectionMode::None);
        info.add_css_class("boxed-list");
        let facts = [(tr("地址", "Address"), &idle.target), (tr("系统", "System"), &idle.os)];
        for (label, value) in facts.into_iter().filter(|(_, v)| !v.is_empty()) {
            let value_label = gtk4::Label::new(Some(value));
            value_label.set_selectable(true);
            value_label.set_ellipsize(gtk4::pango::EllipsizeMode::Middle);
            info.append(&preference_row(label, None, value_label.upcast_ref()));
        }
        page.append(&info);
        scroller
    }

    fn mode_card(
        self: &Rc<Self>,
        icon: &str,
        title: &str,
        subtitle: &str,
        recommended: bool,
        open_desktop: bool,
    ) -> gtk4::Button {
        let image = gtk4::Image::from_icon_name(icon);
        image.set_pixel_size(24);
        image.set_halign(gtk4::Align::Start);
        image.add_css_class(if recommended { "accent" } else { "dim-label" });
        let title_label = gtk4::Label::new(Some(title));
        title_label.set_xalign(0.0);
        title_label.add_css_class("heading");
        let subtitle_label = gtk4::Label::new(Some(subtitle));
        subtitle_label.set_xalign(0.0);
        subtitle_label.set_wrap(true);
        subtitle_label.set_lines(2);
        subtitle_label.set_max_width_chars(28);
        subtitle_label.add_css_class("caption");
        subtitle_label.add_css_class("dim-label");
        let content = gtk4::Box::new(gtk4::Orientation::Vertical, 8);
        content.append(&image);
        content.append(&title_label);
        content.append(&subtitle_label);
        let button = gtk4::Button::new();
        button.set_child(Some(&content));
        button.add_css_class("sp-mode");
        button.set_size_request(220, -1);
        let m = self.clone();
        button.connect_clicked(move |_| m.connect_selected(None, open_desktop));
        button
    }

    // Connecting

    /// `pin` replaces the saved one when given.
    fn connect_selected(self: &Rc<Self>, pin: Option<String>, open_desktop: bool) {
        if let Some(mut dev) = self.selected_device() {
            if let Some(pin) = pin {
                dev.pin = pin;
            }
            self.connect_saved(&dev, open_desktop);
        } else if let Some(session) = self.selected_session() {
            let target = session.target().to_string();
            self.launch_client_session("", &target, &pin.unwrap_or_default(), "", open_desktop);
        }
    }

    fn connect_saved(self: &Rc<Self>, dev: &SavedDevice, open_desktop: bool) {
        self.launch_client_session(&dev.endpoint_id, &dev.target, &dev.pin, &dev.alias, open_desktop);
    }

    fn launch_client_session(
        self: &Rc<Self>,
        key: &str,
        target: &str,
        pin: &str,
        alias: &str,
        open_desktop: bool,
    ) {
        let saved = self.device_book.find_by_target(target);
        if let Some(id) = saved.as_ref().map(|d| d.id.clone()) {
            let running = self.sessions.borrow().get(&id).cloned();
            if let Some(session) = running.filter(|s| s.is_active()) {
                if open_desktop {
                    session.show_desktop();
                }
                self.select(Selection::Device(id));
                return;
            }
        }
        let (saved_key, saved_pin) = saved.map(|d| (d.endpoint_id, d.pin)).unwrap_or_default();
        let key = if key.is_empty() { &saved_key } else { key };
        let pin = if pin.is_empty() { &saved_pin } else { pin };

        let cfg_dir = app_config_dir();
        let port = self.prefs.borrow().host_port;
        let q_mode = self.prefs.borrow().quality_mode;
        let session = match RemotePeerSession::connect_device(
            key,
            target,
            port,
            pin,
            Some(&cfg_dir),
            q_mode,
        ) {
            Ok(session) => session,
            Err(err) => {
                self.toast(&err);
                return;
            }
        };
        self.device_book.upsert(target, alias, pin, "", "");
        let Some(id) = self.device_book.find_by_target(target).map(|d| d.id) else {
            session.disconnect();
            return;
        };
        self.confirm_identity_when_connected(session.clone());
        let weak = Rc::downgrade(self);
        let ctrl = SessionWindowController::open(
            &self.app,
            session,
            self.prefs.clone(),
            open_desktop,
            move || {
                if let Some(m) = weak.upgrade() {
                    m.queue_refresh();
                }
            },
        );
        self.sessions.borrow_mut().insert(id.clone(), ctrl);
        self.select(Selection::Device(id));
    }

    /// connect_device 在握手完成前就会返回，等核心给出当前对端后再认设备。
    fn confirm_identity_when_connected(self: &Rc<Self>, session: Arc<RemotePeerSession>) {
        let m = self.clone();
        glib::MainContext::default().spawn_local(async move {
            for _ in 0..120 {
                glib::timeout_future(std::time::Duration::from_millis(500)).await;
                if session.is_closed() {
                    return;
                }
                let snap = session.bridge().identity_snapshot();
                let Some(peer_id) = snap.active_peer_id else {
                    continue;
                };
                let name = snap
                    .trusted_peers
                    .iter()
                    .find(|p| p.device_id == peer_id)
                    .map(|p| p.device_name.clone())
                    .unwrap_or_default();
                let key = snap.active_peer_key.unwrap_or_default();
                m.device_book.confirm_identity(session.target(), &key, &name);
                if let Some(dev) = m.device_book.find_by_target(session.target()) {
                    m.online.borrow_mut().insert(dev.id);
                }
                m.queue_refresh();
                return;
            }
        });
    }

    // Dialogs

    fn dialog(&self, title: &str, width: i32) -> gtk4::Window {
        let dialog = gtk4::Window::builder()
            .title(title)
            .transient_for(&self.win)
            .modal(true)
            .destroy_with_parent(true)
            .default_width(width)
            .build();
        let keys = gtk4::EventControllerKey::new();
        let weak = dialog.downgrade();
        keys.connect_key_pressed(move |_, key, _, _| {
            if key == gdk::Key::Escape {
                if let Some(dialog) = weak.upgrade() {
                    dialog.close();
                }
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });
        dialog.add_controller(keys);
        dialog
    }

    fn show_quick_connect(self: &Rc<Self>, target: &str, alias: &str) {
        let dialog = self.dialog(tr("快速连接", "Quick Connect"), 440);
        dialog.set_resizable(false);
        let form = dialog_form();
        let target_entry = gtk4::Entry::new();
        target_entry.set_text(target);
        target_entry.set_placeholder_text(Some(tr(
            "9 位设备码、IP 或 openuu:// 票据",
            "9-digit code, IP, or openuu:// ticket",
        )));
        let pin = pin_entry(tr("已信任的设备可以留空", "Leave empty for trusted devices"));
        append_field(&form, tr("对方设备", "Remote device"), &target_entry);
        append_field(&form, tr("验证码", "Access PIN"), &pin);

        let desktop_btn = gtk4::Button::with_label(tr("打开整屏桌面", "Open Full Desktop"));
        let connect_btn = gtk4::Button::with_label(tr("连接并选择应用", "Connect & Pick Apps"));
        connect_btn.add_css_class("suggested-action");
        form.append(&button_row(&desktop_btn, &connect_btn));
        dialog.set_child(Some(&form));

        let submit = {
            let m = self.clone();
            let (dialog, target_entry, pin) =
                (dialog.downgrade(), target_entry.downgrade(), pin.downgrade());
            let original = target.to_string();
            let alias = alias.to_string();
            Rc::new(move |open_desktop: bool| {
                let (Some(dialog), Some(target_entry), Some(pin)) =
                    (dialog.upgrade(), target_entry.upgrade(), pin.upgrade())
                else {
                    return;
                };
                let target = target_entry.text().trim().to_string();
                if target.is_empty() {
                    target_entry.grab_focus();
                    return;
                }
                let alias = if target == original { alias.as_str() } else { "" };
                m.launch_client_session("", &target, pin.text().trim(), alias, open_desktop);
                dialog.close();
            })
        };
        let s = submit.clone();
        desktop_btn.connect_clicked(move |_| s(true));
        let s = submit.clone();
        connect_btn.connect_clicked(move |_| s(false));
        let s = submit.clone();
        target_entry.connect_activate(move |_| s(false));
        pin.connect_activate(move |_| submit(false));
        if !target.is_empty() {
            pin.grab_focus();
        }
        dialog.present();
    }

    fn session_active(&self, id: &str) -> bool {
        self.sessions.borrow().get(id).is_some_and(|s| s.is_active())
    }

    fn show_device_editor(self: &Rc<Self>, existing: Option<SavedDevice>) {
        let title = if existing.is_some() {
            tr("编辑设备", "Edit Device")
        } else {
            tr("添加设备", "Add Device")
        };
        let dialog = self.dialog(title, 440);
        dialog.set_resizable(false);
        let form = dialog_form();
        let alias = gtk4::Entry::new();
        let target = gtk4::Entry::new();
        target.set_placeholder_text(Some(tr(
            "9 位设备码、IP 或 openuu:// 票据",
            "9-digit code, IP, or openuu:// ticket",
        )));
        let pin = pin_entry(tr("已信任的设备可以留空", "Leave empty for trusted devices"));
        if let Some(dev) = &existing {
            alias.set_text(&dev.alias);
            fill_saved_target(&target, &pin, dev);
            target.set_editable(!self.session_active(&dev.id));
        }
        append_field(&form, tr("名称", "Name"), &alias);
        append_field(&form, tr("设备码或地址", "Code or address"), &target);
        append_field(&form, tr("验证码", "Access PIN"), &pin);

        let cancel_btn = gtk4::Button::with_label(tr("取消", "Cancel"));
        let save_btn = gtk4::Button::with_label(tr("保存", "Save"));
        save_btn.add_css_class("suggested-action");
        form.append(&button_row(&cancel_btn, &save_btn));
        dialog.set_child(Some(&form));

        let weak = dialog.downgrade();
        cancel_btn.connect_clicked(move |_| {
            if let Some(dialog) = weak.upgrade() {
                dialog.close();
            }
        });
        let m = self.clone();
        let error = gtk4::Label::new(None);
        error.add_css_class("error");
        error.set_wrap(true);
        form.append(&error);
        let weak = dialog.downgrade();
        save_btn.connect_clicked(move |_| {
            if existing.as_ref().is_some_and(|d| {
                !d.matches_target(&target.text()) && m.session_active(&d.id)
            }) {
                error.set_label(tr("请先断开连接再修改地址", "Disconnect before changing the address"));
                return;
            }
            let saved =
                m.device_book
                    .save(existing.as_ref(), &alias.text(), &target.text(), &pin.text());
            let Some(saved) = saved else {
                error.set_label(if target.text().trim().is_empty() {
                    tr("请输入地址", "Enter an address")
                } else if m.device_book.find_by_target(&target.text()).is_some() {
                    tr("该地址已存在", "This address is already saved")
                } else {
                    tr("设备已变更，请重新打开", "Device changed. Reopen the editor.")
                });
                target.grab_focus();
                return;
            };
            if existing.as_ref().is_some_and(|d| !d.matches_target(&target.text())) {
                m.sessions.borrow_mut().remove(&saved);
                m.online.borrow_mut().remove(&saved);
            }
            m.select(Selection::Device(saved));
            m.probe_devices();
            if let Some(dialog) = weak.upgrade() {
                dialog.close();
            }
        });
        dialog.present();
    }

    fn show_settings(self: &Rc<Self>, tab: &str) {
        let dialog = self.dialog(tr("设置", "Settings"), 840);
        dialog.set_default_height(580);
        let groups = self.build_settings_groups();
        let stack = gtk4::Stack::new();
        stack.set_hexpand(true);
        let nav = gtk4::ListBox::new();
        nav.add_css_class("navigation-sidebar");
        nav.set_size_request(196, -1);

        let security = self.build_permissions_page(&groups.privacy);
        let diagnostics = self.build_diagnostics_page(self.selected_device());
        let tabs: [(&str, &str, &str, gtk4::Widget); 6] = [
            ("general", "emblem-system-symbolic", tr("通用", "General"), settings_page(&groups.general).upcast()),
            ("media", "video-display-symbolic", tr("画面", "Display"), settings_page(&[groups.media]).upcast()),
            ("synergy", "input-keyboard-symbolic", tr("协同与键鼠", "Sync & Input"), settings_page(&[groups.synergy]).upcast()),
            ("security", "security-high-symbolic", tr("安全与权限", "Security"), security.upcast()),
            ("network", "network-wired-symbolic", tr("网络", "Network"), settings_page(&[groups.network]).upcast()),
            ("diag", "network-cellular-signal-good-symbolic", tr("链路诊断", "Link Diagnostics"), diagnostics.upcast()),
        ];
        for (id, icon, title, page) in &tabs {
            stack.add_named(page, Some(id));
            let content = gtk4::Box::new(gtk4::Orientation::Horizontal, 10);
            content.set_margin_top(7);
            content.set_margin_bottom(7);
            content.append(&gtk4::Image::from_icon_name(icon));
            content.append(&gtk4::Label::new(Some(title)));
            let row = gtk4::ListBoxRow::new();
            row.set_widget_name(id);
            row.set_child(Some(&content));
            nav.append(&row);
            if *id == tab {
                nav.select_row(Some(&row));
                stack.set_visible_child_name(id);
            }
        }
        {
            let stack = stack.clone();
            nav.connect_row_selected(move |_, row| {
                if let Some(row) = row {
                    stack.set_visible_child_name(&row.widget_name());
                }
            });
        }
        self.refresh_permissions_and_trusted();

        let split = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        split.append(&nav);
        split.append(&gtk4::Separator::new(gtk4::Orientation::Vertical));
        split.append(&stack);
        dialog.set_child(Some(&split));
        // The page and the sessions show some of the same switches.
        let m = self.clone();
        dialog.connect_close_request(move |_| {
            m.refresh_identity_and_status();
            for session in m.sessions.borrow().values() {
                session.sync_switches();
            }
            glib::Propagation::Proceed
        });
        dialog.present();
    }

    // This computer

    fn build_host_page(self: &Rc<Self>) -> gtk4::ScrolledWindow {
        let (scroller, page) = scrolled_page(18);

        let card = gtk4::Box::new(gtk4::Orientation::Vertical, 16);
        card.add_css_class("sp-panel");
        let inner = gtk4::Box::new(gtk4::Orientation::Vertical, 16);
        inner.set_margin_top(20);
        inner.set_margin_bottom(20);
        inner.set_margin_start(20);
        inner.set_margin_end(20);

        let code_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        code_row.append(&caption_column(tr("本机设备码", "This device's code"), &self.code_label));
        let copy_code = gtk4::Button::with_label(tr("复制设备码", "Copy Code"));
        copy_code.add_css_class("suggested-action");
        let copy_ticket = gtk4::Button::with_label(tr("复制连接票据", "Copy Ticket"));
        copy_ticket.set_tooltip_text(Some(tr(
            "对方粘贴票据即可连接，不用填设备码",
            "The other side can paste this instead of a device code",
        )));
        for button in [&copy_code, &copy_ticket] {
            button.set_valign(gtk4::Align::Center);
            code_row.append(button);
        }

        let pin_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        pin_row.append(&caption_column(tr("访问验证码", "Access PIN"), &self.pin_label));
        let reveal = icon_button("view-reveal-symbolic", tr("显示或隐藏验证码", "Show or hide the PIN"));
        let regen = icon_button("view-refresh-symbolic", tr("换一个验证码", "New PIN"));
        pin_row.append(&reveal);
        pin_row.append(&regen);

        inner.append(&code_row);
        inner.append(&gtk4::Separator::new(gtk4::Orientation::Horizontal));
        inner.append(&pin_row);
        inner.append(&self.host_status_label);
        card.append(&inner);
        page.append(&card);

        {
            let m = self.clone();
            copy_code.connect_clicked(move |_| m.copy_to_clipboard(&m.code_label.text()));
            let m = self.clone();
            copy_ticket.connect_clicked(move |_| {
                let ticket = m.core.identity_snapshot().host_ticket;
                if ticket.is_empty() {
                    m.toast(tr("先开启本机共享，才有票据", "Turn sharing on to get a ticket"));
                } else {
                    m.copy_to_clipboard(&ticket);
                }
            });
            let m = self.clone();
            reveal.connect_clicked(move |button| {
                let show = !m.pin_revealed.get();
                m.pin_revealed.set(show);
                button.set_icon_name(if show { "view-conceal-symbolic" } else { "view-reveal-symbolic" });
                m.show_pin();
            });
            let m = self.clone();
            regen.connect_clicked(move |_| m.regenerate_pin());
        }

        let options = gtk4::ListBox::new();
        options.set_selection_mode(gtk4::SelectionMode::None);
        options.add_css_class("boxed-list");
        options.append(&preference_row(
            tr("允许被局域网内的其他设备发现", "Discoverable on Local Network"),
            None,
            self.discover_sw.upcast_ref(),
        ));
        options.append(&preference_row(
            tr("断开远程连接后自动锁屏", "Auto-Lock on Disconnect"),
            None,
            self.lock_sw.upcast_ref(),
        ));
        let security = gtk4::Button::with_label(tr("查看", "Open"));
        {
            let m = self.clone();
            security.connect_clicked(move |_| m.show_settings("security"));
        }
        options.append(&preference_row(
            tr("安全与权限", "Security"),
            None,
            security.upcast_ref(),
        ));
        page.append(&options);

        {
            let m = self.clone();
            self.discover_sw.connect_state_set(move |sw, active| {
                if !m.syncing.get() && !m.core.set_lan_discoverable(active) {
                    // Not applied: keep showing the previous value.
                    sw.set_active(sw.state());
                    return glib::Propagation::Stop;
                }
                glib::Propagation::Proceed
            });
            let m = self.clone();
            self.lock_sw.connect_state_set(move |_, active| {
                if !m.syncing.get() {
                    m.prefs.borrow_mut().lock_screen_on_disconnect = active;
                    m.prefs.borrow().save();
                    m.host_ctrl.set_lock_on_disconnect(active);
                }
                glib::Propagation::Proceed
            });
        }
        scroller
    }

    fn set_host_enabled(self: &Rc<Self>, enabled: bool) {
        if let Err(err) = self.host_ctrl.set_enabled(enabled) {
            self.toast(&err);
        }
        self.prefs.borrow_mut().host_enabled = enabled;
        self.prefs.borrow().save();
        self.refresh_identity_and_status();
        self.refresh_header();
    }

    fn regenerate_pin(&self) {
        let strong = self.prefs.borrow().strong_pin;
        let pin = self.host_ctrl.regenerate_pin(strong);
        self.prefs.borrow_mut().host_pin = pin;
        self.prefs.borrow().save();
        self.show_pin();
    }

    fn show_pin(&self) {
        let pin = self.host_ctrl.active_pin();
        self.pin_label.set_selectable(self.pin_revealed.get());
        if self.pin_revealed.get() {
            self.pin_label.set_text(&pin);
        } else {
            self.pin_label.set_text(&"•".repeat(pin.chars().count().clamp(6, 12)));
        }
    }

    fn refresh_identity_and_status(&self) {
        let snap = self.core.identity_snapshot();
        let code = if snap.formatted_code.is_empty() {
            "--- --- ---"
        } else {
            &snap.formatted_code
        };
        if self.code_label.text() != code {
            self.code_label.set_text(code);
        }
        self.host_code.set_text(code);
        self.show_pin();
        self.syncing.set(true);
        self.discover_sw.set_active(snap.lan_discoverable);
        self.lock_sw.set_active(self.prefs.borrow().lock_screen_on_disconnect);
        self.syncing.set(false);
        set_state_class(&self.host_dot, if self.host_ctrl.is_running() { "ok" } else { "" });

        let env = detect_host_environment();
        let mode_desc = match env.backend_kind {
            HostBackendKind::X11 => tr(
                "X11 原生单窗 + 整屏受控就绪",
                "X11 Single-Window & Full-Screen Ready",
            ),
            HostBackendKind::WaylandGnomeExtension => tr(
                "GNOME Wayland 单窗扩展 + 整屏受控就绪",
                "GNOME Wayland Single-Window & Full-Screen Ready",
            ),
            HostBackendKind::WaylandPortalStandard => tr(
                "Wayland 标准 Portal 整屏受控就绪（启用 GNOME 扩展可解锁单窗模式）",
                "Wayland Portal Full-Screen Ready (enable GNOME Extension for Single-Window)",
            ),
        };
        if self.host_ctrl.is_running() {
            self.host_status_label.set_text(&format!(
                "UDP :{} · {} · {}",
                self.host_ctrl.active_port(),
                mode_desc,
                if snap.coord_status.is_empty() {
                    "WAN Ready"
                } else {
                    &snap.coord_status
                }
            ));
        } else {
            self.host_status_label.set_text(tr(
                "受控服务已暂停（仅作为控制端运行）",
                "Host sharing paused (Controller only)",
            ));
        }
    }

    // Settings

    fn build_diagnostics_page(self: &Rc<Self>, device: Option<SavedDevice>) -> gtk4::Box {
        let page = gtk4::Box::new(gtk4::Orientation::Vertical, 14);
        page.set_margin_top(20);
        page.set_margin_bottom(20);
        page.set_margin_start(24);
        page.set_margin_end(24);

        let desc = gtk4::Label::new(Some(tr(
            "5 层无损链路健康诊断（不抢占对方正在进行的远控会话）：测试局域网直连、IPv6/STUN P2P、中继延迟及音视频下行吞吐。",
            "Non-disruptive 5-layer Link Health Diagnostics (LAN, IPv6/STUN P2P, Relay RTT, and downlink bandwidth).",
        )));
        desc.set_xalign(0.0);
        desc.set_wrap(true);
        desc.add_css_class("dim-label");

        let input_card = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        input_card.add_css_class("card");
        input_card.set_margin_top(2);
        let row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        row.set_hexpand(true);
        row.set_margin_top(12);
        row.set_margin_bottom(12);
        row.set_margin_start(14);
        row.set_margin_end(14);
        let target_entry = gtk4::Entry::new();
        target_entry.set_hexpand(true);
        target_entry.set_placeholder_text(Some(tr(
            "目标设备码 / IP / 票据",
            "Target Device Code / IP / Ticket",
        )));
        let pin_entry = gtk4::PasswordEntry::new();
        pin_entry.set_show_peek_icon(true);
        pin_entry.set_placeholder_text(Some("PIN"));
        if let Some(dev) = &device {
            fill_saved_target(&target_entry, &pin_entry, dev);
        }
        let run_btn = gtk4::Button::with_label(tr("开始诊断", "Run Diagnostics"));
        run_btn.add_css_class("suggested-action");

        row.append(&target_entry);
        row.append(&pin_entry);
        row.append(&run_btn);
        input_card.append(&row);

        let text_view = gtk4::TextView::new();
        text_view.set_editable(false);
        text_view.set_monospace(true);
        text_view.set_top_margin(12);
        text_view.set_bottom_margin(12);
        text_view.set_left_margin(14);
        text_view.set_right_margin(14);

        let scroller = gtk4::ScrolledWindow::builder()
            .vexpand(true)
            .child(&text_view)
            .build();
        scroller.add_css_class("card");

        {
            let core = self.core.clone();
            let port = self.prefs.borrow().host_port;
            let buf = text_view.buffer();
            run_btn.connect_clicked(move |btn| {
                let target = target_entry.text().trim().to_string();
                if target.is_empty() {
                    return;
                }
                let pin = pin_entry.text().trim().to_string();
                buf.set_text("");
                btn.set_sensitive(false);
                let rx = core.diagnose_target_stream(&target, port, &pin);
                let buf_clone = buf.clone();
                let btn_weak = btn.downgrade();
                glib::MainContext::default().spawn_local(async move {
                    while let Ok(line) = rx.recv().await {
                        let mut end = buf_clone.end_iter();
                        if let Some(step) = line.strip_prefix("PROGRESS:") {
                            buf_clone.insert(&mut end, &format!("• {step}\n"));
                        } else if let Some(res_json) = line.strip_prefix("RESULT:") {
                            let pretty = serde_json::from_str::<serde_json::Value>(res_json)
                                .ok()
                                .and_then(|v| serde_json::to_string_pretty(&v).ok())
                                .unwrap_or_else(|| res_json.to_string());
                            buf_clone.insert(&mut end, &format!("\n=== REPORT ===\n{pretty}\n"));
                            break;
                        }
                    }
                    if let Some(b) = btn_weak.upgrade() {
                        b.set_sensitive(true);
                    }
                });
            });
        }

        page.append(&desc);
        page.append(&input_card);
        page.append(&scroller);
        page
    }

    fn build_permissions_page(self: &Rc<Self>, privacy: &gtk4::Box) -> gtk4::ScrolledWindow {
        let scroller = gtk4::ScrolledWindow::builder()
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .build();
        let page = gtk4::Box::new(gtk4::Orientation::Vertical, 20);
        page.set_margin_top(20);
        page.set_margin_bottom(24);
        page.set_margin_start(28);
        page.set_margin_end(28);

        let env_hdr = gtk4::Label::new(Some(tr(
            "Linux 桌面合成器与单窗远控能力",
            "Linux Display Server & Single-Window Capability",
        )));
        env_hdr.set_xalign(0.0);
        env_hdr.add_css_class("heading");

        let env_card = gtk4::Box::new(gtk4::Orientation::Vertical, 12);
        env_card.add_css_class("card");
        let env_box = gtk4::Box::new(gtk4::Orientation::Vertical, 10);
        env_box.set_margin_top(14);
        env_box.set_margin_bottom(14);
        env_box.set_margin_start(16);
        env_box.set_margin_end(16);

        let action_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        let install_ext_btn = gtk4::Button::with_label(tr(
            "一键安装 / 启用 GNOME Wayland 单窗增强扩展",
            "Install & Enable GNOME Wayland Single-Window Extension",
        ));
        install_ext_btn.add_css_class("suggested-action");
        let recheck_btn = gtk4::Button::with_label(tr("重新检测", "Re-check"));

        let ext_feedback = gtk4::Label::new(None);
        ext_feedback.set_xalign(0.0);
        ext_feedback.set_wrap(true);
        ext_feedback.add_css_class("dim-label");

        {
            let m = self.clone();
            let fb = ext_feedback.clone();
            install_ext_btn.connect_clicked(move |_| match install_and_enable_gnome_extension() {
                Ok(status) => {
                    if status == "enabled_live" {
                        fb.set_text(tr(
                            "GNOME 单窗扩展已成功启用！现在可直接远程控制单个应用窗口。",
                            "GNOME Single-Window Extension is active! Single-App Window Mode unlocked.",
                        ));
                    } else {
                        fb.set_text(tr(
                            "扩展文件已写入 ~/.local/share/gnome-shell/extensions/，请注销并重新登录 GNOME 会话以激活（激活前仍可使用标准 Portal 整屏远控）。",
                            "Extension installed. Please log out and log back into GNOME Wayland to activate (Portal Full-Screen works immediately).",
                        ));
                    }
                    m.refresh_permissions_and_trusted();
                }
                Err(err) => {
                    fb.set_text(&format!("Error: {err}"));
                }
            });
        }
        {
            let m = self.clone();
            recheck_btn.connect_clicked(move |_| {
                m.refresh_permissions_and_trusted();
            });
        }

        action_row.append(&install_ext_btn);
        action_row.append(&recheck_btn);

        // Both widgets outlive the settings window that showed them last.
        for widget in [
            self.perm_summary_label.upcast_ref::<gtk4::Widget>(),
            self.trusted_list_box.upcast_ref(),
        ] {
            if let Some(parent) = widget.parent().and_downcast::<gtk4::Box>() {
                parent.remove(widget);
            }
        }
        env_box.append(&self.perm_summary_label);
        env_box.append(&action_row);
        env_box.append(&ext_feedback);
        env_card.append(&env_box);

        let env_group = gtk4::Box::new(gtk4::Orientation::Vertical, 8);
        env_group.append(&env_hdr);
        env_group.append(&env_card);

        let trusted_group = gtk4::Box::new(gtk4::Orientation::Vertical, 8);
        let trusted_hdr = gtk4::Label::new(Some(tr(
            "已信任控制端设备（允许免验证码重连本机）",
            "Trusted Controllers (Passwordless Reconnect)",
        )));
        trusted_hdr.set_xalign(0.0);
        trusted_hdr.add_css_class("heading");
        trusted_group.append(&trusted_hdr);
        trusted_group.append(&self.trusted_list_box);

        page.append(&env_group);
        page.append(&trusted_group);
        page.append(privacy);

        scroller.set_child(Some(&page));
        scroller
    }

    fn build_settings_groups(self: &Rc<Self>) -> SettingsGroups {
        // Helper: GNOME Adwaita-style boxed preference group
        let make_group = |title: &str| -> (gtk4::Box, gtk4::ListBox) {
            let group = gtk4::Box::new(gtk4::Orientation::Vertical, 8);
            let hdr = gtk4::Label::new(Some(title));
            hdr.set_xalign(0.0);
            hdr.add_css_class("heading");
            let list = gtk4::ListBox::new();
            list.set_selection_mode(gtk4::SelectionMode::None);
            list.add_css_class("boxed-list");
            group.append(&hdr);
            group.append(&list);
            (group, list)
        };

        // Helper: Native GNOME Switch row
        let make_switch_row = |title: &str,
                               subtitle: Option<&str>,
                               active: bool|
         -> (gtk4::ListBoxRow, gtk4::Switch) {
            let sw = gtk4::Switch::new();
            sw.set_active(active);
            let row = preference_row(title, subtitle, sw.upcast_ref());
            (row, sw)
        };

        // 1. General & Display Groups
        let (general_group, general_list) = make_group(tr("通用", "General"));
        let (media_group, media_list) = make_group(tr("画面", "Display"));

        let lang_dd = gtk4::DropDown::from_strings(&["Auto", "简体中文", "English"]);
        let cur_lang_idx = match self.prefs.borrow().language {
            AppLanguage::Auto => 0,
            AppLanguage::ZhCn => 1,
            AppLanguage::En => 2,
        };
        lang_dd.set_selected(cur_lang_idx);
        {
            let prefs = self.prefs.clone();
            lang_dd.connect_selected_notify(move |dd| {
                let lang = match dd.selected() {
                    1 => AppLanguage::ZhCn,
                    2 => AppLanguage::En,
                    _ => AppLanguage::Auto,
                };
                set_language(lang);
                prefs.borrow_mut().language = lang;
                prefs.borrow().save();
            });
        }

        let fps_dd = gtk4::DropDown::from_strings(&["30 FPS", "45 FPS", "60 FPS"]);
        let fps_idx = match self.prefs.borrow().target_fps {
            30 => 0,
            60 => 2,
            _ => 1,
        };
        fps_dd.set_selected(fps_idx);

        let (dyn_res_row, dyn_res_sw) = make_switch_row(
            tr("弱网自动动态分辨率调节", "Adaptive Dynamic Resolution"),
            Some(tr(
                "在广域网或中继环境下自动平衡清晰度与流畅度",
                "Automatically balance sharpness and smoothness over WAN/Relay",
            )),
            self.prefs.borrow().dynamic_resolution,
        );

        {
            let prefs = self.prefs.clone();
            let hc = self.host_ctrl.clone();
            let dr = dyn_res_sw.clone();
            fps_dd.connect_selected_notify(move |dd| {
                let fps = match dd.selected() {
                    0 => 30,
                    2 => 60,
                    _ => 45,
                };
                prefs.borrow_mut().target_fps = fps;
                prefs.borrow().save();
                hc.set_stream_tuning(fps, dr.is_active());
            });
        }
        {
            let prefs = self.prefs.clone();
            let hc = self.host_ctrl.clone();
            dyn_res_sw.connect_state_set(move |_, active| {
                let fps = prefs.borrow().target_fps;
                prefs.borrow_mut().dynamic_resolution = active;
                prefs.borrow().save();
                hc.set_stream_tuning(fps, active);
                glib::Propagation::Proceed
            });
        }

        general_list.append(&preference_row(
            tr("界面语言", "Language"),
            Some(tr("重启应用后生效", "Takes effect after restart")),
            lang_dd.upcast_ref(),
        ));
        media_list.append(&preference_row(
            tr("受控端目标帧率", "Host Target FPS"),
            None,
            fps_dd.upcast_ref(),
        ));
        media_list.append(&dyn_res_row);

        // 2. Synergy & Input Group
        let (synergy_group, synergy_list) = make_group(tr("协同与键鼠", "Sync & Input"));

        let kb_mode_dd = gtk4::DropDown::from_strings(&[
            tr("智能本地输入法 (推荐)", "Smart Local IME (Recommended)"),
            tr("纯物理按键直通", "Raw Physical Keys"),
        ]);
        kb_mode_dd.set_selected(match self.prefs.borrow().keyboard_mode {
            KeyboardInputMode::SmartIme => 0,
            KeyboardInputMode::RawHardware => 1,
        });
        {
            let prefs = self.prefs.clone();
            kb_mode_dd.connect_selected_notify(move |dd| {
                let mode = if dd.selected() == 1 {
                    KeyboardInputMode::RawHardware
                } else {
                    KeyboardInputMode::SmartIme
                };
                prefs.borrow_mut().keyboard_mode = mode;
                prefs.borrow().save();
            });
        }

        let (mac_cmd_row, mac_cmd_sw) = make_switch_row(
            tr(
                "远控 macOS 时将 Linux Ctrl 映射为 ⌘ Command",
                "Map Linux Ctrl to ⌘ Command when controlling macOS",
            ),
            None,
            self.prefs.borrow().map_ctrl_to_mac_cmd,
        );
        {
            let prefs = self.prefs.clone();
            mac_cmd_sw.connect_state_set(move |_, active| {
                prefs.borrow_mut().map_ctrl_to_mac_cmd = active;
                prefs.borrow().save();
                glib::Propagation::Proceed
            });
        }

        let (clip_row, clip_sw) = make_switch_row(
            tr("双向剪贴板同步", "Bidirectional Clipboard Sync"),
            Some(tr(
                "自动同步文本与截图",
                "Sync text and screenshots across devices",
            )),
            self.prefs.borrow().clipboard_sync,
        );
        {
            let prefs = self.prefs.clone();
            clip_sw.connect_state_set(move |_, active| {
                prefs.borrow_mut().clipboard_sync = active;
                prefs.borrow().save();
                glib::Propagation::Proceed
            });
        }

        synergy_list.append(&preference_row(
            tr("远控键盘模式", "Keyboard Input Mode"),
            None,
            kb_mode_dd.upcast_ref(),
        ));
        synergy_list.append(&mac_cmd_row);
        synergy_list.append(&clip_row);

        // 3. Privacy & Lock-Screen Group
        let (privacy_group, privacy_list) = make_group(tr("隐私与锁屏", "Privacy & Lock Screen"));

        let (discover_row, discover_sw) = make_switch_row(
            tr("允许被局域网内的其他设备发现", "Discoverable on Local Network"),
            Some(tr(
                "关闭后不再出现在附近设备列表中，仍可通过设备码或 IP 连接",
                "When off, nearby devices won't list this PC. Device code and IP still work",
            )),
            self.core.identity_snapshot().lan_discoverable,
        );
        {
            let core = self.core.clone();
            discover_sw.connect_state_set(move |sw, active| {
                if !core.set_lan_discoverable(active) {
                    // Not applied: keep showing the previous value.
                    sw.set_active(sw.state());
                    return glib::Propagation::Stop;
                }
                glib::Propagation::Proceed
            });
        }

        let (lock_row, lock_sw) = make_switch_row(
            tr("断开远程连接后自动锁屏", "Auto-Lock on Disconnect"),
            Some(tr(
                "作为被控端时生效",
                "Applies when this Linux PC is the host",
            )),
            self.prefs.borrow().lock_screen_on_disconnect,
        );
        {
            let prefs = self.prefs.clone();
            let hc = self.host_ctrl.clone();
            lock_sw.connect_state_set(move |_, active| {
                prefs.borrow_mut().lock_screen_on_disconnect = active;
                prefs.borrow().save();
                hc.set_lock_on_disconnect(active);
                glib::Propagation::Proceed
            });
        }

        let (auto_unlock_row, auto_unlock_sw) = make_switch_row(
            tr("启用锁屏自动解锁", "Lock-Screen Auto-Unlock"),
            Some(tr(
                "仅对信任列表中逐台允许的设备生效",
                "Only for devices you allow individually in the trusted device list",
            )),
            self.prefs.borrow().auto_unlock_enabled,
        );

        let (relock_auto_row, relock_auto_sw) = make_switch_row(
            tr(
                "自动解锁会话断开后重新锁屏",
                "Re-Lock After Auto-Unlock Session",
            ),
            None,
            self.prefs.borrow().relock_after_auto_unlock,
        );

        let unlock_method_dd = gtk4::DropDown::from_strings(&[
            tr("systemd-logind（推荐）", "systemd-logind (Recommended)"),
            tr(
                "键盘注入密码（Secret Service）",
                "Keyboard Injection (Secret Service)",
            ),
        ]);
        unlock_method_dd.set_selected(match self.prefs.borrow().auto_unlock_method {
            crate::models::AutoUnlockMethod::Logind => 0,
            crate::models::AutoUnlockMethod::KeyInject => 1,
        });

        let secret_list_row = gtk4::ListBoxRow::new();
        secret_list_row.set_activatable(false);
        let secret_vbox = gtk4::Box::new(gtk4::Orientation::Vertical, 6);
        secret_vbox.set_margin_top(10);
        secret_vbox.set_margin_bottom(10);
        secret_vbox.set_margin_start(16);
        secret_vbox.set_margin_end(16);

        let secret_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        let secret_entry = gtk4::PasswordEntry::new();
        secret_entry.set_hexpand(true);
        secret_entry.set_placeholder_text(Some(tr("输入本机登录密码", "Enter login password")));
        let save_secret_btn = gtk4::Button::with_label(tr("验证并保存", "Verify & Save"));
        save_secret_btn.add_css_class("suggested-action");
        let clear_secret_btn = gtk4::Button::with_label(tr("清除凭据", "Clear"));
        clear_secret_btn.add_css_class("destructive-action");
        secret_row.append(&secret_entry);
        secret_row.append(&save_secret_btn);
        secret_row.append(&clear_secret_btn);

        let unlock_status_lbl = gtk4::Label::new(Some(if self.host_ctrl.has_unlock_secret() {
            tr("已保存凭据 ✓", "Credential saved ✓")
        } else {
            ""
        }));
        unlock_status_lbl.set_xalign(0.0);
        unlock_status_lbl.add_css_class("dim-label");
        unlock_status_lbl.add_css_class("caption");

        secret_vbox.append(&secret_row);
        secret_vbox.append(&unlock_status_lbl);
        secret_list_row.set_child(Some(&secret_vbox));
        secret_list_row.set_visible(
            self.prefs.borrow().auto_unlock_method == crate::models::AutoUnlockMethod::KeyInject,
        );

        {
            let prefs = self.prefs.clone();
            let hc = self.host_ctrl.clone();
            let relock = relock_auto_sw.clone();
            let method_dd = unlock_method_dd.clone();
            auto_unlock_sw.connect_state_set(move |_, enabled| {
                let method = if method_dd.selected() == 1 {
                    crate::models::AutoUnlockMethod::KeyInject
                } else {
                    crate::models::AutoUnlockMethod::Logind
                };
                prefs.borrow_mut().auto_unlock_enabled = enabled;
                prefs.borrow().save();
                hc.set_auto_unlock_prefs(enabled, method, relock.is_active());
                glib::Propagation::Proceed
            });
        }
        {
            let prefs = self.prefs.clone();
            let hc = self.host_ctrl.clone();
            let enabled_sw = auto_unlock_sw.clone();
            let method_dd = unlock_method_dd.clone();
            relock_auto_sw.connect_state_set(move |_, relock| {
                let method = if method_dd.selected() == 1 {
                    crate::models::AutoUnlockMethod::KeyInject
                } else {
                    crate::models::AutoUnlockMethod::Logind
                };
                prefs.borrow_mut().relock_after_auto_unlock = relock;
                prefs.borrow().save();
                hc.set_auto_unlock_prefs(enabled_sw.is_active(), method, relock);
                glib::Propagation::Proceed
            });
        }
        {
            let prefs = self.prefs.clone();
            let hc = self.host_ctrl.clone();
            let enabled_sw = auto_unlock_sw.clone();
            let relock = relock_auto_sw.clone();
            let srow = secret_list_row.clone();
            unlock_method_dd.connect_selected_notify(move |dd| {
                let method = if dd.selected() == 1 {
                    crate::models::AutoUnlockMethod::KeyInject
                } else {
                    crate::models::AutoUnlockMethod::Logind
                };
                srow.set_visible(method == crate::models::AutoUnlockMethod::KeyInject);
                prefs.borrow_mut().auto_unlock_method = method;
                prefs.borrow().save();
                hc.set_auto_unlock_prefs(enabled_sw.is_active(), method, relock.is_active());
            });
        }
        {
            let hc = self.host_ctrl.clone();
            let entry = secret_entry.clone();
            let st_lbl = unlock_status_lbl.clone();
            save_secret_btn.connect_clicked(move |_| {
                let raw = entry.text().to_string();
                entry.set_text("");
                match hc.save_unlock_secret(&raw) {
                    Ok(()) => {
                        st_lbl.set_text(tr("凭据验证并保存成功 ✓", "Credential verified & saved ✓"))
                    }
                    Err(e) => st_lbl.set_text(&format!(
                        "{}: {e}",
                        tr("校验或保存失败", "Verification/save failed")
                    )),
                }
            });
        }
        {
            let hc = self.host_ctrl.clone();
            let prefs = self.prefs.clone();
            let enabled_sw = auto_unlock_sw.clone();
            let st_lbl = unlock_status_lbl.clone();
            clear_secret_btn.connect_clicked(move |_| {
                hc.clear_unlock_secret();
                enabled_sw.set_active(false);
                prefs.borrow_mut().auto_unlock_enabled = false;
                prefs.borrow().save();
                st_lbl.set_text(tr("已清除保存的凭据", "Stored credential cleared"));
            });
        }

        privacy_list.append(&discover_row);
        privacy_list.append(&lock_row);
        privacy_list.append(&auto_unlock_row);
        privacy_list.append(&relock_auto_row);
        privacy_list.append(&preference_row(
            tr("自动解锁方式", "Unlock Method"),
            None,
            unlock_method_dd.upcast_ref(),
        ));
        privacy_list.append(&secret_list_row);

        // 4. WAN Server Configuration Group
        let wan_snap = self.core.identity_snapshot().wan_config;
        let (wan_group, wan_list) =
            make_group(tr("异地组网与自建中继服务", "WAN Coordination & Relay"));

        let coord_entry = gtk4::Entry::new();
        coord_entry.set_width_chars(28);
        coord_entry.set_text(&wan_snap.coord_url);
        coord_entry.set_placeholder_text(Some("https://openuu.1kb.ren"));

        let relay_entry = gtk4::Entry::new();
        relay_entry.set_width_chars(28);
        relay_entry.set_text(&wan_snap.relay_url);
        relay_entry.set_placeholder_text(Some("https://openuu-relay.1kb.ren"));

        let (fallback_row, fallback_sw) = make_switch_row(
            tr(
                "启用公共 n0 Iroh Relay 兜底",
                "Public n0 Iroh Relay Fallback",
            ),
            None,
            wan_snap.enable_public_fallback,
        );

        let (cross_subnet_row, cross_subnet_sw) = make_switch_row(
            tr("允许跨子网私网直连探测", "Cross-Subnet Private IP Probing"),
            Some(tr(
                "适用于多 VLAN / Site-to-Site 组网",
                "For multi-VLAN or Site-to-Site VPN networks",
            )),
            wan_snap.allow_cross_subnet_lan,
        );

        let save_wan_btn = gtk4::Button::with_label(tr("保存网络配置", "Save WAN Config"));
        save_wan_btn.add_css_class("suggested-action");
        let wan_status = gtk4::Label::new(None);
        wan_status.set_xalign(0.0);
        wan_status.set_hexpand(true);
        wan_status.add_css_class("dim-label");
        wan_status.add_css_class("caption");

        let wan_footer_row = gtk4::ListBoxRow::new();
        wan_footer_row.set_activatable(false);
        let wan_footer = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
        wan_footer.set_margin_top(10);
        wan_footer.set_margin_bottom(10);
        wan_footer.set_margin_start(16);
        wan_footer.set_margin_end(16);
        wan_footer.append(&wan_status);
        wan_footer.append(&save_wan_btn);
        wan_footer_row.set_child(Some(&wan_footer));

        {
            let core = self.core.clone();
            let ce = coord_entry.clone();
            let re = relay_entry.clone();
            let fc = fallback_sw.clone();
            let csc = cross_subnet_sw.clone();
            let ws = wan_status.clone();
            let tok = wan_snap.relay_auth_token.clone();
            let allow_insecure = wan_snap.allow_insecure_tls;
            let allow_direct_iface = wan_snap.allow_direct_interface;
            save_wan_btn.connect_clicked(move |_| {
                let model = WanConfigModel {
                    coord_url: ce.text().trim().to_string(),
                    relay_url: re.text().trim().to_string(),
                    relay_auth_token: tok.clone(),
                    enable_public_fallback: fc.is_active(),
                    allow_insecure_tls: allow_insecure,
                    allow_direct_interface: allow_direct_iface,
                    allow_cross_subnet_lan: csc.is_active(),
                };
                match core.set_wan_config(&model) {
                    Ok(()) => ws.set_text(tr("网络配置已保存并生效。", "WAN config saved.")),
                    Err(e) => ws.set_text(&e),
                }
            });
        }

        wan_list.append(&preference_row(
            tr("协调服务器地址", "Coordination URL"),
            None,
            coord_entry.upcast_ref(),
        ));
        wan_list.append(&preference_row(
            tr("中继服务器地址", "Relay URL"),
            None,
            relay_entry.upcast_ref(),
        ));
        wan_list.append(&fallback_row);
        wan_list.append(&cross_subnet_row);
        wan_list.append(&wan_footer_row);

        // 5. Software Update Group
        let (upd_group, upd_list) = make_group(tr("版本更新", "Software Update"));

        let chan_dd = gtk4::DropDown::from_strings(&["Stable", "Beta"]);
        if self.prefs.borrow().update_channel == "beta" {
            chan_dd.set_selected(1);
        }
        let check_upd_btn = gtk4::Button::with_label(tr("检查更新", "Check for Updates"));
        check_upd_btn.add_css_class("suggested-action");

        let upd_lbl = gtk4::Label::new(Some(&format!(
            "{}: v{}",
            tr("当前版本", "Current"),
            CoreBridge::core_version()
        )));
        upd_lbl.set_hexpand(true);
        upd_lbl.set_xalign(0.0);
        upd_lbl.set_selectable(true);

        let upd_controls = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        upd_controls.append(&chan_dd);
        upd_controls.append(&check_upd_btn);

        let upd_row = gtk4::ListBoxRow::new();
        upd_row.set_activatable(false);
        let upd_box = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
        upd_box.set_margin_top(11);
        upd_box.set_margin_bottom(11);
        upd_box.set_margin_start(16);
        upd_box.set_margin_end(16);
        upd_box.append(&upd_lbl);
        upd_box.append(&upd_controls);
        upd_row.set_child(Some(&upd_box));
        upd_list.append(&upd_row);

        {
            let core = self.core.clone();
            let ul = upd_lbl.clone();
            let prefs = self.prefs.clone();
            let cd = chan_dd.clone();
            check_upd_btn.connect_clicked(move |btn| {
                let channel = if cd.selected() == 1 { "beta" } else { "stable" };
                prefs.borrow_mut().update_channel = channel.to_string();
                prefs.borrow().save();
                btn.set_sensitive(false);
                ul.set_text(tr("正在检查更新...", "Checking for updates..."));

                let c = core.clone();
                let ul_inner = ul.clone();
                let btn_weak = btn.downgrade();
                glib::MainContext::default().spawn_local(async move {
                    let raw = c.check_update(channel).await;
                    if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                        if v["ok"].as_bool() != Some(true) {
                            ul_inner.set_text(tr("检查更新失败。", "Update check failed."));
                        } else if v["has_update"].as_bool() == Some(true) {
                            let tag = v["tag_name"].as_str().unwrap_or("");
                            let url = v["download_url"].as_str().unwrap_or("");
                            ul_inner.set_text(&format!(
                                "{} {tag}: {url}",
                                tr("发现新版本", "New version available")
                            ));
                        } else {
                            ul_inner.set_text(tr("当前已是最新版本。", "You are up to date."));
                        }
                    } else {
                        ul_inner.set_text(tr("检查更新失败。", "Update check failed."));
                    }
                    if let Some(b) = btn_weak.upgrade() {
                        b.set_sensitive(true);
                    }
                });
            });
        }

        SettingsGroups {
            general: [general_group, upd_group],
            media: media_group,
            synergy: synergy_group,
            privacy: privacy_group,
            network: wan_group,
        }
    }

    fn refresh_permissions_and_trusted(self: &Rc<Self>) {
        let env = detect_host_environment();
        let summary = format!(
            "• {}: {} ({})\n• {}: {}\n• {}: {}",
            tr("当前显示协议", "Session Type"),
            env.session_type.to_uppercase(),
            if env.desktop_env.is_empty() {
                "Linux Desktop"
            } else {
                &env.desktop_env
            },
            tr("整屏桌面远控", "Full-Screen Host"),
            if env.has_screen_capture {
                tr("已就绪", "Ready")
            } else {
                tr("未检测到图形会话", "No GUI display")
            },
            tr("单应用独立窗口模式", "Single-App Window Mode"),
            if env.supports_single_window {
                tr(
                    "已完整解锁（支持单窗推流、弹窗跟踪与远程缩放）",
                    "Unlocked (per-window capture, popups & remote resize)",
                )
            } else if env.is_gnome_wayland {
                tr(
                    "待启用 GNOME 伴生扩展（点击下方按钮一键安装）",
                    "Pending GNOME Extension (click button below)",
                )
            } else {
                tr(
                    "当前非 GNOME Wayland 会话仅支持标准 Portal 整屏模式",
                    "Portal Full-Screen active on this Wayland compositor",
                )
            }
        );
        self.perm_summary_label.set_text(&summary);

        while let Some(child) = self.trusted_list_box.first_child() {
            self.trusted_list_box.remove(&child);
        }
        let snap = self.core.identity_snapshot();
        if snap.trusted_peers.is_empty() {
            let empty = gtk4::Label::new(Some(tr("暂无已授权免密信任设备。", "No trusted peers.")));
            empty.set_margin_top(12);
            empty.set_margin_bottom(12);
            empty.add_css_class("dim-label");
            self.trusted_list_box.append(&empty);
            return;
        }
        for peer in snap.trusted_peers {
            let row = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
            row.set_margin_top(8);
            row.set_margin_bottom(8);
            row.set_margin_start(12);
            row.set_margin_end(12);

            let lbl = gtk4::Label::new(Some(&format!("{} ({})", peer.device_name, peer.device_id)));
            lbl.set_hexpand(true);
            lbl.set_xalign(0.0);

            let rev_btn = gtk4::Button::with_label(tr("撤销信任", "Revoke"));
            let m = self.clone();
            let did = peer.device_id.clone();
            rev_btn.connect_clicked(move |_| {
                let _ = m.core.remove_trusted_peer(&did);
                m.refresh_permissions_and_trusted();
            });

            row.append(&lbl);
            if peer.allow_inbound {
                let unlock_lbl = gtk4::Label::new(Some(tr("允许自动解锁", "Allow auto-unlock")));
                unlock_lbl.add_css_class("dim-label");
                let unlock_sw = gtk4::Switch::new();
                unlock_sw.set_valign(gtk4::Align::Center);
                unlock_sw.set_active(peer.allow_auto_unlock);
                let hc = self.host_ctrl.clone();
                let did = peer.device_id.clone();
                unlock_sw.connect_state_set(move |sw, allowed| {
                    if !hc.set_peer_auto_unlock(&did, allowed) {
                        // Not saved: keep showing the stored value.
                        sw.set_active(sw.state());
                        return glib::Propagation::Stop;
                    }
                    glib::Propagation::Proceed
                });
                row.append(&unlock_lbl);
                row.append(&unlock_sw);
            }
            row.append(&rev_btn);
            self.trusted_list_box.append(&row);
        }
    }

    fn copy_to_clipboard(&self, text: &str) {
        if let Some(display) = gdk::Display::default() {
            display.clipboard().set_text(text);
            self.toast(tr("已复制", "Copied"));
        }
    }

    fn toast(&self, message: &str) {
        let toast = adw::Toast::builder().title(message).use_markup(false).timeout(2).build();
        self.toasts.add_toast(toast);
    }
}

impl DeviceHeader {
    fn new() -> Self {
        let title = gtk4::Label::new(None);
        title.add_css_class("heading");
        title.set_ellipsize(gtk4::pango::EllipsizeMode::End);
        title.set_margin_start(10);
        let chip = gtk4::Label::new(None);
        chip.add_css_class("sp-chip");
        chip.set_valign(gtk4::Align::Center);
        let subtitle = gtk4::Label::new(None);
        subtitle.add_css_class("caption");
        subtitle.add_css_class("dim-label");
        subtitle.set_ellipsize(gtk4::pango::EllipsizeMode::End);

        let connect_btn = gtk4::Button::with_label(tr("连接", "Connect"));
        connect_btn.add_css_class("suggested-action");
        let disconnect_btn = gtk4::Button::with_label(tr("断开", "Disconnect"));
        disconnect_btn.add_css_class("error");
        let diagnose_btn =
            icon_button("network-cellular-signal-good-symbolic", tr("链路诊断", "Link Diagnostics"));

        let menu = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        let item = |label: &str| {
            let text = gtk4::Label::new(Some(label));
            text.set_xalign(0.0);
            let button = gtk4::Button::new();
            button.set_child(Some(&text));
            button.add_css_class("flat");
            menu.append(&button);
            button
        };
        let reload_item = item(tr("刷新应用列表", "Refresh Apps"));
        let edit_item = item(tr("编辑设备", "Edit Device"));
        let copy_item = item(tr("复制设备地址", "Copy Address"));
        let delete_item = item(tr("删除设备", "Delete Device"));
        delete_item.add_css_class("error");
        let popover = gtk4::Popover::new();
        popover.set_child(Some(&menu));
        let more_btn = gtk4::MenuButton::new();
        more_btn.set_icon_name("view-more-symbolic");
        more_btn.set_tooltip_text(Some(tr("更多", "More")));
        more_btn.set_popover(Some(&popover));

        Self {
            title,
            chip,
            subtitle,
            host_btn: gtk4::Button::new(),
            connect_btn,
            disconnect_btn,
            diagnose_btn,
            more_btn,
            reload_item,
            edit_item,
            copy_item,
            delete_item,
        }
    }
}

struct SettingsGroups {
    general: [gtk4::Box; 2],
    media: gtk4::Box,
    synergy: gtk4::Box,
    privacy: gtk4::Box,
    network: gtk4::Box,
}

/// GNOME ActionRow-style row with a control at its end.
fn preference_row(title: &str, subtitle: Option<&str>, trailing: &gtk4::Widget) -> gtk4::ListBoxRow {
    let row = gtk4::ListBoxRow::new();
    row.set_activatable(false);
    let h = gtk4::Box::new(gtk4::Orientation::Horizontal, 16);
    h.set_margin_top(11);
    h.set_margin_bottom(11);
    h.set_margin_start(16);
    h.set_margin_end(16);
    let text_box = gtk4::Box::new(gtk4::Orientation::Vertical, 2);
    text_box.set_hexpand(true);
    text_box.set_valign(gtk4::Align::Center);
    let lbl = gtk4::Label::new(Some(title));
    lbl.set_xalign(0.0);
    lbl.set_wrap(true);
    text_box.append(&lbl);
    if let Some(sub) = subtitle {
        let sub_lbl = gtk4::Label::new(Some(sub));
        sub_lbl.set_xalign(0.0);
        sub_lbl.set_wrap(true);
        sub_lbl.add_css_class("dim-label");
        sub_lbl.add_css_class("caption");
        text_box.append(&sub_lbl);
    }
    trailing.set_valign(gtk4::Align::Center);
    h.append(&text_box);
    h.append(trailing);
    row.set_child(Some(&h));
    row
}

/// Scrolling page whose content stops growing at a readable width.
fn scrolled_page(spacing: i32) -> (gtk4::ScrolledWindow, gtk4::Box) {
    let page = gtk4::Box::new(gtk4::Orientation::Vertical, spacing);
    page.set_margin_top(24);
    page.set_margin_bottom(24);
    page.set_margin_start(24);
    page.set_margin_end(24);
    let clamp = adw::Clamp::builder().maximum_size(728).child(&page).build();
    let scroller = gtk4::ScrolledWindow::builder()
        .hscrollbar_policy(gtk4::PolicyType::Never)
        .vexpand(true)
        .child(&clamp)
        .build();
    (scroller, page)
}

fn settings_page(groups: &[gtk4::Box]) -> gtk4::ScrolledWindow {
    let (scroller, page) = scrolled_page(22);
    for group in groups {
        page.append(group);
    }
    scroller
}

fn sidebar_row(dot: &gtk4::Box, title: &gtk4::Label, subtitle: &gtk4::Label) -> gtk4::ListBoxRow {
    let text = gtk4::Box::new(gtk4::Orientation::Vertical, 1);
    for label in [title, subtitle] {
        label.set_xalign(0.0);
        label.set_ellipsize(gtk4::pango::EllipsizeMode::End);
        text.append(label);
    }
    subtitle.add_css_class("caption");
    subtitle.add_css_class("dim-label");
    let content = gtk4::Box::new(gtk4::Orientation::Horizontal, 10);
    content.append(dot);
    content.append(&text);
    let row = gtk4::ListBoxRow::new();
    row.set_child(Some(&content));
    row
}

fn icon_button(icon: &str, label: &str) -> gtk4::Button {
    let button = gtk4::Button::from_icon_name(icon);
    button.add_css_class("flat");
    button.set_valign(gtk4::Align::Center);
    button.set_tooltip_text(Some(label));
    button.update_property(&[gtk4::accessible::Property::Label(label)]);
    button
}

fn caption_column(caption: &str, value: &gtk4::Label) -> gtk4::Box {
    let column = gtk4::Box::new(gtk4::Orientation::Vertical, 2);
    column.set_hexpand(true);
    column.append(&section_title(caption));
    column.append(value);
    column
}

fn fill_saved_target(target: &gtk4::Entry, pin: &gtk4::PasswordEntry, dev: &SavedDevice) {
    target.set_text(&dev.target);
    pin.set_text(&dev.pin);
    let original = dev.clone();
    let pin = pin.clone();
    target.connect_changed(move |entry| {
        if !original.matches_target(&entry.text()) && pin.text().trim() == original.pin.trim() {
            pin.set_text("");
        }
    });
}

fn pin_entry(placeholder: &str) -> gtk4::PasswordEntry {
    let entry = gtk4::PasswordEntry::new();
    entry.set_show_peek_icon(true);
    entry.set_placeholder_text(Some(placeholder));
    entry
}

fn dialog_form() -> gtk4::Box {
    let form = gtk4::Box::new(gtk4::Orientation::Vertical, 6);
    form.set_margin_top(20);
    form.set_margin_bottom(20);
    form.set_margin_start(20);
    form.set_margin_end(20);
    form
}

fn append_field(form: &gtk4::Box, label: &str, field: &impl IsA<gtk4::Widget>) {
    let title = section_title(label);
    title.set_margin_top(8);
    form.append(&title);
    form.append(field);
}

fn button_row(secondary: &gtk4::Button, primary: &gtk4::Button) -> gtk4::Box {
    let row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
    row.set_halign(gtk4::Align::End);
    row.set_margin_top(18);
    row.append(secondary);
    row.append(primary);
    row
}

fn set_state_class(widget: &impl IsA<gtk4::Widget>, state: &str) {
    for class in ["on", "busy", "ok"] {
        if class == state {
            widget.add_css_class(class);
        } else {
            widget.remove_css_class(class);
        }
    }
}
