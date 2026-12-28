//! Keeps the remote app list complete while the host pushes changes to it.

use crate::models::{RemoteAppSummary, FULL_DESKTOP_BUNDLE_ID};

/// Updates only cover running apps and leave out icons this side already has.
/// Returns the list to show, and whether an app closed that the host may still offer as an installed one.
pub(super) fn merge_app_list(
    shown: &[RemoteAppSummary],
    mut received: Vec<RemoteAppSummary>,
) -> (Vec<RemoteAppSummary>, bool) {
    let find = |list: &[RemoteAppSummary], id: &str| {
        list.iter().position(|app| app.bundle_id.eq_ignore_ascii_case(id))
    };
    for app in received.iter_mut().filter(|app| app.icon_png_b64.is_empty()) {
        if let Some(index) = find(shown, &app.bundle_id) {
            app.icon_png_b64 = shown[index].icon_png_b64.clone();
        }
    }
    if received.iter().any(|app| app.is_installed_only) {
        return (received, false);
    }
    let missing: Vec<_> = shown.iter().filter(|app| find(&received, &app.bundle_id).is_none()).collect();
    let app_closed = missing
        .iter()
        .any(|app| !app.is_installed_only && app.bundle_id != FULL_DESKTOP_BUNDLE_ID);
    received.extend(missing.into_iter().filter(|app| app.is_installed_only).cloned());
    (received, app_closed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn app(id: &str, icon: &str, installed_only: bool) -> RemoteAppSummary {
        RemoteAppSummary {
            bundle_id: id.to_string(),
            icon_png_b64: icon.to_string(),
            is_installed_only: installed_only,
            ..Default::default()
        }
    }

    #[test]
    fn updates_keep_icons_and_installed_apps() {
        let shown = [app("term", "T", false), app("files", "F", true), app("mail", "M", true)];
        let (merged, app_closed) = merge_app_list(&shown, vec![app("Term", "", false), app("mail", "M", false)]);
        assert!(!app_closed);
        let summary: Vec<_> = merged
            .iter()
            .map(|a| (a.bundle_id.as_str(), a.icon_png_b64.as_str(), a.is_installed_only))
            .collect();
        assert_eq!(summary, [("Term", "T", false), ("mail", "M", false), ("files", "F", true)]);
    }

    #[test]
    fn a_closed_app_asks_for_the_full_list_once() {
        let shown = [app("term", "T", false), app("files", "F", true)];
        let (merged, app_closed) = merge_app_list(&shown, Vec::new());
        assert!(app_closed && merged.len() == 1);
        let (_, app_closed) = merge_app_list(&merged, Vec::new());
        assert!(!app_closed);
        let (full, app_closed) = merge_app_list(&merged, vec![app("term", "T", true), app("files", "F", true)]);
        assert!(!app_closed && full.len() == 2);
    }
}
