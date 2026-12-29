//! Main GTK4 / Libadwaita desktop window for OpenUU Linux (Remote Home, Device Book,
//! 5-Layer Link Diagnostics, X11/Wayland Permissions & GNOME Extension Installer, Settings & Updates).

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use gtk4::gdk;
use gtk4::glib;
use gtk4::prelude::*;

use crate::bridge::CoreBridge;
use crate::client::device_book::DeviceBookStore;
use crate::client::proxy_window::SessionWindowController;
use crate::client::session::RemotePeerSession;
use crate::host::platform::{
    detect_host_environment, install_and_enable_gnome_extension, HostBackendKind,
};
use crate::i18n::{set_language, tr, AppLanguage};
use crate::models::{
    app_config_dir, DeviceProbeQuery, DeviceProbeResult, KeyboardInputMode, LinuxPrefs,
    WanConfigModel,
};
use crate::ui::tray::{spawn_system_tray, TrayCommand};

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

pub struct MainWindow {
    app: gtk4::Application,
    win: gtk4::ApplicationWindow,
    core: Arc<CoreBridge>,
    host_ctrl: Arc<dyn HostUiController>,
    device_book: Arc<DeviceBookStore>,
    prefs: Rc<RefCell<LinuxPrefs>>,
    code_label: gtk4::Label,
    pin_label: gtk4::Label,
    host_status_label: gtk4::Label,
    lan_list_box: gtk4::ListBox,
    book_list_box: gtk4::ListBox,
    trusted_list_box: gtk4::ListBox,
    perm_summary_label: gtk4::Label,
    active_sessions: RefCell<Vec<Rc<SessionWindowController>>>,
}

impl MainWindow {
    pub fn build(
        app: &gtk4::Application,
        core: Arc<CoreBridge>,
        host_ctrl: Arc<dyn HostUiController>,
        prefs: LinuxPrefs,
    ) -> Rc<Self> {
        let _ = core.start_discovery();
        let snap = core.identity_snapshot();

        let win = gtk4::ApplicationWindow::builder()
            .application(app)
            .title(tr("串门", "SoloPane"))
            .default_width(940)
            .default_height(640)
            .build();

        let header = gtk4::HeaderBar::new();
        header.set_show_title_buttons(true);
        let header_title = gtk4::Label::new(Some(tr("设备", "Devices")));
        header_title.add_css_class("heading");
        header.set_title_widget(Some(&header_title));

        let ver_badge = gtk4::Label::new(Some(&format!("v{}", CoreBridge::core_version())));
        ver_badge.add_css_class("dim-label");
        ver_badge.add_css_class("caption");
        header.pack_end(&ver_badge);
        win.set_titlebar(Some(&header));

        let split = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        let stack = gtk4::Stack::new();
        stack.set_transition_type(gtk4::StackTransitionType::Crossfade);
        stack.set_hexpand(true);
        stack.set_vexpand(true);

        // Native GNOME navigation sidebar: primary views at top, tools quietly anchored at bottom
        let sidebar_box = gtk4::Box::new(gtk4::Orientation::Vertical, 4);
        sidebar_box.set_size_request(216, -1);
        sidebar_box.set_margin_top(10);
        sidebar_box.set_margin_bottom(10);
        sidebar_box.set_margin_start(8);
        sidebar_box.set_margin_end(8);

        let primary_nav = gtk4::ListBox::new();
        primary_nav.add_css_class("navigation-sidebar");
        primary_nav.set_selection_mode(gtk4::SelectionMode::Single);

        let secondary_nav = gtk4::ListBox::new();
        secondary_nav.add_css_class("navigation-sidebar");
        secondary_nav.set_selection_mode(gtk4::SelectionMode::Single);

        let make_nav_row = |icon_name: &str, label_text: &str, page_id: &str| -> gtk4::ListBoxRow {
            let row = gtk4::ListBoxRow::new();
            row.set_widget_name(page_id);
            let h = gtk4::Box::new(gtk4::Orientation::Horizontal, 10);
            h.set_margin_top(7);
            h.set_margin_bottom(7);
            h.set_margin_start(8);
            h.set_margin_end(8);
            let icon = gtk4::Image::from_icon_name(icon_name);
            let lbl = gtk4::Label::new(Some(label_text));
            lbl.set_xalign(0.0);
            lbl.set_hexpand(true);
            h.append(&icon);
            h.append(&lbl);
            row.set_child(Some(&h));
            row
        };

        let row_devices = make_nav_row("computer-symbolic", tr("设备", "Devices"), "devices");
        let row_remote = make_nav_row(
            "network-transmit-receive-symbolic",
            tr("连接与本机", "Connect & Host"),
            "remote",
        );
        primary_nav.append(&row_devices);
        primary_nav.append(&row_remote);

        let spacer = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        spacer.set_vexpand(true);

        let row_diag = make_nav_row(
            "utilities-system-monitor-symbolic",
            tr("链路诊断", "Link Diagnostics"),
            "diag",
        );
        let row_security = make_nav_row(
            "security-high-symbolic",
            tr("安全与权限", "Permissions"),
            "security",
        );
        let row_settings =
            make_nav_row("emblem-system-symbolic", tr("设置", "Settings"), "settings");
        secondary_nav.append(&row_diag);
        secondary_nav.append(&row_security);
        secondary_nav.append(&row_settings);

        sidebar_box.append(&primary_nav);
        sidebar_box.append(&spacer);
        sidebar_box.append(&gtk4::Separator::new(gtk4::Orientation::Horizontal));
        sidebar_box.append(&secondary_nav);

        // Wire mutually exclusive primary/secondary navigation selection
        {
            let stack_c = stack.clone();
            let sec_c = secondary_nav.clone();
            let title_c = header_title.clone();
            primary_nav.connect_row_selected(move |_, row| {
                if let Some(r) = row {
                    sec_c.unselect_all();
                    let name = r.widget_name();
                    stack_c.set_visible_child_name(name.as_str());
                    let title = match name.as_str() {
                        "devices" => tr("设备", "Devices"),
                        _ => tr("连接与本机", "Connect & Host"),
                    };
                    title_c.set_text(title);
                }
            });
        }
        {
            let stack_c = stack.clone();
            let pri_c = primary_nav.clone();
            let title_c = header_title.clone();
            secondary_nav.connect_row_selected(move |_, row| {
                if let Some(r) = row {
                    pri_c.unselect_all();
                    let name = r.widget_name();
                    stack_c.set_visible_child_name(name.as_str());
                    let title = match name.as_str() {
                        "diag" => tr("链路诊断", "Link Diagnostics"),
                        "security" => tr("安全与权限", "Permissions"),
                        _ => tr("设置", "Settings"),
                    };
                    title_c.set_text(title);
                }
            });
        }

        split.append(&sidebar_box);
        split.append(&gtk4::Separator::new(gtk4::Orientation::Vertical));
        split.append(&stack);
        win.set_child(Some(&split));

        let code_label = gtk4::Label::new(Some(&if snap.formatted_code.is_empty() {
            "--- --- ---".to_string()
        } else {
            snap.formatted_code.clone()
        }));
        code_label.add_css_class("title-1");
        code_label.set_selectable(true);

        let pin_label = gtk4::Label::new(Some(&host_ctrl.active_pin()));
        pin_label.add_css_class("title-2");
        pin_label.set_selectable(true);

        let host_status_label = gtk4::Label::new(None);
        host_status_label.set_xalign(0.0);
        host_status_label.add_css_class("dim-label");

        let lan_list_box = gtk4::ListBox::new();
        lan_list_box.set_selection_mode(gtk4::SelectionMode::None);
        lan_list_box.add_css_class("boxed-list");

        let book_list_box = gtk4::ListBox::new();
        book_list_box.set_selection_mode(gtk4::SelectionMode::None);
        book_list_box.add_css_class("boxed-list");

        let trusted_list_box = gtk4::ListBox::new();
        trusted_list_box.set_selection_mode(gtk4::SelectionMode::None);
        trusted_list_box.add_css_class("boxed-list");

        let perm_summary_label = gtk4::Label::new(None);
        perm_summary_label.set_xalign(0.0);
        perm_summary_label.set_wrap(true);

        let mw = Rc::new(Self {
            app: app.clone(),
            win: win.clone(),
            core: core.clone(),
            host_ctrl,
            device_book: Arc::new(DeviceBookStore::load()),
            prefs: Rc::new(RefCell::new(prefs)),
            code_label,
            pin_label,
            host_status_label,
            lan_list_box,
            book_list_box,
            trusted_list_box,
            perm_summary_label,
            active_sessions: RefCell::new(Vec::new()),
        });

        stack.add_titled(
            &mw.build_device_book_page(),
            Some("devices"),
            tr("设备", "Devices"),
        );
        stack.add_titled(
            &mw.build_remote_home_page(),
            Some("remote"),
            tr("连接与本机", "Connect & Host"),
        );
        stack.add_titled(
            &mw.build_diagnostics_page(),
            Some("diag"),
            tr("链路诊断", "Link Diagnostics"),
        );
        stack.add_titled(
            &mw.build_permissions_page(),
            Some("security"),
            tr("安全与权限", "Permissions"),
        );
        stack.add_titled(
            &mw.build_settings_page(),
            Some("settings"),
            tr("设置", "Settings"),
        );
        primary_nav.select_row(Some(&row_devices));

        mw.refresh_identity_and_status();
        mw.refresh_lan_peers();
        mw.device_book.sync_trusted(&mw.core.identity_snapshot().trusted_peers);
        mw.refresh_device_book(None);
        mw.refresh_permissions_and_trusted();

        // Background refresh timer for identity (9-digit WAN code), LAN mDNS peers & permission state
        {
            let m = mw.clone();
            glib::timeout_add_local(Duration::from_millis(2500), move || {
                m.refresh_identity_and_status();
                m.refresh_lan_peers();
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
                        TrayCommand::RefreshPin => {
                            let strong = m.prefs.borrow().strong_pin;
                            let new_pin = m.host_ctrl.regenerate_pin(strong);
                            m.pin_label.set_text(&new_pin);
                            m.prefs.borrow_mut().host_pin = new_pin;
                            m.prefs.borrow().save();
                        }
                        TrayCommand::Quit => m.app.quit(),
                    }
                }
            });
        }

        win.present();
        mw
    }

    fn build_remote_home_page(self: &Rc<Self>) -> gtk4::ScrolledWindow {
        let scroller = gtk4::ScrolledWindow::builder()
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .build();
        let page = gtk4::Box::new(gtk4::Orientation::Vertical, 18);
        page.set_margin_top(20);
        page.set_margin_bottom(20);
        page.set_margin_start(24);
        page.set_margin_end(24);

        // 1. Local Identity & Host Sharing Card (Native Adwaita Card)
        let host_frame = gtk4::Frame::new(None);
        host_frame.add_css_class("card");
        let host_box = gtk4::Box::new(gtk4::Orientation::Vertical, 12);
        host_box.set_margin_top(14);
        host_box.set_margin_bottom(14);
        host_box.set_margin_start(16);
        host_box.set_margin_end(16);

        let top_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 24);
        let code_col = gtk4::Box::new(gtk4::Orientation::Vertical, 4);
        code_col.set_hexpand(true);
        let code_cap = gtk4::Label::new(Some(tr("本机设备代码", "This Device Code")));
        code_cap.set_xalign(0.0);
        code_cap.add_css_class("dim-label");
        self.code_label.set_xalign(0.0);
        code_col.append(&code_cap);
        code_col.append(&self.code_label);

        let pin_col = gtk4::Box::new(gtk4::Orientation::Vertical, 4);
        let pin_cap = gtk4::Label::new(Some(tr("访问验证码 (PIN)", "Access PIN")));
        pin_cap.set_xalign(0.0);
        pin_cap.add_css_class("dim-label");
        self.pin_label.set_xalign(0.0);
        pin_col.append(&pin_cap);
        pin_col.append(&self.pin_label);

        top_row.append(&code_col);
        top_row.append(&pin_col);

        let btn_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        let copy_code_btn = gtk4::Button::with_label(tr("复制设备码", "Copy Code"));
        let copy_ticket_btn =
            gtk4::Button::with_label(tr("复制免配置连接票据", "Copy openuu:// Ticket"));
        let regen_pin_btn = gtk4::Button::with_label(tr("刷新验证码", "Refresh PIN"));

        let host_switch = gtk4::Switch::new();
        host_switch.set_active(self.host_ctrl.is_running());
        host_switch.set_valign(gtk4::Align::Center);
        let switch_lbl = gtk4::Label::new(Some(tr("启用受控服务", "Host Service")));

        let spacer = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);

        btn_row.append(&copy_code_btn);
        btn_row.append(&copy_ticket_btn);
        btn_row.append(&regen_pin_btn);
        btn_row.append(&spacer);
        btn_row.append(&switch_lbl);
        btn_row.append(&host_switch);

        {
            let m = self.clone();
            copy_code_btn.connect_clicked(move |_| {
                let snap = m.core.identity_snapshot();
                let txt = if !snap.formatted_code.is_empty() {
                    snap.formatted_code
                } else {
                    m.code_label.text().to_string()
                };
                m.copy_to_clipboard(&txt);
            });
        }
        {
            let m = self.clone();
            copy_ticket_btn.connect_clicked(move |_| {
                let snap = m.core.identity_snapshot();
                if !snap.host_ticket.is_empty() {
                    m.copy_to_clipboard(&snap.host_ticket);
                }
            });
        }
        {
            let m = self.clone();
            regen_pin_btn.connect_clicked(move |_| {
                let strong = m.prefs.borrow().strong_pin;
                let pin = m.host_ctrl.regenerate_pin(strong);
                m.pin_label.set_text(&pin);
                m.prefs.borrow_mut().host_pin = pin;
                m.prefs.borrow().save();
            });
        }
        {
            let m = self.clone();
            host_switch.connect_state_set(move |_, active| {
                let _ = m.host_ctrl.set_enabled(active);
                m.prefs.borrow_mut().host_enabled = active;
                m.prefs.borrow().save();
                m.pin_label.set_text(&m.host_ctrl.active_pin());
                m.refresh_identity_and_status();
                glib::Propagation::Proceed
            });
        }

        host_box.append(&top_row);
        host_box.append(&btn_row);
        host_box.append(&self.host_status_label);
        host_frame.set_child(Some(&host_box));

        // 2. Connect to Remote Device Card (Native Adwaita Card)
        let conn_frame = gtk4::Frame::new(None);
        conn_frame.add_css_class("card");
        let conn_box = gtk4::Box::new(gtk4::Orientation::Vertical, 10);
        conn_box.set_margin_top(14);
        conn_box.set_margin_bottom(14);
        conn_box.set_margin_start(16);
        conn_box.set_margin_end(16);

        let form_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        let target_entry = gtk4::Entry::new();
        target_entry.set_hexpand(true);
        target_entry.set_placeholder_text(Some(tr(
            "输入对方 9 位设备代码、局域网 IP 或 openuu:// 票据",
            "Enter 9-digit Device Code, LAN IP, or openuu:// ticket",
        )));

        let remote_pin_entry = gtk4::PasswordEntry::new();
        remote_pin_entry.set_show_peek_icon(true);
        remote_pin_entry.set_placeholder_text(Some(tr("验证码 (已信任可留空)", "Access PIN")));

        let connect_btn = gtk4::Button::with_label(tr("立即连接", "Connect"));
        connect_btn.add_css_class("suggested-action");

        form_row.append(&target_entry);
        form_row.append(&remote_pin_entry);
        form_row.append(&connect_btn);

        {
            let m = self.clone();
            let te = target_entry.clone();
            let pe = remote_pin_entry.clone();
            connect_btn.connect_clicked(move |_| {
                let target = te.text().trim().to_string();
                let pin = pe.text().trim().to_string();
                if !target.is_empty() {
                    m.launch_client_session("", &target, &pin, "");
                }
            });
        }

        conn_box.append(&form_row);
        conn_frame.set_child(Some(&conn_box));

        // 3. LAN Auto-Discovery Section
        let lan_hdr = gtk4::Label::new(Some(tr(
            "局域网内发现的 串门 设备",
            "Discovered SoloPane Devices on LAN",
        )));
        lan_hdr.set_xalign(0.0);
        lan_hdr.add_css_class("heading");

        page.append(&host_frame);
        page.append(&conn_frame);
        page.append(&lan_hdr);
        page.append(&self.lan_list_box);

        scroller.set_child(Some(&page));
        scroller
    }

    fn build_device_book_page(self: &Rc<Self>) -> gtk4::ScrolledWindow {
        let scroller = gtk4::ScrolledWindow::builder()
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .build();
        let page = gtk4::Box::new(gtk4::Orientation::Vertical, 12);
        page.set_margin_top(20);
        page.set_margin_bottom(20);
        page.set_margin_start(24);
        page.set_margin_end(24);

        let top_bar = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        let title = gtk4::Label::new(Some(tr("已保存的远程设备", "Saved Remote Devices")));
        title.set_xalign(0.0);
        title.set_hexpand(true);
        title.add_css_class("title-3");

        let probe_btn = gtk4::Button::with_label(tr("探测在线状态", "Check Online Status"));
        {
            let m = self.clone();
            probe_btn.connect_clicked(move |btn| {
                btn.set_sensitive(false);
                let queries: Vec<DeviceProbeQuery> = m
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
                let core = m.core.clone();
                let m_inner = m.clone();
                let btn_weak = btn.downgrade();
                glib::MainContext::default().spawn_local(async move {
                    let json = core.probe_devices_online(&queries).await;
                    let parsed: Vec<DeviceProbeResult> =
                        serde_json::from_str(&json).unwrap_or_default();
                    m_inner.refresh_device_book(Some(&parsed));
                    if let Some(b) = btn_weak.upgrade() {
                        b.set_sensitive(true);
                    }
                });
            });
        }

        top_bar.append(&title);
        top_bar.append(&probe_btn);
        page.append(&top_bar);
        page.append(&self.book_list_box);

        scroller.set_child(Some(&page));
        scroller
    }

    fn build_diagnostics_page(self: &Rc<Self>) -> gtk4::Box {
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

    fn build_permissions_page(self: &Rc<Self>) -> gtk4::ScrolledWindow {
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
        self.trusted_list_box.add_css_class("boxed-list");
        trusted_group.append(&trusted_hdr);
        trusted_group.append(&self.trusted_list_box);

        page.append(&env_group);
        page.append(&trusted_group);

        scroller.set_child(Some(&page));
        scroller
    }

    fn build_settings_page(self: &Rc<Self>) -> gtk4::ScrolledWindow {
        let scroller = gtk4::ScrolledWindow::builder()
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .build();
        let page = gtk4::Box::new(gtk4::Orientation::Vertical, 22);
        page.set_margin_top(20);
        page.set_margin_bottom(28);
        page.set_margin_start(28);
        page.set_margin_end(28);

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

        // Helper: GNOME ActionRow-style preference row
        let make_row =
            |title: &str, subtitle: Option<&str>, trailing: &gtk4::Widget| -> gtk4::ListBoxRow {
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
            };

        // Helper: Native GNOME Switch row
        let make_switch_row = |title: &str,
                               subtitle: Option<&str>,
                               active: bool|
         -> (gtk4::ListBoxRow, gtk4::Switch) {
            let sw = gtk4::Switch::new();
            sw.set_active(active);
            let row = make_row(title, subtitle, sw.upcast_ref());
            (row, sw)
        };

        // 1. General & Display Group
        let (general_group, general_list) = make_group(tr("常规与画面", "General & Display"));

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

        general_list.append(&make_row(
            tr("界面语言", "Language"),
            Some(tr("重启应用后生效", "Takes effect after restart")),
            lang_dd.upcast_ref(),
        ));
        general_list.append(&make_row(
            tr("受控端目标帧率", "Host Target FPS"),
            None,
            fps_dd.upcast_ref(),
        ));
        general_list.append(&dyn_res_row);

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

        synergy_list.append(&make_row(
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
        privacy_list.append(&make_row(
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

        wan_list.append(&make_row(
            tr("协调服务器地址", "Coordination URL"),
            None,
            coord_entry.upcast_ref(),
        ));
        wan_list.append(&make_row(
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
                        if v["has_update"].as_bool() == Some(true) {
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

        page.append(&general_group);
        page.append(&synergy_group);
        page.append(&privacy_group);
        page.append(&wan_group);
        page.append(&upd_group);
        scroller.set_child(Some(&page));
        scroller
    }

    fn launch_client_session(self: &Rc<Self>, key: &str, target: &str, pin: &str, alias: &str) {
        let cfg_dir = app_config_dir();
        let port = self.prefs.borrow().host_port;
        let q_mode = self.prefs.borrow().quality_mode;

        match RemotePeerSession::connect_device(key, target, port, pin, Some(&cfg_dir), q_mode) {
            Ok(session) => {
                self.device_book.upsert(target, alias, pin, "", "");
                self.refresh_device_book(None);
                self.confirm_identity_when_connected(session.clone());
                let win_ctrl =
                    SessionWindowController::present(&self.app, session, self.prefs.clone());
                self.active_sessions.borrow_mut().push(win_ctrl);
            }
            Err(err) => {
                self.host_status_label.set_text(&err);
            }
        }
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
                m.refresh_device_book(None);
                return;
            }
        });
    }

    fn refresh_identity_and_status(&self) {
        let snap = self.core.identity_snapshot();
        if !snap.formatted_code.is_empty() {
            self.code_label.set_text(&snap.formatted_code);
        }
        let pin = self.host_ctrl.active_pin();
        if !pin.is_empty() {
            self.pin_label.set_text(&pin);
        }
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

    fn refresh_lan_peers(self: &Rc<Self>) {
        while let Some(child) = self.lan_list_box.first_child() {
            self.lan_list_box.remove(&child);
        }
        let peers = self.core.list_discovered_peers();
        if peers.is_empty() {
            let empty = gtk4::Label::new(Some(tr(
                "正在监听局域网内的其他 串门 设备...",
                "Scanning LAN for SoloPane devices...",
            )));
            empty.set_margin_top(12);
            empty.set_margin_bottom(12);
            empty.add_css_class("dim-label");
            self.lan_list_box.append(&empty);
            return;
        }

        for peer in peers {
            let row = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
            row.set_margin_top(8);
            row.set_margin_bottom(8);
            row.set_margin_start(12);
            row.set_margin_end(12);

            let info = gtk4::Box::new(gtk4::Orientation::Vertical, 2);
            info.set_hexpand(true);
            let name = gtk4::Label::new(Some(&format!("{} ({})", peer.device_name, peer.os)));
            name.set_xalign(0.0);
            name.add_css_class("heading");

            let target = peer.preferred_target();
            let sub = gtk4::Label::new(Some(&target));
            sub.set_xalign(0.0);
            sub.add_css_class("dim-label");
            info.append(&name);
            info.append(&sub);

            let pin_entry = gtk4::PasswordEntry::new();
            pin_entry.set_placeholder_text(Some("PIN"));
            let btn = gtk4::Button::with_label(tr("连接", "Connect"));
            btn.add_css_class("suggested-action");

            let m = self.clone();
            let alias = peer.device_name.clone();
            let pe = pin_entry.clone();
            btn.connect_clicked(move |_| {
                let p = pe.text().trim().to_string();
                m.launch_client_session("", &target, &p, &alias);
            });

            row.append(&info);
            row.append(&pin_entry);
            row.append(&btn);
            self.lan_list_box.append(&row);
        }
    }

    fn refresh_device_book(self: &Rc<Self>, probes: Option<&[DeviceProbeResult]>) {
        while let Some(child) = self.book_list_box.first_child() {
            self.book_list_box.remove(&child);
        }
        let saved = self.device_book.list();
        if saved.is_empty() {
            let empty = gtk4::Label::new(Some(tr("暂无已保存的设备。", "No saved devices yet.")));
            empty.set_margin_top(16);
            empty.set_margin_bottom(16);
            empty.add_css_class("dim-label");
            self.book_list_box.append(&empty);
            return;
        }

        for dev in saved {
            let row = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
            row.set_margin_top(8);
            row.set_margin_bottom(8);
            row.set_margin_start(12);
            row.set_margin_end(12);

            let online_badge = probes
                .and_then(|list| list.iter().find(|p| p.id == dev.id))
                .map(|p| {
                    if p.online {
                        format!(" [Online · {}]", p.via)
                    } else {
                        " [Offline]".to_string()
                    }
                })
                .unwrap_or_default();

            let info = gtk4::Box::new(gtk4::Orientation::Vertical, 2);
            info.set_hexpand(true);
            let name = gtk4::Label::new(Some(&format!("{}{online_badge}", dev.alias)));
            name.set_xalign(0.0);
            name.add_css_class("heading");
            let sub = gtk4::Label::new(Some(&dev.target));
            sub.set_xalign(0.0);
            sub.add_css_class("dim-label");
            info.append(&name);
            info.append(&sub);

            let conn_btn = gtk4::Button::with_label(tr("连接", "Connect"));
            conn_btn.add_css_class("suggested-action");
            let del_btn = gtk4::Button::with_label(tr("移除", "Remove"));

            {
                let m = self.clone();
                let key = dev.endpoint_id.clone();
                let t = dev.target.clone();
                let p = dev.pin.clone();
                let a = dev.alias.clone();
                conn_btn.connect_clicked(move |_| {
                    m.launch_client_session(&key, &t, &p, &a);
                });
            }
            {
                let m = self.clone();
                let id = dev.id.clone();
                del_btn.connect_clicked(move |_| {
                    m.device_book.remove(&id);
                    m.refresh_device_book(None);
                });
            }

            row.append(&info);
            row.append(&conn_btn);
            row.append(&del_btn);
            self.book_list_box.append(&row);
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
        }
    }
}
