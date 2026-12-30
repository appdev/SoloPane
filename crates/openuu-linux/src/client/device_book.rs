use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::models::{app_config_dir, SavedDevice, TrustedPeerModel};

impl SavedDevice {
    pub fn matches_target(&self, target: &str) -> bool {
        // Ticket payloads are case-sensitive base64, unlike host names.
        let target = target.trim();
        if self.target.starts_with("openuu://") || target.starts_with("openuu://") {
            self.target == target
        } else {
            self.target.eq_ignore_ascii_case(target)
        }
    }
}

pub struct DeviceBookStore {
    path: PathBuf,
    devices: Mutex<Vec<SavedDevice>>,
}

impl DeviceBookStore {
    pub fn load() -> Self {
        let path = app_config_dir().join("device_book.json");
        let list: Vec<SavedDevice> = std::fs::read_to_string(&path)
            .ok()
            .and_then(|raw| serde_json::from_str(&raw).ok())
            .unwrap_or_default();
        Self {
            path,
            devices: Mutex::new(list),
        }
    }

    pub fn list(&self) -> Vec<SavedDevice> {
        self.devices
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn upsert(&self, target: &str, alias: &str, pin: &str, endpoint_id: &str, os: &str) {
        let clean_target = target.trim();
        if clean_target.is_empty() {
            return;
        }
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);

        if let Ok(mut list) = self.devices.lock() {
            if let Some(existing) = list
                .iter_mut()
                .find(|d| d.matches_target(clean_target))
            {
                if !alias.trim().is_empty() {
                    existing.alias = alias.trim().to_string();
                }
                if !pin.trim().is_empty() {
                    existing.pin = pin.trim().to_string();
                }
                if !endpoint_id.trim().is_empty() {
                    existing.endpoint_id = endpoint_id.trim().to_string();
                }
                if !os.trim().is_empty() {
                    existing.os = os.trim().to_string();
                }
                existing.last_connected_ms = now_ms;
            } else {
                list.insert(
                    0,
                    SavedDevice {
                        id: uuid::Uuid::new_v4().to_string(),
                        alias: if alias.trim().is_empty() {
                            clean_target.to_string()
                        } else {
                            alias.trim().to_string()
                        },
                        target: clean_target.to_string(),
                        pin: pin.trim().to_string(),
                        endpoint_id: endpoint_id.trim().to_string(),
                        os: os.trim().to_string(),
                        last_connected_ms: now_ms,
                    },
                );
            }
            self.persist_locked(&list);
        }
    }

    pub fn find(&self, id: &str) -> Option<SavedDevice> {
        self.list().into_iter().find(|d| d.id == id)
    }

    pub fn find_by_target(&self, target: &str) -> Option<SavedDevice> {
        self.list()
            .into_iter()
            .find(|d| d.matches_target(target))
    }

    /// Saves what was typed in the device editor and returns the device's ID.
    pub fn save(&self, original: Option<&SavedDevice>, alias: &str, target: &str, pin: &str) -> Option<String> {
        let target = target.trim();
        let mut list = self.devices.lock().ok()?;
        if target.is_empty() || list.iter().any(|d| {
            Some(&d.id) != original.map(|old| &old.id) && d.matches_target(target)
        }) {
            return None;
        }
        let dev = if let Some(old) = original {
            list.iter_mut().find(|d| d.id == old.id && d.target == old.target)?
        } else {
            list.insert(0, SavedDevice {
                id: uuid::Uuid::new_v4().to_string(),
                ..Default::default()
            });
            &mut list[0]
        };
        if !dev.matches_target(target) {
            // The verified key belongs to the old address.
            dev.endpoint_id.clear();
            dev.os.clear();
            dev.last_connected_ms = 0;
        }
        dev.target = target.to_string();
        dev.alias = match alias.trim() {
            "" => target.to_string(),
            alias => alias.to_string(),
        };
        dev.pin = pin.trim().to_string();
        let id = dev.id.clone();
        self.persist_locked(&list);
        Some(id)
    }

    pub fn remove(&self, id: &str) {
        if let Ok(mut list) = self.devices.lock() {
            list.retain(|d| d.id != id);
            self.persist_locked(&list);
        }
    }

    /// 连上之后记下这条地址背后验证过的公钥，并把同一台设备的其他条目并进来。
    pub fn confirm_identity(&self, target: &str, key: &str, name: &str) {
        if let Ok(mut list) = self.devices.lock() {
            let Some(dev) = list
                .iter_mut()
                .find(|d| d.matches_target(target))
            else {
                return;
            };
            dev.endpoint_id = key.to_string();
            let id = dev.id.clone();
            merge_same_key(&mut list, key, name, Some(&id));
            self.persist_locked(&list);
        }
    }

    /// 清理旧版本留下的重复项。
    pub fn sync_trusted(&self, peers: &[TrustedPeerModel]) {
        if let Ok(mut list) = self.devices.lock() {
            let mut changed = false;
            for tp in peers {
                changed |= adopt_trusted_key(&mut list, tp);
                changed |= merge_same_key(&mut list, &tp.endpoint_id, &tp.device_name, None);
            }
            if changed {
                self.persist_locked(&list);
            }
        }
    }

    fn persist_locked(&self, list: &[SavedDevice]) {
        if let Ok(json) = serde_json::to_string_pretty(list) {
            let _ = std::fs::write(&self.path, json);
        }
    }
}

fn device_code(target: &str) -> Option<String> {
    let bare: String = target
        .chars()
        .filter(|c| !c.is_whitespace() && *c != '-')
        .collect();
    (bare.len() == 9 && bare.bytes().all(|b| b.is_ascii_digit())).then_some(bare)
}

/// 设备码、公钥地址和连接串都绑定在公钥上，目标对得上就能补公钥；只有 IP 的不补。
fn adopt_trusted_key(list: &mut [SavedDevice], tp: &TrustedPeerModel) -> bool {
    if tp.endpoint_id.is_empty() {
        return false;
    }
    let code = device_code(&tp.device_code);
    let mut changed = false;
    for d in list.iter_mut().filter(|d| d.endpoint_id.is_empty()) {
        if (code.is_some() && device_code(&d.target) == code)
            || d.target == tp.endpoint_id
            || (!tp.last_ticket.is_empty() && d.target == tp.last_ticket)
        {
            d.endpoint_id = tp.endpoint_id.clone();
            changed = true;
        }
    }
    changed
}

/// 公钥相同才是同一台设备；名字相同或对方自报的设备 ID 相同都不算。
fn merge_same_key(list: &mut Vec<SavedDevice>, key: &str, name: &str, keep: Option<&str>) -> bool {
    if key.is_empty() {
        return false;
    }
    let mut same: Vec<SavedDevice> = list
        .iter()
        .filter(|d| d.endpoint_id == key)
        .cloned()
        .collect();
    if same.len() < 2 {
        return false;
    }
    same.sort_by_key(|d| (Some(d.id.as_str()) != keep, std::cmp::Reverse(d.last_connected_ms)));
    let mut kept = same.remove(0);
    let is_default = |d: &SavedDevice| d.alias.is_empty() || d.alias == d.target || d.alias == name;
    if is_default(&kept) {
        if let Some(custom) = same.iter().find(|d| !is_default(d)) {
            kept.alias = custom.alias.clone();
        }
    }
    for other in &same {
        if kept.pin.is_empty() {
            kept.pin = other.pin.clone();
        }
        if kept.os.is_empty() {
            kept.os = other.os.clone();
        }
        kept.last_connected_ms = kept.last_connected_ms.max(other.last_connected_ms);
    }
    list.retain(|d| d.endpoint_id != key || d.id == kept.id);
    if let Some(slot) = list.iter_mut().find(|d| d.id == kept.id) {
        *slot = kept;
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dev(id: &str, target: &str, key: &str, alias: &str, ms: u64) -> SavedDevice {
        SavedDevice {
            id: id.into(),
            alias: alias.into(),
            target: target.into(),
            pin: String::new(),
            endpoint_id: key.into(),
            os: String::new(),
            last_connected_ms: ms,
        }
    }

    #[test]
    fn ticket_payload_is_case_sensitive() {
        let ticket = dev("a", "openuu://AbC", "K", "A", 1);
        assert!(!ticket.matches_target("openuu://abc"));
        assert!(ticket.matches_target(" openuu://AbC "));
    }

    #[test]
    fn editing_never_overwrites_another_device() {
        let book = DeviceBookStore {
            path: PathBuf::new(),
            devices: Mutex::new(vec![dev("a", "one", "K", "A", 1)]),
        };
        let old = book.find("a").unwrap();
        let b = book.save(None, "B", "two", "secret").unwrap();
        for original in [None, Some(&old)] {
            assert!(book.save(original, "", " TWO ", "").is_none());
        }
        assert_eq!(book.find(&b).unwrap().pin, "secret");
        assert_eq!(book.find("a").unwrap().target, "one");
        book.save(Some(&old), "", "three", "new").unwrap();
        let changed = book.find("a").unwrap();
        assert_eq!(changed.pin, "new");
        assert!(changed.endpoint_id.is_empty());
        assert!(book.save(Some(&old), "", "one", "").is_none());
    }

    #[test]
    fn verified_routes_become_one_entry() {
        let mut list = vec![dev("a", "123456789", "K", "书房", 9), dev("b", "10.0.0.2", "K", "10.0.0.2", 1)];
        list[0].pin = "pin".into();
        assert!(merge_same_key(&mut list, "K", "Mac mini", Some("b")));
        assert_eq!(list.len(), 1);
        assert_eq!((list[0].id.as_str(), list[0].target.as_str()), ("b", "10.0.0.2"));
        assert_eq!((list[0].alias.as_str(), list[0].pin.as_str()), ("书房", "pin"));
    }

    #[test]
    fn unverified_or_other_keys_stay_separate() {
        let mut list = vec![
            dev("a", "123456789", "K", "Mac mini", 1),
            dev("b", "10.0.0.2", "", "Mac mini", 2),
            dev("c", "10.0.0.3", "Z", "Mac mini", 3),
        ];
        assert!(!merge_same_key(&mut list, "K", "Mac mini", None));
        assert!(!merge_same_key(&mut list, "", "Mac mini", None));
        assert_eq!(list.len(), 3);
    }

    #[test]
    fn legacy_entries_are_adopted_only_by_key_bound_targets() {
        let tp = TrustedPeerModel {
            device_id: "X".into(),
            endpoint_id: "K".into(),
            device_code: "123456789".into(),
            ..Default::default()
        };
        let mut list = vec![
            dev("a", "123 456 789", "", "Mac mini", 2),
            dev("b", "K", "", "Mac mini", 1),
            dev("c", "10.0.0.2", "", "Mac mini", 3),
        ];
        assert!(adopt_trusted_key(&mut list, &tp));
        assert!(merge_same_key(&mut list, "K", "Mac mini", None));
        let ids: Vec<_> = list.iter().map(|d| d.id.as_str()).collect();
        assert_eq!(ids, ["a", "c"]);
    }
}
