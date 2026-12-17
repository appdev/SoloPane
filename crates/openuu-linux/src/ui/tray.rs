//! Freedesktop `StatusNotifierItem` D-Bus system tray integration via `ksni`.

use std::sync::Arc;

use async_channel::Sender;

use crate::i18n::tr;

#[derive(Debug, Clone)]
pub enum TrayCommand {
    ShowMainWindow,
    CopyDeviceCode,
    RefreshPin,
    Quit,
}

pub struct OpenUUTray {
    tx: Sender<TrayCommand>,
    device_code: String,
}

impl ksni::Tray for OpenUUTray {
    fn id(&self) -> String {
        "openuu-linux".to_string()
    }

    fn icon_name(&self) -> String {
        "network-transmit-receive".to_string()
    }

    fn title(&self) -> String {
        format!("{} ({})", tr("串门", "SoloPane"), self.device_code)
    }

    fn activate(&mut self, _x: i32, _y: i32) {
        let _ = self.tx.try_send(TrayCommand::ShowMainWindow);
    }

    fn menu(&self) -> Vec<ksni::MenuItem<Self>> {
        use ksni::menu::*;
        vec![
            StandardItem {
                label: tr("显示 串门 主窗口", "Show SoloPane").to_string(),
                activate: Box::new(|tray: &mut Self| {
                    let _ = tray.tx.try_send(TrayCommand::ShowMainWindow);
                }),
                ..Default::default()
            }
            .into(),
            StandardItem {
                label: format!("{}: {}", tr("复制本机设备码", "Copy Device Code"), self.device_code),
                activate: Box::new(|tray: &mut Self| {
                    let _ = tray.tx.try_send(TrayCommand::CopyDeviceCode);
                }),
                ..Default::default()
            }
            .into(),
            StandardItem {
                label: tr("刷新访问验证码", "Refresh Access PIN").to_string(),
                activate: Box::new(|tray: &mut Self| {
                    let _ = tray.tx.try_send(TrayCommand::RefreshPin);
                }),
                ..Default::default()
            }
            .into(),
            MenuItem::Separator,
            StandardItem {
                label: tr("退出 串门", "Quit SoloPane").to_string(),
                activate: Box::new(|tray: &mut Self| {
                    let _ = tray.tx.try_send(TrayCommand::Quit);
                }),
                ..Default::default()
            }
            .into(),
        ]
    }
}

pub fn spawn_system_tray(device_code: String, tx: Sender<TrayCommand>) -> Option<Arc<ksni::Handle<OpenUUTray>>> {
    let service = ksni::TrayService::new(OpenUUTray { tx, device_code });
    let handle = service.handle();
    service.spawn();
    Some(Arc::new(handle))
}
