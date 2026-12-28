//! The host's displays, and which desktop window shows which of them.
//!
//! The main desktop window can switch between displays. Every extra one belongs to a single display index.
//! Window IDs match the macOS and Windows hosts.

use std::collections::BTreeSet;

use crate::models::{
    extra_desktop_index, extra_desktop_window_id, FULL_DESKTOP_WINDOW_ID, MAX_FULL_DESKTOP_DISPLAYS,
};

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HostDisplay {
    pub name: String,
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

impl HostDisplay {
    pub fn title(&self) -> String {
        format!("{} · {}×{}", self.name, self.width, self.height)
    }

    pub fn contains(&self, x: f64, y: f64) -> bool {
        x >= f64::from(self.x)
            && y >= f64::from(self.y)
            && x < f64::from(self.x) + f64::from(self.width)
            && y < f64::from(self.y) + f64::from(self.height)
    }
}

/// An open desktop window and the part of the screen it shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DesktopView {
    pub window_id: u32,
    /// None when the window shows all displays side by side.
    pub display: Option<usize>,
    pub area: HostDisplay,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MainView {
    AllDisplays,
    Display(usize),
}

#[derive(Default)]
pub(super) struct DesktopViews {
    displays: Vec<HostDisplay>,
    main: Option<MainView>,
    extras: BTreeSet<usize>,
}

impl DesktopViews {
    pub fn is_open(&self) -> bool {
        self.main.is_some() || !self.extras.is_empty()
    }

    pub fn count(&self) -> usize {
        usize::from(self.main.is_some()) + self.extras.len()
    }

    /// Opens the window a client asked for. `FULL_DESKTOP_WINDOW_ID + n` puts display n in the main window and
    /// 0 shows all displays in it, which is what clients without a display picker ask for.
    /// Returns false when there is no such display, or the main window already shows it.
    pub fn open(&mut self, requested: u32) -> bool {
        if let Some(index) = extra_desktop_index(requested) {
            if index >= self.displays.len() || self.main == Some(MainView::Display(index)) {
                return false;
            }
            self.extras.insert(index);
            return true;
        }
        let selector = requested.wrapping_sub(FULL_DESKTOP_WINDOW_ID);
        self.main = Some(if requested == 0 && self.displays.len() > 1 {
            MainView::AllDisplays
        } else if selector < MAX_FULL_DESKTOP_DISPLAYS && (selector as usize) < self.displays.len() {
            MainView::Display(selector as usize)
        } else {
            MainView::Display(0)
        });
        self.release_main_display();
        true
    }

    pub fn close(&mut self, window_id: u32) {
        if let Some(index) = extra_desktop_index(window_id) {
            self.extras.remove(&index);
        } else {
            self.main = None;
        }
    }

    /// Windows keep their display index. An extra one closes when its display is gone, while the main one
    /// falls back to the first display.
    pub fn set_displays(&mut self, displays: Vec<HostDisplay>) {
        if displays.is_empty() {
            return;
        }
        self.displays = displays;
        let count = self.displays.len();
        self.extras.retain(|&index| index < count);
        if matches!(self.main, Some(MainView::Display(index)) if index >= count) {
            self.main = Some(MainView::Display(0));
        }
        self.release_main_display();
    }

    // A display is never shown twice.
    fn release_main_display(&mut self) {
        if let Some(MainView::Display(index)) = self.main {
            self.extras.remove(&index);
        }
    }

    pub fn views(&self) -> Vec<DesktopView> {
        let main = self.main.and_then(|main| {
            let (display, area) = match main {
                MainView::AllDisplays => (None, self.all_displays()?),
                MainView::Display(index) => (Some(index), self.displays.get(index)?.clone()),
            };
            Some(DesktopView { window_id: FULL_DESKTOP_WINDOW_ID, display, area })
        });
        let extras = self.extras.iter().filter_map(|&index| {
            Some(DesktopView {
                window_id: extra_desktop_window_id(index),
                display: Some(index),
                area: self.displays.get(index)?.clone(),
            })
        });
        main.into_iter().chain(extras).collect()
    }

    pub fn view(&self, window_id: u32) -> Option<DesktopView> {
        self.views().into_iter().find(|view| view.window_id == window_id)
    }

    fn all_displays(&self) -> Option<HostDisplay> {
        let x = self.displays.iter().map(|d| d.x).min()?;
        let y = self.displays.iter().map(|d| d.y).min()?;
        let right = self.displays.iter().map(|d| d.x + d.width as i32).max()?;
        let bottom = self.displays.iter().map(|d| d.y + d.height as i32).max()?;
        Some(HostDisplay {
            name: String::new(),
            x,
            y,
            width: (right - x) as u32,
            height: (bottom - y) as u32,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MAIN: u32 = FULL_DESKTOP_WINDOW_ID;

    fn display(x: i32, width: u32) -> HostDisplay {
        HostDisplay { name: format!("DP-{x}"), x, y: 0, width, height: 1080 }
    }

    fn two_displays() -> DesktopViews {
        let mut views = DesktopViews::default();
        views.set_displays(vec![display(0, 1920), display(1920, 2560)]);
        views
    }

    #[test]
    fn window_ids_match_the_other_hosts() {
        assert_eq!(MAIN, 0x7FFF_FF00);
        assert_eq!(extra_desktop_window_id(0), 0x7FFF_FE00);
        assert_eq!(extra_desktop_index(0x7FFF_FE0F), Some(15));
        assert_eq!(extra_desktop_index(0x7FFF_FE10), None);
        assert_eq!(extra_desktop_index(MAIN), None);
        assert_eq!(extra_desktop_index(0), None);
    }

    #[test]
    fn two_displays_open_side_by_side() {
        let mut views = two_displays();
        assert!(views.open(MAIN));
        assert!(views.open(extra_desktop_window_id(1)));
        assert!(!views.open(extra_desktop_window_id(0)), "the main window already shows it");
        assert!(!views.open(extra_desktop_window_id(2)), "no such display");
        assert_eq!(views.count(), 2);
        assert_eq!(views.view(extra_desktop_window_id(1)).unwrap().area.x, 1920);
        views.close(MAIN);
        assert!(views.is_open());
        views.close(extra_desktop_window_id(1));
        assert!(!views.is_open());
    }

    #[test]
    fn switching_the_main_window_takes_over_an_extra_display() {
        let mut views = two_displays();
        views.open(MAIN);
        views.open(extra_desktop_window_id(1));
        views.open(MAIN + 1);
        assert_eq!(views.views().len(), 1);
        assert_eq!(views.view(MAIN).unwrap().display, Some(1));
    }

    #[test]
    fn unplugging_closes_extras_and_moves_the_main_window() {
        let mut views = two_displays();
        views.open(MAIN);
        views.open(extra_desktop_window_id(1));
        views.set_displays(vec![display(0, 1920)]);
        assert_eq!(views.count(), 1);

        let mut views = two_displays();
        views.open(MAIN + 1);
        views.open(extra_desktop_window_id(0));
        views.set_displays(vec![display(0, 1920)]);
        assert_eq!(views.views().len(), 1);
        assert_eq!(views.view(MAIN).unwrap().display, Some(0));
        views.set_displays(Vec::new());
        assert!(views.is_open(), "a failed query must not close anything");
    }

    #[test]
    fn clients_without_a_picker_see_every_display() {
        let mut views = two_displays();
        assert!(views.open(0));
        let area = views.view(MAIN).unwrap().area;
        assert_eq!((area.x, area.width, area.height), (0, 4480, 1080));
        assert!(area.contains(4479.0, 10.0) && !area.contains(4480.0, 10.0));
    }
}
