//! Halftone dot burst for icon-only controls.
//!
//! When an icon button becomes active or hovered, a square grid of dots blooms
//! behind the icon: dots are largest and brightest near the icon and shrink to
//! nothing toward the edge of a disc about 2.4 times the icon width. The burst
//! runs for a short moment and fades out; the icon stays filled while the item
//! is active. The burst only paints, so layout size and click area never change.

use eframe::egui::{self, Color32, Id, Painter, Pos2};

use crate::theme;

/// Nexus accent cyan, used over dark surfaces.
pub const NEXUS_CYAN: Color32 = Color32::from_rgb(0x4F, 0xD6, 0xE0);
/// Deeper cyan for light themes, so the burst and filled icon still read.
pub const NEXUS_CYAN_LIGHT: Color32 = Color32::from_rgb(0x0E, 0x86, 0x91);

/// How long one burst lives, in seconds.
pub const DURATION: f32 = 0.6;
/// Disc radius at rest as a multiple of the icon width (diameter 2.5x width).
pub const MAX_RADIUS_RATIO: f32 = 1.25;
/// Radius scale when the burst starts, close around the icon.
const START_RADIUS_SCALE: f32 = 0.62;
/// Largest dot radius as a fraction of the grid pitch.
pub const DOT_SIZE_RATIO: f32 = 0.27;
/// Alpha of the outermost dots, before the overall burst fade.
const EDGE_ALPHA: f32 = 0.58;
/// Overshoot of the outward growth curve.
const BACK_OVERSHOOT: f32 = 1.7;

/// One dot in the burst layout.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Dot {
    pub pos: Pos2,
    pub radius: f32,
    pub alpha: f32,
}

/// One frame of the burst animation.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct BurstFrame {
    /// Multiplier on the maximum disc radius.
    pub radius_scale: f32,
    /// Multiplier on each dot's radius while the dots scale in.
    pub dot_scale: f32,
    /// Overall opacity of the whole burst.
    pub alpha: f32,
}

#[derive(Clone, Default)]
struct BurstState {
    hovered: bool,
    active: bool,
    started_at: Option<f64>,
}

fn smoothstep(edge0: f32, edge1: f32, x: f32) -> f32 {
    if edge1 <= edge0 {
        return if x < edge0 { 0.0 } else { 1.0 };
    }
    let t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

fn ease_out_back(t: f32, overshoot: f32) -> f32 {
    let t = t.clamp(0.0, 1.0);
    let u = t - 1.0;
    1.0 + (overshoot + 1.0) * u * u * u + overshoot * u * u
}

/// Square grid pitch for an icon that fits a square `icon_size` points wide.
pub fn grid_pitch(icon_size: f32) -> f32 {
    icon_size / 3.0
}

/// Radius falloff with distance from the icon centre: 1 at the centre and 0 at
/// the disc edge.
pub fn radial_falloff(distance: f32, radius: f32) -> f32 {
    if radius <= 0.0 {
        return 0.0;
    }
    let t = (distance / radius).clamp(0.0, 1.0);
    (1.0 - t * t).clamp(0.0, 1.0)
}

/// Animation values at `elapsed` seconds after a burst starts.
pub fn burst_frame(elapsed: f32) -> BurstFrame {
    let p = (elapsed / DURATION).clamp(0.0, 1.0);
    let grow = ease_out_back(p, BACK_OVERSHOOT);
    let radius_scale = START_RADIUS_SCALE + (1.0 - START_RADIUS_SCALE) * grow;
    let dot_scale = smoothstep(0.0, 0.18, p);
    let alpha = smoothstep(0.0, 0.08, p) * (1.0 - smoothstep(0.55, 1.0, p));
    let alpha = if elapsed >= DURATION { 0.0 } else { alpha };
    BurstFrame {
        radius_scale,
        dot_scale,
        alpha,
    }
}

/// Dots on a square grid around `center`, clipped to a disc of `radius`.
///
/// The grid is anchored to the icon centre and uses `grid_pitch(icon_size)`
/// on both axes. Dot radius and alpha fall off toward the disc edge.
pub fn dot_layout(center: Pos2, icon_size: f32, radius: f32) -> Vec<Dot> {
    let pitch = grid_pitch(icon_size);
    if pitch <= 0.0 || radius <= 0.0 {
        return Vec::new();
    }
    let max_dot = pitch * DOT_SIZE_RATIO;
    let steps = (radius / pitch).ceil() as i32 + 1;
    let mut dots = Vec::new();
    for iy in -steps..=steps {
        for ix in -steps..=steps {
            let pos = Pos2::new(
                center.x + ix as f32 * pitch,
                center.y + iy as f32 * pitch,
            );
            let distance = (pos - center).length();
            if distance >= radius {
                continue;
            }
            let falloff = radial_falloff(distance, radius);
            let dot_radius = max_dot * falloff;
            if dot_radius < 0.05 {
                continue;
            }
            let alpha = EDGE_ALPHA + (1.0 - EDGE_ALPHA) * falloff;
            dots.push(Dot {
                pos,
                radius: dot_radius,
                alpha,
            });
        }
    }
    dots
}

/// Colour of the burst and filled icon for the active theme.
pub fn halo_color() -> Color32 {
    if theme::is_dark() {
        NEXUS_CYAN
    } else {
        NEXUS_CYAN_LIGHT
    }
}

/// Advance the burst state for one icon button and paint the burst behind the
/// glyph. Returns true when the button should draw its glyph filled (active or
/// hovered).
///
/// A burst starts on hover-in, on click, and when the item becomes active. It
/// repaints every frame for its 0.6 s life, then stops; the active item keeps
/// its filled glyph without any looping animation.
pub fn paint_burst(
    ctx: &egui::Context,
    painter: &Painter,
    id: Id,
    center: Pos2,
    icon_size: f32,
    active: bool,
    hovered: bool,
    clicked: bool,
) -> bool {
    let lit = active || hovered;
    let now = ctx.input(|input| input.time);
    let started = ctx.data_mut(|data| {
        let state: &mut BurstState = data.get_temp_mut_or_default(id);
        let hover_in = hovered && !state.hovered;
        let active_in = active && !state.active;
        if hover_in || active_in || clicked {
            state.started_at = Some(now);
        }
        state.hovered = hovered;
        state.active = active;
        state.started_at
    });
    let Some(started_at) = started else {
        return lit;
    };
    let elapsed = (now - started_at) as f32;
    if elapsed >= DURATION || elapsed < 0.0 {
        ctx.data_mut(|data| {
            let state: &mut BurstState = data.get_temp_mut_or_default(id);
            if state.started_at == Some(started_at) {
                state.started_at = None;
            }
        });
        return lit;
    }
    let frame = burst_frame(elapsed);
    let radius = icon_size * MAX_RADIUS_RATIO * frame.radius_scale;
    let color = halo_color();
    for dot in dot_layout(center, icon_size, radius) {
        let r = dot.radius * frame.dot_scale;
        let alpha = dot.alpha * frame.alpha;
        if r <= 0.05 || alpha <= 0.01 {
            continue;
        }
        painter.circle_filled(
            dot.pos,
            r,
            Color32::from_rgba_unmultiplied(
                color.r(),
                color.g(),
                color.b(),
                (alpha * 255.0).round() as u8,
            ),
        );
    }
    // Keep the frame loop alive only while a burst is on screen.
    ctx.request_repaint();
    lit
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grid_pitch_is_a_third_of_the_icon() {
        for icon_size in [12.0_f32, 16.0, 20.0, 24.0] {
            assert!((grid_pitch(icon_size) - icon_size / 3.0).abs() < 0.001);
        }
    }

    #[test]
    fn dots_sit_on_a_square_grid() {
        let center = Pos2::new(100.0, 80.0);
        let icon_size = 20.0;
        let pitch = grid_pitch(icon_size);
        let radius = icon_size * MAX_RADIUS_RATIO;
        let dots = dot_layout(center, icon_size, radius);
        assert!(!dots.is_empty());
        assert!(dots.iter().any(|d| (d.pos - center).length() < 0.001));
        for dot in &dots {
            let dx = (dot.pos.x - center.x) / pitch;
            let dy = (dot.pos.y - center.y) / pitch;
            assert!((dx - dx.round()).abs() < 0.001, "x off grid: {dx}");
            assert!((dy - dy.round()).abs() < 0.001, "y off grid: {dy}");
            assert!((dot.pos - center).length() < radius);
        }
        // Same number of grid columns as rows: a square grid.
        let xs: std::collections::BTreeSet<i32> = dots
            .iter()
            .map(|d| ((d.pos.x - center.x) / pitch).round() as i32)
            .collect();
        let ys: std::collections::BTreeSet<i32> = dots
            .iter()
            .map(|d| ((d.pos.y - center.y) / pitch).round() as i32)
            .collect();
        assert_eq!(xs, ys);
        assert!(xs.len() >= 5);
    }

    #[test]
    fn dot_radius_falls_off_with_distance() {
        assert_eq!(radial_falloff(0.0, 20.0), 1.0);
        assert_eq!(radial_falloff(20.0, 20.0), 0.0);
        assert_eq!(radial_falloff(25.0, 20.0), 0.0);
        let mut previous = 1.0;
        for step in 1..=20 {
            let d = step as f32;
            let f = radial_falloff(d, 20.0);
            assert!(f <= previous + 0.0001, "falloff grew at {d}");
            assert!((0.0..=1.0).contains(&f));
            previous = f;
        }
        // Halfway out is still clearly smaller than the centre but larger than the edge.
        let half = radial_falloff(10.0, 20.0);
        assert!(half > 0.0 && half < 1.0);
    }

    #[test]
    fn dots_shrink_and_dim_toward_the_edge() {
        let center = Pos2::new(0.0, 0.0);
        let icon_size = 20.0;
        let radius = icon_size * MAX_RADIUS_RATIO;
        let dots = dot_layout(center, icon_size, radius);
        let pitch = grid_pitch(icon_size);
        let center_dot = dots
            .iter()
            .find(|d| d.pos.distance(center) < 0.001)
            .expect("dot at centre");
        assert!((center_dot.radius - pitch * DOT_SIZE_RATIO).abs() < 0.001);
        assert_eq!(center_dot.alpha, 1.0);
        let mut max_edge_radius = 0.0_f32;
        let mut edge_alpha = 1.0_f32;
        for dot in &dots {
            let d = dot.pos.distance(center);
            if d > radius * 0.7 {
                max_edge_radius = max_edge_radius.max(dot.radius);
                edge_alpha = edge_alpha.min(dot.alpha);
            }
            assert!(dot.radius > 0.0);
            assert!((EDGE_ALPHA..=1.0).contains(&dot.alpha));
        }
        assert!(max_edge_radius < center_dot.radius * 0.75);
        assert!(edge_alpha < 1.0);
        // A dot 70% of the way out is smaller than the centre dot.
        let mid = dots
            .iter()
            .find(|d| {
                let d2 = d.pos.distance(center);
                d2 > radius * 0.4 && d2 < radius * 0.6
            })
            .expect("mid dot");
        assert!(mid.radius < center_dot.radius);
        assert!(mid.alpha < center_dot.alpha);
    }

    #[test]
    fn empty_when_radius_is_zero() {
        assert!(dot_layout(Pos2::ZERO, 20.0, 0.0).is_empty());
        assert!(dot_layout(Pos2::ZERO, 0.0, 20.0).is_empty());
    }

    #[test]
    fn burst_curve_grows_overshoots_and_fades() {
        assert_eq!(DURATION, 0.6);
        let start = burst_frame(0.0);
        assert_eq!(start.alpha, 0.0);
        assert_eq!(start.dot_scale, 0.0);
        assert!((start.radius_scale - START_RADIUS_SCALE).abs() < 0.001);

        let early = burst_frame(0.06);
        assert!(early.alpha > 0.0 && early.dot_scale > 0.0);
        assert!(early.radius_scale > start.radius_scale);

        let mid = burst_frame(0.30);
        assert!(mid.alpha > 0.5);
        assert!(mid.dot_scale > 0.99);
        assert!(mid.radius_scale > start.radius_scale);

        // Slight overshoot before settling back to the resting radius.
        let peak_scale = (0..=60)
            .map(|i| burst_frame(i as f32 * 0.01).radius_scale)
            .fold(0.0_f32, f32::max);
        assert!(peak_scale > 1.005, "peak {peak_scale} did not overshoot");
        assert!(peak_scale < 1.15, "peak {peak_scale} overshoots too far");

        // Radius grows outward until the overshoot peak, then settles.
        let mut last = 0.0;
        for i in 0..=35 {
            let s = burst_frame(i as f32 * 0.01).radius_scale;
            assert!(s >= last - 0.0001);
            last = s;
        }

        let late = burst_frame(0.55);
        assert!(late.alpha < mid.alpha);
        let end = burst_frame(DURATION);
        assert_eq!(end.alpha, 0.0);
        assert!((end.radius_scale - 1.0).abs() < 0.001);
        assert_eq!(burst_frame(DURATION + 0.5).alpha, 0.0);
    }

    #[test]
    fn burst_is_short_and_does_not_loop() {
        // Opacity is fully gone shortly after DURATION, and the burst is only
        // visible in the short window around the start.
        let mut visible = 0;
        for i in 0..120 {
            let elapsed = i as f32 * 0.01;
            if burst_frame(elapsed).alpha > 0.01 {
                visible += 1;
            }
        }
        assert!(visible <= 61, "burst visible for {visible} of 120 steps");
        assert!(visible >= 40, "burst too short: {visible} steps");
    }

    #[test]
    fn colours_are_nexus_cyan_on_dusk() {
        assert_eq!(NEXUS_CYAN, Color32::from_rgb(0x4F, 0xD6, 0xE0));
        assert_ne!(NEXUS_CYAN, NEXUS_CYAN_LIGHT);
        let dark = theme::BUILT_IN_THEMES[0];
        assert_eq!(dark.id, "dusk");
        assert_eq!(dark.primary, Color32::from_rgb(0x92, 0x77, 0xFF));
    }

    #[test]
    fn disc_is_about_two_and_a_half_icon_widths() {
        let diameter_ratio = 2.0 * MAX_RADIUS_RATIO;
        assert!((2.2..=2.6).contains(&diameter_ratio));
    }
}
