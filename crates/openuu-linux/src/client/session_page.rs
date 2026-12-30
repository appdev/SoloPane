//! The connected part of a device page: remote displays, open windows, remote apps and session switches.

use std::collections::HashSet;
use std::rc::{Rc, Weak};
use std::time::Duration;

use base64::engine::general_purpose::STANDARD as BASE64_STD;
use base64::Engine;
use gtk4::gdk;
use gtk4::glib;
use gtk4::prelude::*;

use crate::client::proxy_window::{SessionPhase, SessionWindowController};
use crate::i18n::tr;
use crate::models::{
    is_desktop_window, RemoteAppSummary, RemoteAppWindowBrief, FULL_DESKTOP_BUNDLE_ID,
    FULL_DESKTOP_WINDOW_ID,
};
use crate::ui::widgets::{adaptive_grid, clear_grid, section_title, SwitchRow};

#[derive(Clone, PartialEq)]
struct DisplayTile {
    id: u32,
    role: &'static str,
    name: String,
    resolution: String,
    size: (i32, i32),
    is_open: bool,
    is_throttled: bool,
}

#[derive(Clone, PartialEq)]
struct OpenWindowRow {
    window_id: u32,
    title: String,
    bundle_id: String,
    has_icon: bool,
}

#[derive(Clone, PartialEq)]
struct AppCard {
    bundle_id: String,
    name: String,
    subtitle: String,
    is_open: bool,
    is_installed_only: bool,
    window_id: u32,
    /// Set when the remote side lets this app be quit.
    quit_pid: Option<u32>,
    icon_len: usize,
}

/// What each section currently shows, so unrelated updates leave the widgets under the pointer alone.
#[derive(Default)]
pub(super) struct DrawnPage {
    displays: Option<(Vec<DisplayTile>, bool)>,
    windows: Option<Vec<OpenWindowRow>>,
    apps: Option<Vec<AppCard>>,
}

pub(super) struct SessionPage {
    pub(super) root: gtk4::Box,
    status_row: gtk4::Box,
    spinner: gtk4::Spinner,
    pub(super) status_label: gtk4::Label,
    pub(super) unlock_btn: gtk4::Button,
    cancel_btn: gtk4::Button,
    sections: gtk4::Box,
    displays_box: gtk4::Box,
    windows_section: gtk4::Box,
    windows_title: gtk4::Label,
    windows_grid: gtk4::FlowBox,
    apps_title: gtk4::Label,
    auto_sync: gtk4::Label,
    refresh_btn: gtk4::Button,
    search_entry: gtk4::SearchEntry,
    syncing: gtk4::Box,
    running_grid: gtk4::FlowBox,
    installed_section: gtk4::Box,
    installed_title: gtk4::Label,
    installed_grid: gtk4::FlowBox,
    switch_bar: gtk4::Box,
    audio_switch: SwitchRow,
    speakers_switch: SwitchRow,
    clipboard_switch: SwitchRow,
}

impl SessionPage {
    pub(super) fn new() -> Self {
        let root = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        let body = gtk4::Box::new(gtk4::Orientation::Vertical, 22);
        body.set_margin_top(24);
        body.set_margin_bottom(24);
        body.set_margin_start(24);
        body.set_margin_end(24);

        let status_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 10);
        status_row.add_css_class("sp-banner");
        let spinner = gtk4::Spinner::new();
        let status_label = gtk4::Label::new(None);
        status_label.set_xalign(0.0);
        status_label.set_hexpand(true);
        status_label.set_wrap(true);
        let unlock_btn = gtk4::Button::with_label(tr("尝试解锁", "Try Unlock"));
        unlock_btn.add_css_class("suggested-action");
        unlock_btn.set_visible(false);
        let cancel_btn = gtk4::Button::with_label(tr("取消", "Cancel"));
        for w in [unlock_btn.upcast_ref::<gtk4::Widget>(), cancel_btn.upcast_ref()] {
            w.set_valign(gtk4::Align::Center);
        }
        status_row.append(&spinner);
        status_row.append(&status_label);
        status_row.append(&unlock_btn);
        status_row.append(&cancel_btn);

        let sections = gtk4::Box::new(gtk4::Orientation::Vertical, 22);

        let displays_section = gtk4::Box::new(gtk4::Orientation::Vertical, 10);
        displays_section.append(&section_title(tr("整屏桌面", "Full Desktop")));
        let displays_box = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        displays_section.append(&displays_box);

        let windows_section = gtk4::Box::new(gtk4::Orientation::Vertical, 10);
        let windows_title = section_title("");
        let windows_grid = adaptive_grid();
        windows_section.append(&windows_title);
        windows_section.append(&windows_grid);

        let apps_section = gtk4::Box::new(gtk4::Orientation::Vertical, 10);
        let apps_header = gtk4::Box::new(gtk4::Orientation::Horizontal, 10);
        apps_header.set_size_request(-1, 28);
        let apps_title = section_title("");
        apps_title.set_hexpand(true);
        let auto_sync = gtk4::Label::new(Some(tr("● 自动同步", "● Auto-sync")));
        auto_sync.add_css_class("caption");
        auto_sync.add_css_class("dim-label");
        let refresh_btn = gtk4::Button::with_label(tr("刷新应用", "Refresh"));
        refresh_btn.add_css_class("flat");
        apps_header.append(&apps_title);
        apps_header.append(&auto_sync);
        apps_header.append(&refresh_btn);

        let search_entry = gtk4::SearchEntry::new();
        search_entry.set_placeholder_text(Some(tr(
            "搜索正在运行或已安装的应用",
            "Search running or installed apps",
        )));

        let syncing = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        let syncing_spinner = gtk4::Spinner::new();
        syncing_spinner.start();
        let syncing_label = gtk4::Label::new(Some(tr("正在同步应用列表…", "Syncing apps…")));
        syncing_label.add_css_class("dim-label");
        syncing.append(&syncing_spinner);
        syncing.append(&syncing_label);

        let running_grid = adaptive_grid();
        apps_section.append(&apps_header);
        apps_section.append(&search_entry);
        apps_section.append(&syncing);
        apps_section.append(&running_grid);

        let installed_section = gtk4::Box::new(gtk4::Orientation::Vertical, 10);
        let installed_title = section_title("");
        let installed_grid = adaptive_grid();
        installed_section.append(&installed_title);
        installed_section.append(&installed_grid);

        sections.append(&displays_section);
        sections.append(&windows_section);
        sections.append(&apps_section);
        sections.append(&installed_section);

        body.append(&status_row);
        body.append(&sections);
        let scroller = gtk4::ScrolledWindow::builder()
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .vexpand(true)
            .child(&body)
            .build();

        let switch_bar = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        switch_bar.append(&gtk4::Separator::new(gtk4::Orientation::Horizontal));
        let switch_grid = adaptive_grid();
        switch_grid.set_margin_top(10);
        switch_grid.set_margin_bottom(10);
        switch_grid.set_margin_start(24);
        switch_grid.set_margin_end(24);
        let audio_switch = SwitchRow::new(tr("本机播放远端声音", "Play remote sound here"));
        let speakers_switch = SwitchRow::new(tr("远端扬声器", "Remote speakers"));
        let clipboard_switch = SwitchRow::new(tr("剪贴板同步", "Clipboard sync"));
        for row in [&audio_switch, &speakers_switch, &clipboard_switch] {
            append_cell(&switch_grid, &row.button);
        }
        switch_bar.append(&switch_grid);

        root.append(&scroller);
        root.append(&switch_bar);

        Self {
            root,
            status_row,
            spinner,
            status_label,
            unlock_btn,
            cancel_btn,
            sections,
            displays_box,
            windows_section,
            windows_title,
            windows_grid,
            apps_title,
            auto_sync,
            refresh_btn,
            search_entry,
            syncing,
            running_grid,
            installed_section,
            installed_title,
            installed_grid,
            switch_bar,
            audio_switch,
            speakers_switch,
            clipboard_switch,
        }
    }
}

impl SessionWindowController {
    pub(super) fn connect_page_actions(self: &Rc<Self>) {
        let page = &self.page;
        let on_click = |button: &gtk4::Button, action: fn(&Rc<Self>)| {
            let weak = Rc::downgrade(self);
            button.connect_clicked(move |_| {
                if let Some(c) = weak.upgrade() {
                    action(&c);
                }
            });
        };
        on_click(&page.cancel_btn, |c| c.close_all());
        on_click(&page.refresh_btn, |c| c.session.refresh_apps(true));
        on_click(&page.unlock_btn, |c| {
            let _ = c.session.bridge().send_host_unlock_req();
        });
        on_click(&page.audio_switch.button, |c| {
            let (enabled, mute_host) = c.session.audio_preferences();
            c.set_audio(!enabled, mute_host);
        });
        on_click(&page.speakers_switch.button, |c| {
            let (enabled, mute_host) = c.session.audio_preferences();
            c.set_audio(enabled, !mute_host);
        });
        on_click(&page.clipboard_switch.button, |c| {
            let enabled = !c.prefs.borrow().clipboard_sync;
            c.prefs.borrow_mut().clipboard_sync = enabled;
            c.prefs.borrow().save();
            c.sync_switches();
        });
        let weak = Rc::downgrade(self);
        page.search_entry.connect_search_changed(move |_| {
            if let Some(c) = weak.upgrade() {
                c.queue_page_refresh();
            }
        });
    }

    /// Several events often arrive together, and closing a window fires while the window map is borrowed.
    pub(super) fn queue_page_refresh(self: &Rc<Self>) {
        if self.refresh_queued.replace(true) {
            return;
        }
        let weak = Rc::downgrade(self);
        glib::idle_add_local_once(move || {
            if let Some(c) = weak.upgrade() {
                c.refresh_queued.set(false);
                c.refresh_page();
                c.notify_changed();
            }
        });
    }

    fn refresh_page(self: &Rc<Self>) {
        let phase = self.phase();
        let connected = phase == SessionPhase::Connected;
        let page = &self.page;
        page.spinner.set_visible(phase == SessionPhase::Connecting);
        page.spinner.set_spinning(phase == SessionPhase::Connecting);
        page.cancel_btn.set_visible(phase == SessionPhase::Connecting);
        page.status_row
            .set_visible(!page.status_label.text().is_empty() || page.unlock_btn.is_visible());
        page.sections.set_visible(connected);
        page.switch_bar.set_visible(connected);
        if !connected {
            return;
        }
        self.refresh_displays();
        self.refresh_open_windows();
        self.refresh_apps_grid();
        self.sync_switches();
    }

    // Displays

    fn supports_multi_display(&self) -> bool {
        self.cached_apps
            .borrow()
            .iter()
            .any(|app| app.bundle_id == FULL_DESKTOP_BUNDLE_ID && app.multi_display)
    }

    fn display_tiles(&self) -> Vec<DisplayTile> {
        let mut displays: Vec<RemoteAppWindowBrief> = self
            .cached_apps
            .borrow()
            .iter()
            .find(|app| app.bundle_id == FULL_DESKTOP_BUNDLE_ID)
            .map(|app| app.windows.clone())
            .unwrap_or_default();
        if displays.is_empty() {
            // An older remote side with one display does not describe it.
            displays.push(RemoteAppWindowBrief {
                window_id: FULL_DESKTOP_WINDOW_ID,
                ..Default::default()
            });
        }
        let parsed: Vec<_> = displays.iter().map(|d| parse_display_title(&d.title)).collect();
        let sizes = thumbnail_sizes(&parsed.iter().map(|p| p.2).collect::<Vec<_>>());
        displays
            .iter()
            .zip(parsed)
            .zip(sizes)
            .map(|((display, (name, resolution, _)), size)| {
                let window = self.window_showing(display.window_id);
                DisplayTile {
                    id: display.window_id,
                    role: if display.location_hint == "副屏" {
                        tr("副屏", "Secondary")
                    } else {
                        tr("主屏", "Primary")
                    },
                    name,
                    resolution,
                    size,
                    is_open: window.is_some(),
                    is_throttled: window.is_some_and(|id| self.is_throttled(id)),
                }
            })
            .collect()
    }

    /// On slower links the remote side lowers the frame rate of a window that is visible but not in use.
    fn is_throttled(&self, window_id: u32) -> bool {
        let path = self.visibility_path.borrow();
        // Empty until the first link report arrives.
        if path.0.is_empty() || path.0.eq_ignore_ascii_case("lan") {
            return false;
        }
        self.last_visibility
            .borrow()
            .as_ref()
            .is_some_and(|(focus, hidden)| {
                *focus != 0 && *focus != window_id && !hidden.contains(&window_id)
            })
    }

    fn refresh_displays(self: &Rc<Self>) {
        let tiles = self.display_tiles();
        let multi = self.supports_multi_display();
        let next = Some((tiles.clone(), multi));
        if self.drawn.borrow().displays == next {
            return;
        }
        self.drawn.borrow_mut().displays = next;

        let host = &self.page.displays_box;
        while let Some(child) = host.first_child() {
            host.remove(&child);
        }
        // Two or more displays fill the width, so the status goes below them.
        let (orientation, spacing) = if tiles.len() > 1 {
            (gtk4::Orientation::Vertical, 14)
        } else {
            (gtk4::Orientation::Horizontal, 20)
        };
        let panel = gtk4::Box::new(orientation, spacing);
        panel.add_css_class("sp-displays");

        let monitors = gtk4::Box::new(gtk4::Orientation::Horizontal, 6);
        monitors.set_halign(gtk4::Align::Start);
        monitors.set_valign(gtk4::Align::Center);
        for tile in &tiles {
            monitors.append(&self.monitor(tile));
        }
        panel.append(&monitors);
        panel.append(&self.display_status(&tiles, multi));
        host.append(&panel);
    }

    fn monitor(self: &Rc<Self>, tile: &DisplayTile) -> gtk4::Overlay {
        let badge = if tile.is_throttled {
            format!("{} · {}", tile.role, tr("已降帧", "Reduced FPS"))
        } else if tile.is_open {
            format!("{} · {}", tile.role, tr("正在查看", "Viewing"))
        } else {
            tile.role.to_string()
        };
        let content = gtk4::Box::new(gtk4::Orientation::Vertical, 1);
        let badge_label = line_label(&badge);
        badge_label.add_css_class("caption-heading");
        badge_label.add_css_class(if tile.is_open { "accent" } else { "dim-label" });
        badge_label.set_vexpand(true);
        badge_label.set_valign(gtk4::Align::Start);
        if tile.is_open {
            badge_label.set_margin_end(18);
        }
        let name = if tile.name.is_empty() {
            tr("整屏桌面", "Full Desktop")
        } else {
            &tile.name
        };
        let name_label = line_label(name);
        name_label.add_css_class("heading");
        let resolution = line_label(&tile.resolution);
        resolution.add_css_class("caption");
        resolution.add_css_class("dim-label");
        content.append(&badge_label);
        content.append(&name_label);
        content.append(&resolution);

        let button = gtk4::Button::new();
        button.set_child(Some(&content));
        button.add_css_class("sp-monitor");
        if tile.is_open {
            button.add_css_class("open");
        }
        button.set_tooltip_text(Some(name));
        button.update_property(&[gtk4::accessible::Property::Label(&format!(
            "{badge}, {name} {}",
            tile.resolution
        ))]);
        let id = tile.id;
        self.on_clicked(&button, move |c| c.open_display(id));

        let overlay = gtk4::Overlay::new();
        overlay.set_size_request(tile.size.0, tile.size.1);
        overlay.set_valign(gtk4::Align::End);
        overlay.set_hexpand(false);
        overlay.set_child(Some(&button));
        if tile.is_open {
            let close = close_button(24, tile.role);
            close.set_halign(gtk4::Align::End);
            close.set_valign(gtk4::Align::Start);
            close.set_margin_top(5);
            close.set_margin_end(5);
            self.on_clicked(&close, move |c| c.close_display(id));
            overlay.add_overlay(&close);
        }
        overlay
    }

    fn display_status(self: &Rc<Self>, tiles: &[DisplayTile], multi: bool) -> gtk4::Box {
        let open: Vec<&DisplayTile> = tiles.iter().filter(|t| t.is_open).collect();
        let all_open = open.len() == tiles.len();
        let can_open_all = tiles.len() > 1 && multi;

        let title = if open.is_empty() {
            tr("未打开", "Not open").to_string()
        } else if tiles.len() == 2 && all_open {
            tr("两块屏都在查看", "Viewing both displays").to_string()
        } else if tiles.len() > 1 && all_open {
            if crate::i18n::is_chinese() {
                format!("{} 块屏都在查看", tiles.len())
            } else {
                format!("Viewing all {} displays", tiles.len())
            }
        } else {
            let roles: Vec<&str> = open.iter().map(|t| t.role).collect();
            format!("{}{}", tr("正在查看", "Viewing: "), roles.join(" + "))
        };
        let hint = if tiles.len() == 1 {
            if open.is_empty() {
                tr("点屏幕打开整屏桌面", "Click the display to open the full desktop")
            } else {
                tr("桌面窗口已打开", "The desktop window is open")
            }
        } else if open.is_empty() {
            tr("点任意一块屏开始查看", "Click a display to start viewing")
        } else if !can_open_all {
            tr(
                "远端版本较旧，一次只能看一块屏，点另一块切换",
                "The remote version is older and shows one display at a time. Click another to switch.",
            )
        } else if all_open {
            tr(
                "每块屏一个独立窗口，可分别拖到本机的显示器上",
                "Each display has its own window. Drag them to your local displays.",
            )
        } else {
            tr("点另一块屏可同时查看", "Click another display to view it too")
        };
        let closes = if can_open_all { all_open } else { !open.is_empty() };
        let action = match (can_open_all, closes) {
            (true, true) => tr("全部关闭", "Close All"),
            (true, false) => tr("全部打开", "Open All"),
            (false, true) => tr("关闭桌面", "Close Desktop"),
            (false, false) => tr("打开主屏", "Open Primary"),
        };

        let column = gtk4::Box::new(gtk4::Orientation::Vertical, 4);
        column.set_hexpand(true);
        column.set_valign(gtk4::Align::Center);
        let title_label = gtk4::Label::new(Some(&title));
        title_label.set_xalign(0.0);
        title_label.add_css_class("heading");
        let hint_label = gtk4::Label::new(Some(hint));
        hint_label.set_xalign(0.0);
        hint_label.set_wrap(true);
        hint_label.add_css_class("caption");
        hint_label.add_css_class("dim-label");
        let button = gtk4::Button::with_label(action);
        button.set_valign(gtk4::Align::Center);
        if !closes {
            button.add_css_class("suggested-action");
        }
        let targets: Vec<u32> = if closes {
            open.iter().map(|t| t.id).collect()
        } else if can_open_all {
            tiles.iter().filter(|t| !t.is_open).map(|t| t.id).collect()
        } else {
            tiles.iter().take(1).map(|t| t.id).collect()
        };
        self.on_clicked(&button, move |c| {
            for &id in &targets {
                if closes {
                    c.close_display(id);
                } else {
                    c.open_display(id);
                }
            }
        });
        column.append(&title_label);
        column.append(&hint_label);
        let row = gtk4::Box::new(gtk4::Orientation::Horizontal, 16);
        row.append(&column);
        row.append(&button);
        row
    }

    // Open windows

    fn refresh_open_windows(self: &Rc<Self>) {
        let rows = {
            let apps = self.cached_apps.borrow();
            let mut rows: Vec<OpenWindowRow> = self
                .proxy_windows
                .borrow()
                .values()
                // Desktop windows have their own controls above.
                .filter(|pw| !is_desktop_window(pw.window_id))
                .map(|pw| {
                    let app = apps
                        .iter()
                        .find(|a| a.windows.iter().any(|w| w.window_id == pw.window_id));
                    let shown = pw.gtk_win.title().unwrap_or_default();
                    OpenWindowRow {
                        window_id: pw.window_id,
                        title: shown.strip_suffix(" — SoloPane").unwrap_or(&shown).to_string(),
                        bundle_id: app.map(|a| a.bundle_id.clone()).unwrap_or_default(),
                        has_icon: app.is_some_and(|a| !a.icon_png_b64.is_empty()),
                    }
                })
                .collect();
            rows.sort_by(|a, b| {
                (a.title.to_lowercase(), a.window_id).cmp(&(b.title.to_lowercase(), b.window_id))
            });
            rows
        };
        if self.drawn.borrow().windows.as_ref() == Some(&rows) {
            return;
        }
        self.drawn.borrow_mut().windows = Some(rows.clone());

        self.page.windows_section.set_visible(!rows.is_empty());
        self.page.windows_title.set_text(&format!(
            "{} {}",
            tr("已打开的窗口", "Open Windows"),
            rows.len()
        ));
        clear_grid(&self.page.windows_grid);
        for row in &rows {
            let content = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
            content.append(&self.app_icon(&row.bundle_id, 20));
            content.append(&line_label(&row.title));
            let focus = gtk4::Button::new();
            focus.set_child(Some(&content));
            focus.add_css_class("sp-plain");
            focus.set_hexpand(true);
            focus.set_tooltip_text(Some(&row.title));
            let close = close_button(28, &row.title);
            close.set_valign(gtk4::Align::Center);
            close.set_margin_end(5);

            let id = row.window_id;
            self.on_clicked(&focus, move |c| {
                c.present_window(id);
            });
            self.on_clicked(&close, move |c| c.close_window(id));

            let card = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
            card.add_css_class("sp-card");
            card.set_size_request(210, 40);
            card.append(&focus);
            card.append(&close);
            append_cell(&self.page.windows_grid, &card);
        }
    }

    // Remote apps

    /// Marks apps that appeared since the last list, and keeps known cards in place.
    pub(super) fn note_app_changes(self: &Rc<Self>, apps: &[RemoteAppSummary]) {
        let running: Vec<String> = apps
            .iter()
            .filter(|a| !a.is_installed_only && a.bundle_id != FULL_DESKTOP_BUNDLE_ID)
            .map(|a| a.bundle_id.clone())
            .collect();
        let previous = self.app_order.borrow().clone();
        if !previous.is_empty() {
            let added: Vec<String> =
                running.iter().filter(|id| !previous.contains(id)).cloned().collect();
            if !added.is_empty() {
                self.just_opened.borrow_mut().extend(added.iter().cloned());
                let weak = Rc::downgrade(self);
                glib::timeout_add_local_once(Duration::from_secs(3), move || {
                    if let Some(c) = weak.upgrade() {
                        c.just_opened.borrow_mut().retain(|id| !added.contains(id));
                        c.queue_page_refresh();
                    }
                });
            }
        }
        *self.app_order.borrow_mut() = stable_order(&previous, &running);
    }

    fn app_cards(&self) -> Vec<AppCard> {
        let query = self.page.search_entry.text().trim().to_lowercase();
        let open_ids: HashSet<u32> = self.proxy_windows.borrow().keys().copied().collect();
        let just_opened = self.just_opened.borrow();
        let order = self.app_order.borrow();
        let apps = self.cached_apps.borrow();
        let mut shown: Vec<&RemoteAppSummary> = apps
            .iter()
            .filter(|a| a.bundle_id != FULL_DESKTOP_BUNDLE_ID)
            .filter(|a| {
                query.is_empty()
                    || [&a.name, &a.english_name, &a.bundle_id]
                        .iter()
                        .any(|text| text.to_lowercase().contains(&query))
            })
            .collect();
        shown.sort_by_key(|a| {
            order.iter().position(|id| *id == a.bundle_id).unwrap_or(usize::MAX)
        });
        shown
            .into_iter()
            .map(|app| {
                let is_open = app.windows.iter().any(|w| open_ids.contains(&w.window_id));
                let subtitle = if app.is_installed_only {
                    tr("点击启动", "Click to launch").to_string()
                } else if is_open {
                    tr("已打开", "Open").to_string()
                } else if just_opened.contains(&app.bundle_id) {
                    tr("刚打开", "Just opened").to_string()
                } else {
                    format!("{} {}", app.window_count, tr("个窗口", "window(s)"))
                };
                AppCard {
                    bundle_id: app.bundle_id.clone(),
                    name: app.name.clone(),
                    subtitle,
                    is_open,
                    is_installed_only: app.is_installed_only,
                    window_id: app.windows.first().map_or(0, |w| w.window_id),
                    quit_pid: (!app.is_installed_only && !app.cannot_quit && app.pid > 0)
                        .then_some(app.pid),
                    icon_len: app.icon_png_b64.len(),
                }
            })
            .collect()
    }

    fn refresh_apps_grid(self: &Rc<Self>) {
        let page = &self.page;
        let multi = self.supports_multi_display();
        page.auto_sync.set_visible(multi);
        // An older remote side only answers when asked.
        page.refresh_btn.set_visible(!multi);

        let cards = self.app_cards();
        page.syncing.set_visible(self.cached_apps.borrow().is_empty());
        if self.drawn.borrow().apps.as_ref() == Some(&cards) {
            return;
        }
        self.drawn.borrow_mut().apps = Some(cards.clone());

        clear_grid(&page.running_grid);
        clear_grid(&page.installed_grid);
        let (installed, running): (Vec<_>, Vec<_>) =
            cards.iter().partition(|card| card.is_installed_only);
        page.apps_title.set_text(&format!(
            "{} {}",
            tr("正在运行的应用", "Running Apps"),
            running.len()
        ));
        page.installed_title.set_text(&format!(
            "{} {}",
            tr("已安装的应用", "Installed Apps"),
            installed.len()
        ));
        page.installed_section.set_visible(!installed.is_empty());
        for card in running {
            append_cell(&page.running_grid, &self.app_card(card));
        }
        for card in installed {
            append_cell(&page.installed_grid, &self.app_card(card));
        }
    }

    fn app_card(self: &Rc<Self>, card: &AppCard) -> gtk4::Box {
        let content = gtk4::Box::new(gtk4::Orientation::Horizontal, 10);
        content.append(&self.app_icon(&card.bundle_id, 26));
        let text = gtk4::Box::new(gtk4::Orientation::Vertical, 1);
        text.set_valign(gtk4::Align::Center);
        let name = line_label(&card.name);
        let subtitle = line_label(&card.subtitle);
        subtitle.add_css_class("caption");
        subtitle.add_css_class(if card.is_open { "accent" } else { "dim-label" });
        text.append(&name);
        text.append(&subtitle);
        content.append(&text);

        let open = gtk4::Button::new();
        open.set_child(Some(&content));
        open.add_css_class("sp-plain");
        open.set_hexpand(true);
        open.set_tooltip_text(Some(&card.name));
        let target = card.clone();
        self.on_clicked(&open, move |c| c.open_app(&target));

        let row = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        row.add_css_class("sp-card");
        if card.is_open {
            row.add_css_class("open");
        }
        row.set_size_request(172, 48);
        row.append(&open);
        if let Some(pid) = card.quit_pid {
            let quit = gtk4::Button::from_icon_name("system-shutdown-symbolic");
            quit.add_css_class("flat");
            quit.add_css_class("sp-quit");
            quit.set_valign(gtk4::Align::Center);
            quit.set_margin_end(5);
            let label = format!("{} {}", tr("退出远端应用", "Quit remote app"), card.name);
            quit.set_tooltip_text(Some(&label));
            quit.update_property(&[gtk4::accessible::Property::Label(&label)]);
            let (bundle_id, window_id) = (card.bundle_id.clone(), card.window_id);
            self.on_clicked(&quit, move |c| {
                let _ = c.session.bridge().send_app_action(3, &bundle_id, pid, window_id);
            });
            row.append(&quit);
        }
        row
    }

    fn open_app(self: &Rc<Self>, card: &AppCard) {
        // The card may have been drawn just before the app's window opened or closed.
        let open: Vec<u32> = {
            let windows = self.proxy_windows.borrow();
            self.cached_apps
                .borrow()
                .iter()
                .filter(|a| a.bundle_id == card.bundle_id)
                .flat_map(|a| a.windows.iter().map(|w| w.window_id))
                .filter(|id| windows.contains_key(id))
                .collect()
        };
        if !open.is_empty() {
            for id in open {
                self.present_window(id);
            }
            return;
        }
        if card.is_installed_only {
            let _ = self.session.bridge().send_app_action(0, &card.bundle_id, 0, 0);
        }
        self.session.start_app_window(&card.bundle_id, card.window_id);
    }

    fn app_icon(&self, bundle_id: &str, size: i32) -> gtk4::Image {
        let apps = self.cached_apps.borrow();
        let encoded = apps
            .iter()
            .find(|a| a.bundle_id == bundle_id)
            .map(|a| a.icon_png_b64.as_str())
            .unwrap_or_default();
        let mut cache = self.icons.borrow_mut();
        let cached = cache
            .get(bundle_id)
            .filter(|(len, _)| *len == encoded.len())
            .map(|(_, texture)| texture.clone());
        let texture = cached.or_else(|| {
            let png = BASE64_STD.decode(encoded).ok().filter(|png| !png.is_empty())?;
            let texture = gdk::Texture::from_bytes(&glib::Bytes::from_owned(png)).ok()?;
            cache.insert(bundle_id.to_string(), (encoded.len(), texture.clone()));
            Some(texture)
        });
        let image = match &texture {
            Some(texture) => gtk4::Image::from_paintable(Some(texture)),
            None => gtk4::Image::from_icon_name("application-x-executable"),
        };
        image.set_pixel_size(size);
        image
    }

    // Switches

    /// Clipboard sync can also change in the settings window.
    pub fn sync_switches(&self) {
        let page = &self.page;
        let (audio, mute_host) = self.session.audio_preferences();
        page.audio_switch.set(
            audio,
            if audio {
                tr("已开启，本机能听到", "On, you hear it here")
            } else {
                tr("已关闭，本机听不到", "Off, silent here")
            },
        );
        // Without playback here the remote side captures no audio, so it cannot silence its speakers.
        page.speakers_switch.button.set_sensitive(audio);
        page.speakers_switch.set(
            !audio || !mute_host,
            if !audio {
                tr("外放中，本机播放时可关", "Playing there. Needs sound here to turn off")
            } else if mute_host {
                tr("已关闭，远端不出声", "Off, silent there")
            } else {
                tr("已开启，远端会外放", "On, it plays there too")
            },
        );
        let clipboard = self.prefs.borrow().clipboard_sync;
        page.clipboard_switch.set(
            clipboard,
            if clipboard {
                tr("已开启，复制后自动同步", "On, copies sync both ways")
            } else {
                tr("已关闭，各用各的剪贴板", "Off, clipboards stay separate")
            },
        );
    }

    fn on_clicked(self: &Rc<Self>, button: &gtk4::Button, action: impl Fn(&Rc<Self>) + 'static) {
        let weak: Weak<Self> = Rc::downgrade(self);
        button.connect_clicked(move |_| {
            if let Some(c) = weak.upgrade() {
                action(&c);
            }
        });
    }
}

/// The wrapper would otherwise be a second Tab stop around the button inside it.
fn append_cell(grid: &gtk4::FlowBox, child: &impl IsA<gtk4::Widget>) {
    let cell = gtk4::FlowBoxChild::new();
    cell.set_focusable(false);
    cell.set_child(Some(child));
    grid.append(&cell);
}

fn line_label(text: &str) -> gtk4::Label {
    let label = gtk4::Label::new(Some(text));
    label.set_xalign(0.0);
    label.set_ellipsize(gtk4::pango::EllipsizeMode::End);
    // Long names must not widen their cell.
    label.set_max_width_chars(8);
    label.set_hexpand(true);
    label
}

fn close_button(size: i32, name: &str) -> gtk4::Button {
    let button = gtk4::Button::from_icon_name("window-close-symbolic");
    button.add_css_class("flat");
    button.add_css_class("sp-close");
    button.set_size_request(size, size);
    let label = if crate::i18n::is_chinese() {
        format!("关闭「{name}」窗口")
    } else {
        format!("Close {name}")
    };
    button.set_tooltip_text(Some(&label));
    button.update_property(&[gtk4::accessible::Property::Label(&label)]);
    button
}

fn stable_order(previous: &[String], running: &[String]) -> Vec<String> {
    let mut order: Vec<String> =
        previous.iter().filter(|id| running.contains(id)).cloned().collect();
    for id in running {
        if !order.contains(id) {
            order.push(id.clone());
        }
    }
    order
}

/// Splits the "name · width×height" title the remote side sends for a display.
fn parse_display_title(title: &str) -> (String, String, (f64, f64)) {
    if let Some((name, resolution)) = title.rsplit_once(" · ") {
        if let Some((w, h)) = resolution.split_once('×') {
            if let (Ok(w), Ok(h)) = (w.trim().parse::<f64>(), h.trim().parse::<f64>()) {
                if w > 0.0 && h > 0.0 {
                    return (name.to_string(), resolution.to_string(), (w, h));
                }
            }
        }
    }
    (title.to_string(), String::new(), (1920.0, 1080.0))
}

/// One scale for all displays so their relative sizes stay true, with a floor that keeps the text readable.
fn thumbnail_sizes(pixels: &[(f64, f64)]) -> Vec<(i32, i32)> {
    let widest = pixels.iter().fold(1.0_f64, |m, p| m.max(p.0));
    let tallest = pixels.iter().fold(1.0_f64, |m, p| m.max(p.1));
    let total: f64 = pixels.iter().map(|p| p.0).sum::<f64>().max(1.0);
    let limit = if pixels.len() == 1 { (178.0, 100.0) } else { (214.0, 120.0) };
    let scale = (limit.0 / widest).min(limit.1 / tallest).min(440.0 / total);
    pixels
        .iter()
        .map(|p| {
            (
                (p.0 * scale).round().max(112.0) as i32,
                (p.1 * scale).round().max(72.0) as i32,
            )
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn display_titles_split_into_name_and_resolution() {
        let (name, resolution, pixels) = parse_display_title("Dell · U2720Q · 3840×2160");
        assert_eq!((name.as_str(), resolution.as_str()), ("Dell · U2720Q", "3840×2160"));
        assert_eq!(pixels, (3840.0, 2160.0));
        let (name, resolution, pixels) = parse_display_title("Built-in");
        assert_eq!((name.as_str(), resolution.as_str()), ("Built-in", ""));
        assert_eq!(pixels, (1920.0, 1080.0));
    }

    #[test]
    fn thumbnails_share_one_scale_and_stay_readable() {
        assert_eq!(thumbnail_sizes(&[(1920.0, 1080.0)]), [(178, 100)]);
        let sizes = thumbnail_sizes(&[(3840.0, 2160.0), (1920.0, 1080.0)]);
        assert_eq!(sizes, [(213, 120), (112, 72)]);
    }

    #[test]
    fn known_apps_keep_their_place() {
        let ids = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(
            stable_order(&ids(&["a", "b", "c"]), &ids(&["d", "c", "a"])),
            ids(&["a", "c", "d"])
        );
    }
}
