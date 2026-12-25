//! Shared Nexus palette and font names for every screen.
//!
//! Colours follow Flutter's `NexusUiColors.fromTheme` derivation from the five
//! colours a theme names. The selected theme id is stored in
//! `shared_preferences.json` under `flutter.nexus_theme_id`, the same key the
//! Flutter app writes through `Appearance`.

use std::sync::RwLock;

use eframe::egui::{self, Color32, FontFamily, FontId, Stroke};
use serde_json::Value;

use crate::nexus;

pub const SIDEBAR_WIDTH: f32 = 280.0;
pub const CONTENT_WIDTH: f32 = 680.0;
pub const TAB_GUTTER: f32 = 16.0;

pub struct Fonts {
    pub regular: String,
    pub semibold: String,
}

pub fn font(fonts: &Fonts, semibold: bool, size: f32) -> FontId {
    let family = if semibold {
        fonts.semibold.clone()
    } else {
        fonts.regular.clone()
    };
    FontId::new(size, FontFamily::Name(family.into()))
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct ThemeSpec {
    pub id: &'static str,
    pub name: &'static str,
    pub background: Color32,
    pub surface: Color32,
    pub primary: Color32,
    pub accent: Color32,
    pub text: Color32,
}

pub const BUILT_IN_THEMES: [ThemeSpec; 3] = [
    ThemeSpec {
        id: "dusk",
        name: "Dusk",
        background: Color32::from_rgb(0x16, 0x11, 0x2A),
        surface: Color32::from_rgb(0x23, 0x1B, 0x3F),
        primary: Color32::from_rgb(0x92, 0x77, 0xFF),
        accent: Color32::from_rgb(0xFF, 0x7E, 0xB8),
        text: Color32::from_rgb(0xF4, 0xEF, 0xFF),
    },
    ThemeSpec {
        id: "cyan",
        name: "Cyan",
        background: Color32::from_rgb(0x0B, 0x0F, 0x14),
        surface: Color32::from_rgb(0x12, 0x18, 0x21),
        primary: Color32::from_rgb(0x0A, 0x84, 0xFF),
        accent: Color32::from_rgb(0x22, 0xD3, 0xEE),
        text: Color32::from_rgb(0xE8, 0xEC, 0xF2),
    },
    ThemeSpec {
        id: "daylight",
        name: "Daylight",
        background: Color32::from_rgb(0xFA, 0xFA, 0xF8),
        surface: Color32::from_rgb(0xFF, 0xFF, 0xFF),
        primary: Color32::from_rgb(0x77, 0x3D, 0xDC),
        accent: Color32::from_rgb(0xB8, 0x2E, 0x7A),
        text: Color32::from_rgb(0x1A, 0x1A, 0x1A),
    },
];

pub fn theme_by_id(id: &str) -> Option<&'static ThemeSpec> {
    BUILT_IN_THEMES.iter().find(|t| t.id == id)
}

pub fn active_theme() -> &'static ThemeSpec {
    ACTIVE.with(|cell| *cell.borrow())
}

thread_local! {
    static ACTIVE: std::cell::RefCell<&'static ThemeSpec> = std::cell::RefCell::new(&BUILT_IN_THEMES[0]);
}

fn parse_hex(raw: &str) -> Option<Color32> {
    let mut value = raw.trim().to_string();
    if let Some(rest) = value.strip_prefix('#') {
        value = rest.to_string();
    }
    if value.len() == 3 {
        value = value.chars().map(|c| format!("{c}{c}")).collect();
    }
    if value.len() != 6 || !value.chars().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    let rgb = u32::from_str_radix(&value, 16).ok()?;
    Some(Color32::from_rgb(
        ((rgb >> 16) & 0xFF) as u8,
        ((rgb >> 8) & 0xFF) as u8,
        (rgb & 0xFF) as u8,
    ))
}

/// Reads a saved custom theme from `flutter.nexus_custom_themes` when the
/// active id names one. The five colours are parsed the same way Flutter's
/// `NexusThemeSpec.fromJson` reads them.
fn load_custom_theme(active_id: &str) -> Option<&'static ThemeSpec> {
    if active_id.is_empty() || theme_by_id(active_id).is_some() {
        return None;
    }
    let raw = nexus::read_pref_string("nexus_custom_themes")?;
    let parsed: Value = serde_json::from_str(&raw).ok()?;
    let items = parsed.as_array()?;
    for item in items.iter().take(32) {
        let obj = item.as_object()?;
        let id = obj.get("id").and_then(|v| v.as_str())?.trim();
        if id != active_id || theme_by_id(id).is_some() {
            continue;
        }
        let name = obj.get("name").and_then(|v| v.as_str())?.trim();
        if name.is_empty() {
            continue;
        }
        let background = parse_hex(obj.get("background")?.as_str()?)?;
        let surface = parse_hex(obj.get("surface")?.as_str()?)?;
        let primary = parse_hex(obj.get("primary")?.as_str()?)?;
        let accent = parse_hex(obj.get("accent")?.as_str()?)?;
        let text = parse_hex(obj.get("text")?.as_str()?)?;
        return Some(Box::leak(Box::new(ThemeSpec {
            id: Box::leak(id.to_string().into_boxed_str()),
            name: Box::leak(name.to_string().into_boxed_str()),
            background,
            surface,
            primary,
            accent,
            text,
        })));
    }
    None
}

/// Reads `flutter.nexus_theme_id` and applies it. Unknown or missing values
/// fall back to Dusk, like Flutter's `Appearance.themeState`.
pub fn load_saved_theme() -> &'static ThemeSpec {
    let saved = nexus::read_pref_string("nexus_theme_id").unwrap_or_default();
    let spec = theme_by_id(&saved)
        .or_else(|| load_custom_theme(&saved))
        .unwrap_or(&BUILT_IN_THEMES[0]);
    apply_theme(spec)
}

pub fn set_active_theme(id: &str) -> Result<&'static ThemeSpec, String> {
    let spec = theme_by_id(id)
        .or_else(|| load_custom_theme(id))
        .unwrap_or(&BUILT_IN_THEMES[0]);
    nexus::write_pref_string("nexus_theme_id", spec.id)?;
    Ok(apply_theme(spec))
}

fn apply_theme(spec: &'static ThemeSpec) -> &'static ThemeSpec {
    ACTIVE.with(|cell| *cell.borrow_mut() = spec);
    let palette = Palette::from_theme(spec);
    if let Ok(mut slot) = PALETTE.write() {
        *slot = palette;
    }
    spec
}

#[derive(Clone, Copy)]
pub struct Palette {
    pub background: Color32,
    pub surface: Color32,
    pub raised: Color32,
    pub hairline: Color32,
    pub text_strong: Color32,
    pub text_muted: Color32,
    pub bubble_mine: Color32,
    pub bubble_theirs: Color32,
    pub accent: Color32,
    pub on_accent: Color32,
    pub highlight: Color32,
    pub on_highlight: Color32,
    pub danger: Color32,
    pub online: Color32,
    pub offline: Color32,
}

const DARK_PALETTE: Palette = Palette {
    background: Color32::from_rgb(0x16, 0x11, 0x2A),
    surface: Color32::from_rgb(0x23, 0x1B, 0x3F),
    raised: Color32::from_rgb(0x34, 0x2C, 0x4E),
    hairline: Color32::from_rgb(0x44, 0x3D, 0x5E),
    text_strong: Color32::from_rgb(0xF4, 0xEF, 0xFF),
    text_muted: Color32::from_rgb(0xB5, 0xAF, 0xC5),
    bubble_mine: Color32::from_rgb(0x40, 0x33, 0x71),
    bubble_theirs: Color32::from_rgb(0x23, 0x1B, 0x3F),
    accent: Color32::from_rgb(0x92, 0x77, 0xFF),
    on_accent: Color32::from_rgb(0x14, 0x14, 0x14),
    highlight: Color32::from_rgb(0xFF, 0x7E, 0xB8),
    on_highlight: Color32::from_rgb(0x14, 0x14, 0x14),
    danger: Color32::from_rgb(0xFF, 0x6E, 0x6E),
    online: Color32::from_rgb(0x4C, 0xC3, 0x8A),
    offline: Color32::from_rgb(0x55, 0x55, 0x5C),
};

static PALETTE: RwLock<Palette> = RwLock::new(DARK_PALETTE);

fn lerp(a: Color32, b: Color32, t: f32) -> Color32 {
    let channel = |x: u8, y: u8| -> u8 {
        let value = x as f32 + (y as f32 - x as f32) * t;
        value.round().clamp(0.0, 255.0) as u8
    };
    Color32::from_rgba_unmultiplied(
        channel(a.r(), b.r()),
        channel(a.g(), b.g()),
        channel(a.b(), b.b()),
        255,
    )
}

fn linear(channel: u8) -> f64 {
    let c = channel as f64 / 255.0;
    if c <= 0.04045 {
        c / 12.92
    } else {
        ((c + 0.055) / 1.055).powf(2.4)
    }
}

fn luminance(color: Color32) -> f64 {
    0.2126 * linear(color.r()) + 0.7152 * linear(color.g()) + 0.0722 * linear(color.b())
}

fn contrast(a: Color32, b: Color32) -> f64 {
    let la = luminance(a);
    let lb = luminance(b);
    let (hi, lo) = if la >= lb { (la, lb) } else { (lb, la) };
    (hi + 0.05) / (lo + 0.05)
}

fn readable_ink(fill: Color32) -> Color32 {
    let light = Color32::WHITE;
    let dark = Color32::from_rgb(0x14, 0x14, 0x14);
    if contrast(light, fill) >= contrast(dark, fill) {
        light
    } else {
        dark
    }
}

impl Palette {
    pub fn from_theme(theme: &ThemeSpec) -> Self {
        let dark = luminance(theme.background) < 0.4;
        let mut muted = lerp(theme.text, theme.surface, 0.30);
        if contrast(muted, theme.background) < 4.5 {
            muted = lerp(muted, theme.text, 0.55);
        }
        let online = if dark {
            Color32::from_rgb(0x4C, 0xC3, 0x8A)
        } else {
            Color32::from_rgb(0x2F, 0x9E, 0x63)
        };
        let danger = if dark {
            Color32::from_rgb(0xFF, 0x6E, 0x6E)
        } else {
            Color32::from_rgb(0xD3, 0x2F, 0x2F)
        };
        Self {
            background: theme.background,
            surface: theme.surface,
            raised: lerp(theme.surface, theme.text, if dark { 0.08 } else { 0.05 }),
            hairline: lerp(theme.surface, theme.text, if dark { 0.18 } else { 0.12 }),
            text_strong: theme.text,
            text_muted: muted,
            bubble_mine: lerp(theme.surface, theme.primary, if dark { 0.26 } else { 0.12 }),
            bubble_theirs: theme.surface,
            accent: theme.primary,
            on_accent: readable_ink(theme.primary),
            highlight: theme.accent,
            on_highlight: readable_ink(theme.accent),
            danger,
            online,
            offline: lerp(theme.surface, theme.text, 0.30),
        }
    }
}

fn current() -> Palette {
    PALETTE.read().map(|p| *p).unwrap_or(DARK_PALETTE)
}

/// True when the active theme's background is dark.
pub fn is_dark() -> bool {
    luminance(current().background) < 0.4
}

pub fn p_bg() -> Color32 { current().background }
pub fn p_surface() -> Color32 { current().surface }
pub fn p_raised() -> Color32 { current().raised }
pub fn p_hairline() -> Color32 { current().hairline }
pub fn p_text_strong() -> Color32 { current().text_strong }
pub fn p_text_muted() -> Color32 { current().text_muted }
pub fn p_bubble_mine() -> Color32 { current().bubble_mine }
pub fn p_bubble_theirs() -> Color32 { current().bubble_theirs }
pub fn p_accent() -> Color32 { current().accent }
pub fn p_on_accent() -> Color32 { current().on_accent }
pub fn p_highlight() -> Color32 { current().highlight }
pub fn p_on_highlight() -> Color32 { current().on_highlight }
pub fn p_danger() -> Color32 { current().danger }
pub fn p_online() -> Color32 { current().online }
pub fn p_offline() -> Color32 { current().offline }

/// Applies the active palette to egui's own widgets (inputs, menus, scrollbars).
pub fn apply_egui_visuals(ctx: &egui::Context) {
    let p = current();
    let dark = luminance(p.background) < 0.4;
    let mut visuals = if dark {
        egui::Visuals::dark()
    } else {
        egui::Visuals::light()
    };
    visuals.panel_fill = p.background;
    visuals.window_fill = p.surface;
    visuals.extreme_bg_color = p.surface;
    visuals.faint_bg_color = p.raised;
    visuals.override_text_color = Some(p.text_strong);
    visuals.widgets.inactive.bg_fill = p.raised;
    visuals.widgets.inactive.weak_bg_fill = p.raised;
    visuals.widgets.inactive.bg_stroke = Stroke::new(1.0, p.hairline);
    visuals.widgets.inactive.fg_stroke = Stroke::new(1.0, p.text_strong);
    visuals.widgets.hovered.bg_fill = p.hairline;
    visuals.widgets.hovered.weak_bg_fill = p.hairline;
    visuals.widgets.hovered.bg_stroke = Stroke::new(1.0, p.accent.gamma_multiply(0.5));
    visuals.widgets.hovered.fg_stroke = Stroke::new(1.0, p.text_strong);
    visuals.widgets.active.bg_fill = p.accent.gamma_multiply(0.25);
    visuals.widgets.active.weak_bg_fill = p.accent.gamma_multiply(0.25);
    visuals.widgets.active.fg_stroke = Stroke::new(1.0, p.text_strong);
    visuals.widgets.open.bg_fill = p.surface;
    visuals.widgets.open.weak_bg_fill = p.surface;
    for widget in [
        &mut visuals.widgets.inactive,
        &mut visuals.widgets.hovered,
        &mut visuals.widgets.active,
        &mut visuals.widgets.open,
        &mut visuals.widgets.noninteractive,
    ] {
        widget.corner_radius = egui::CornerRadius::same(10);
    }
    visuals.selection.bg_fill = p.accent.gamma_multiply(0.35);
    visuals.selection.stroke = Stroke::new(1.0, p.accent);
    visuals.window_stroke = Stroke::new(1.0, p.hairline);
    visuals.window_corner_radius = egui::CornerRadius::same(16);
    visuals.menu_corner_radius = egui::CornerRadius::same(12);
    ctx.set_theme(if dark {
        egui::Theme::Dark
    } else {
        egui::Theme::Light
    });
    ctx.set_visuals(visuals);
}
