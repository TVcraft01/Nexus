//! Shared Dusk palette and font names for every screen.

use eframe::egui::{Color32, FontFamily, FontId};

// Dusk theme and the derived NexusUiColors values (lib/main_ui.dart).
pub const BG: Color32 = Color32::from_rgb(0x16, 0x11, 0x2A);
pub const SURFACE: Color32 = Color32::from_rgb(0x23, 0x1B, 0x3F);
pub const RAISED: Color32 = Color32::from_rgb(0x34, 0x2C, 0x4E);
pub const HAIRLINE: Color32 = Color32::from_rgb(0x44, 0x3D, 0x5E);
pub const TEXT_STRONG: Color32 = Color32::from_rgb(0xF4, 0xEF, 0xFF);
pub const TEXT_MUTED: Color32 = Color32::from_rgb(0xB5, 0xAF, 0xC5);
pub const BUBBLE_MINE: Color32 = Color32::from_rgb(0x40, 0x33, 0x71);
pub const ACCENT: Color32 = Color32::from_rgb(0x92, 0x77, 0xFF);
pub const HIGHLIGHT: Color32 = Color32::from_rgb(0xFF, 0x7E, 0xB8);
pub const ON_ACCENT: Color32 = Color32::from_rgb(0x14, 0x14, 0x14);
pub const DANGER: Color32 = Color32::from_rgb(0xFF, 0x6E, 0x6E);
pub const ONLINE: Color32 = Color32::from_rgb(0x4C, 0xC3, 0x8A);
pub const OFFLINE: Color32 = Color32::from_rgb(0x55, 0x55, 0x5C);

pub const SIDEBAR_WIDTH: f32 = 280.0;
pub const CONTENT_WIDTH: f32 = 560.0;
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
