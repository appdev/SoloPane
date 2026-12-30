//! Small widgets and styles shared by the workspace and the session page.

use gtk4::gdk;
use gtk4::prelude::*;

const CSS: &str = "
.sp-card { border: 1px solid alpha(currentColor, 0.09); border-radius: 10px; background-color: @card_bg_color; }
.sp-card:hover { background-image: image(alpha(currentColor, 0.05)); }
.sp-card.open { border-color: alpha(@accent_color, 0.6); background-color: alpha(@accent_bg_color, 0.14); }
.sp-panel { border: 1px solid alpha(currentColor, 0.08); border-radius: 14px; background-color: @card_bg_color; }
.sp-displays { padding: 16px; border: 1px solid alpha(currentColor, 0.07); border-radius: 12px; background-color: alpha(currentColor, 0.045); }
.sp-grid > flowboxchild { padding: 0; border-radius: 10px; background: none; }
button.sp-plain { padding: 0 10px; border: none; border-radius: 9px; background: none; box-shadow: none; font-weight: normal; }
button.sp-plain:active { background-color: alpha(currentColor, 0.12); }
button.sp-monitor { padding: 8px 10px; border: 2px solid alpha(currentColor, 0.18); border-radius: 8px; background-color: alpha(currentColor, 0.07); box-shadow: none; }
button.sp-monitor:hover { background-color: alpha(currentColor, 0.12); }
button.sp-monitor:active { background-color: alpha(currentColor, 0.17); }
button.sp-monitor.open { border-color: @accent_color; background-color: alpha(@accent_bg_color, 0.2); }
button.sp-close, button.sp-quit { min-width: 0; min-height: 0; padding: 4px; border-radius: 7px; }
button.sp-quit { opacity: 0.35; }
.sp-card:hover button.sp-quit, button.sp-quit:focus-visible { opacity: 0.7; }
button.sp-mode { padding: 16px; border: 1px solid alpha(currentColor, 0.08); border-radius: 14px; background-color: @card_bg_color; box-shadow: none; font-weight: normal; }
button.sp-mode:hover { background-image: image(alpha(currentColor, 0.05)); }
button.sp-mode:active { background-image: image(alpha(currentColor, 0.1)); }
button.sp-switch { padding: 0 10px; border-radius: 8px; font-weight: normal; }
button.sp-switch switch { opacity: 1; }
.sp-banner { padding: 12px 14px; border-radius: 12px; background-color: alpha(currentColor, 0.06); }
.sp-banner.error { background-color: alpha(@error_bg_color, 0.14); color: inherit; }
.sp-chip { padding: 2px 7px; border-radius: 5px; font-size: 0.85em; font-weight: 600; background-color: alpha(currentColor, 0.1); }
.sp-chip.on { color: @accent_color; background-color: alpha(@accent_bg_color, 0.15); }
.sp-chip.ok { color: @success_color; background-color: alpha(@success_bg_color, 0.15); }
.sp-dot { min-width: 7px; min-height: 7px; border-radius: 99px; background-color: alpha(currentColor, 0.35); }
.sp-dot.on { background-color: @accent_bg_color; }
.sp-dot.busy { background-color: @warning_bg_color; }
.sp-dot.ok { background-color: @success_bg_color; }
.sp-sidebar row { min-height: 0; padding: 6px 8px; margin: 1px 0; border-radius: 8px; }
.sp-code { font-family: monospace; font-size: 28px; font-weight: 700; }
.sp-pin { font-family: monospace; font-size: 16px; font-weight: 600; }
";

pub fn install_styles() {
    let Some(display) = gdk::Display::default() else {
        return;
    };
    let provider = gtk4::CssProvider::new();
    provider.load_from_string(CSS);
    gtk4::style_context_add_provider_for_display(
        &display,
        &provider,
        gtk4::STYLE_PROVIDER_PRIORITY_APPLICATION,
    );
}

pub fn section_title(text: &str) -> gtk4::Label {
    let label = gtk4::Label::new(Some(text));
    label.set_xalign(0.0);
    label.add_css_class("caption-heading");
    label.add_css_class("dim-label");
    label
}

/// As many equal columns as fit, like the adaptive grids of the macOS app.
pub fn adaptive_grid() -> gtk4::FlowBox {
    let grid = gtk4::FlowBox::new();
    grid.add_css_class("sp-grid");
    grid.set_selection_mode(gtk4::SelectionMode::None);
    grid.set_homogeneous(true);
    grid.set_max_children_per_line(8);
    grid.set_column_spacing(8);
    grid.set_row_spacing(8);
    grid.set_valign(gtk4::Align::Start);
    grid
}

pub fn clear_grid(grid: &gtk4::FlowBox) {
    while let Some(child) = grid.first_child() {
        grid.remove(&child);
    }
}

pub fn dot(state: &str) -> gtk4::Box {
    let dot = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
    dot.add_css_class("sp-dot");
    if !state.is_empty() {
        dot.add_css_class(state);
    }
    dot.set_valign(gtk4::Align::Center);
    dot
}

/// A whole-row switch whose second line says what its current state does.
pub struct SwitchRow {
    pub button: gtk4::Button,
    switch: gtk4::Switch,
    title: &'static str,
    detail: gtk4::Label,
}

impl SwitchRow {
    pub fn new(title: &'static str) -> Self {
        let switch = gtk4::Switch::new();
        switch.set_valign(gtk4::Align::Center);
        // The row handles the click, the switch only shows the state.
        switch.set_can_target(false);
        switch.set_focusable(false);
        let title_label = gtk4::Label::new(Some(title));
        let detail = gtk4::Label::new(None);
        detail.add_css_class("caption");
        let text = gtk4::Box::new(gtk4::Orientation::Vertical, 1);
        text.set_valign(gtk4::Align::Center);
        for label in [&title_label, &detail] {
            label.set_xalign(0.0);
            label.set_ellipsize(gtk4::pango::EllipsizeMode::End);
            text.append(label);
        }
        let content = gtk4::Box::new(gtk4::Orientation::Horizontal, 10);
        content.append(&switch);
        content.append(&text);
        let button = gtk4::Button::new();
        button.set_child(Some(&content));
        button.add_css_class("flat");
        button.add_css_class("sp-switch");
        button.set_size_request(200, 44);
        Self {
            button,
            switch,
            title,
            detail,
        }
    }

    pub fn set(&self, on: bool, detail: &str) {
        self.switch.set_active(on);
        self.detail.set_text(detail);
        let (add, remove) = if on { ("accent", "dim-label") } else { ("dim-label", "accent") };
        self.detail.add_css_class(add);
        self.detail.remove_css_class(remove);
        self.button.set_tooltip_text(Some(detail));
        self.button
            .update_property(&[gtk4::accessible::Property::Label(&format!(
                "{}, {detail}",
                self.title
            ))]);
    }
}
