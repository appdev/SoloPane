use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub(super) enum Activity {
    #[default]
    Active,
    Background,
    Paused,
}

#[derive(Default)]
struct Window {
    state: Activity,
    pending: Option<(Activity, Instant)>,
    boost: Option<Instant>,
}

#[derive(Default)]
pub(super) struct Desktop {
    pub focus: Option<u32>,
    pub hidden: HashSet<u32>,
    pub mobile: bool,
    windows: HashMap<u32, Window>,
}

impl Desktop {
    pub fn input(&mut self, id: u32, scroll: bool, now: Instant) -> bool {
        if self.mobile || self.focus.is_none() {
            return false;
        }
        if scroll {
            let Some(window) = self.windows.get_mut(&id) else {
                return false;
            };
            window.boost = Some(now + Duration::from_secs(2));
            return window.state != Activity::Active;
        }
        // A click can arrive before the capture loop registers the second window.
        let changed = self.focus.replace(id) != Some(id);
        self.hidden.remove(&id);
        changed || self.state(id) != Activity::Active
    }

    pub fn update(&mut self, normal: &HashSet<u32>, now: Instant) {
        if self.mobile || self.focus.is_none() || normal.len() < 2 {
            self.windows.clear();
            return;
        }
        self.windows.retain(|id, _| normal.contains(id));
        for &id in normal {
            let window = self.windows.entry(id).or_default();
            if self.focus == Some(id) {
                *window = Window::default();
                continue;
            }
            let (target, delay) = if self.hidden.contains(&id) {
                (Activity::Paused, 500)
            } else {
                (Activity::Background, 1500)
            };
            if window.pending.map(|p| p.0) != Some(target) {
                window.pending = Some((target, now + Duration::from_millis(delay)));
                if target == Activity::Background {
                    window.state = Activity::Active;
                }
            }
            if window.boost.is_some_and(|until| now < until) {
                window.state = Activity::Active;
            } else if window.pending.is_some_and(|(_, deadline)| now >= deadline) {
                window.state = target;
            }
        }
    }

    pub fn state(&self, id: u32) -> Activity {
        self.windows.get(&id).map(|w| w.state).unwrap_or_default()
    }
}

#[test]
fn input_before_window_registration_preserves_focus() {
    let mut desktop = Desktop::default();
    let now = Instant::now();
    desktop.hidden.insert(2);
    assert!(!desktop.input(2, false, now));
    assert_eq!(desktop.focus, None);

    desktop.focus = Some(1);
    desktop.mobile = true;
    assert!(!desktop.input(2, false, now));
    assert_eq!(desktop.focus, Some(1));
    assert!(desktop.hidden.contains(&2));

    desktop.mobile = false;
    desktop.update(&HashSet::from([1]), now);
    assert!(desktop.input(2, false, now));
    assert_eq!(desktop.focus, Some(2));
    assert!(!desktop.hidden.contains(&2));
    assert!(!desktop.input(2, false, now));

    let ids = HashSet::from([1, 2]);
    desktop.update(&ids, now);
    desktop.update(&ids, now + Duration::from_secs(2));
    assert_eq!(desktop.state(1), Activity::Background);
    assert_eq!(desktop.state(2), Activity::Active);
}

#[test]
fn desktop_transitions() {
    let mut desktop = Desktop::default();
    let ids = HashSet::from([1, 2, 3]);
    let now = Instant::now();
    desktop.focus = Some(1);
    desktop.hidden.insert(2);
    desktop.update(&ids, now);
    desktop.update(&ids, now + Duration::from_millis(500));
    assert_eq!(desktop.state(2), Activity::Paused);
    assert_eq!(desktop.state(3), Activity::Active);
    assert!(desktop.input(2, true, now + Duration::from_secs(1)));
    desktop.update(&ids, now + Duration::from_secs(2));
    assert_eq!(desktop.state(2), Activity::Active);
    assert_eq!(desktop.state(3), Activity::Background);
    assert_eq!(desktop.state(4), Activity::Active);
    desktop.update(&ids, now + Duration::from_secs(3));
    assert_eq!(desktop.state(2), Activity::Paused);
    desktop.update(&HashSet::from([2]), now + Duration::from_secs(4));
    assert_eq!(desktop.state(2), Activity::Active);
}
