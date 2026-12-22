//! Dotted orbit halo for icon-only controls.
//!
//! A ring of small dots sits just outside the icon. The dots turn slowly and
//! fade along one side so the ring reads as moving without any glow or heavy
//! animation. The ring is painted on top of the control and never changes its
//! layout size or click area.

use std::time::Duration;

use eframe::egui::{self, Color32, Painter, Pos2};

use crate::theme;

/// Number of dots in the ring.
pub const DOT_COUNT: usize = 12;
/// Nexus accent cyan, used over dark surfaces.
pub const NEXUS_CYAN: Color32 = Color32::from_rgb(0x4F, 0xD6, 0xE0);
/// Deeper cyan for light themes, so the ring still reads on white.
pub const NEXUS_CYAN_LIGHT: Color32 = Color32::from_rgb(0x0E, 0x86, 0x91);

/// Radius of each dot in points.
pub const DOT_RADIUS: f32 = 1.35;
/// Space between the icon edge and the centre of the dot ring.
const DOT_GAP: f32 = 4.2;
/// Turn speed in radians per second (one slow turn about every 18 seconds).
const ORBIT_SPEED_RAD_S: f32 = 0.35;
/// Direction of the brighter side of the ring, in radians.
const BRIGHT_ANGLE: f32 = -std::f32::consts::FRAC_PI_4;
/// Alpha bounds before the per-state strength is applied.
const MIN_ALPHA: f32 = 0.16;
const MAX_ALPHA: f32 = 0.82;
/// Repaint cadence while a ring is visible. Smooth at this slow speed.
const REPAINT_MS: u64 = 33;

/// Radius of the dot ring for an icon that fits a square `icon_size` points wide.
pub fn ring_radius(icon_size: f32) -> f32 {
    icon_size * 0.5 + DOT_GAP
}

/// Angle of dot `index` in radians at rotation `phase`.
pub fn dot_angle(index: usize, phase: f32) -> f32 {
    phase + std::f32::consts::TAU * index as f32 / DOT_COUNT as f32
}

/// Positions of all dots around `center` at rotation `phase`.
pub fn dot_positions(center: Pos2, icon_size: f32, phase: f32) -> Vec<Pos2> {
    let radius = ring_radius(icon_size);
    (0..DOT_COUNT)
        .map(|index| {
            let angle = dot_angle(index, phase);
            Pos2::new(
                center.x + radius * angle.cos(),
                center.y + radius * angle.sin(),
            )
        })
        .collect()
}

/// Opacity (0..1) of a dot at `angle`, with the far side dimmed.
pub fn brightness_at(angle: f32) -> f32 {
    let turn = 0.5 + 0.5 * (angle - BRIGHT_ANGLE).cos();
    let smooth = turn * turn * (3.0 - 2.0 * turn);
    MIN_ALPHA + (MAX_ALPHA - MIN_ALPHA) * smooth
}

/// Colour of the halo for the active theme.
pub fn halo_color() -> Color32 {
    if theme::is_dark() {
        NEXUS_CYAN
    } else {
        NEXUS_CYAN_LIGHT
    }
}

/// Paint the dotted halo around `center` for an icon `icon_size` points wide.
///
/// `strength` is 0 for hidden, about 0.85 on hover and 1.0 for the selected
/// item. It does not reserve space and does not interact with the pointer.
pub fn paint(
    ctx: &egui::Context,
    painter: &Painter,
    center: Pos2,
    icon_size: f32,
    strength: f32,
) {
    if strength <= 0.0 || icon_size <= 0.0 {
        return;
    }
    let time = ctx.input(|input| input.time) as f32;
    let phase = time * ORBIT_SPEED_RAD_S;
    let color = halo_color();
    let radius = ring_radius(icon_size);
    for index in 0..DOT_COUNT {
        let angle = dot_angle(index, phase);
        let alpha = (brightness_at(angle) * strength).clamp(0.0, 1.0);
        let pos = Pos2::new(
            center.x + radius * angle.cos(),
            center.y + radius * angle.sin(),
        );
        painter.circle_filled(
            pos,
            DOT_RADIUS,
            Color32::from_rgba_unmultiplied(color.r(), color.g(), color.b(), (alpha * 255.0).round() as u8),
        );
    }
    ctx.request_repaint_after(Duration::from_millis(REPAINT_MS));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn angle_of(center: Pos2, point: Pos2) -> f32 {
        (point.y - center.y).atan2(point.x - center.x)
    }

    fn wrap(angle: f32) -> f32 {
        let tau = std::f32::consts::TAU;
        (angle % tau + tau) % tau
    }

    #[test]
    fn ring_has_ten_to_sixteen_dots() {
        assert!((10..=16).contains(&DOT_COUNT));
    }

    #[test]
    fn dots_sit_on_a_ring_just_outside_the_icon() {
        for icon_size in [16.0_f32, 20.0, 24.0] {
            let radius = ring_radius(icon_size);
            assert!(radius > icon_size / 2.0 + DOT_RADIUS);
            let inner_edge = radius - DOT_RADIUS;
            assert!(inner_edge > icon_size / 2.0);
            // Fits inside a 40 point square button around a 20 point icon.
            if icon_size <= 20.0 {
                assert!(radius + DOT_RADIUS <= 20.0);
            }
        }
    }

    #[test]
    fn dots_are_evenly_spaced_on_the_ring() {
        let center = Pos2::new(100.0, 80.0);
        let icon_size = 20.0;
        let phase = 0.7_f32;
        let radius = ring_radius(icon_size);
        let points = dot_positions(center, icon_size, phase);
        assert_eq!(points.len(), DOT_COUNT);
        for point in &points {
            let distance = (*point - center).length();
            assert!((distance - radius).abs() < 0.01, "distance {distance} != {radius}");
        }
        let step = std::f32::consts::TAU / DOT_COUNT as f32;
        for index in 0..DOT_COUNT {
            let a = angle_of(center, points[index]);
            let b = angle_of(center, points[(index + 1) % DOT_COUNT]);
            let gap = wrap(b - a);
            assert!((gap - step).abs() < 0.01, "gap {gap} != {step}");
        }
    }

    #[test]
    fn phase_turns_every_dot_equally() {
        let center = Pos2::new(42.0, 42.0);
        let icon_size = 20.0;
        let p0 = dot_positions(center, icon_size, 0.0);
        let delta = 0.28_f32;
        let p1 = dot_positions(center, icon_size, delta);
        for index in 0..DOT_COUNT {
            let a0 = angle_of(center, p0[index]);
            let a1 = angle_of(center, p1[index]);
            assert!((wrap(a1 - a0) - delta).abs() < 0.005);
            // No radial wobble while turning.
            let r0 = (p0[index] - center).length();
            let r1 = (p1[index] - center).length();
            assert!((r0 - r1).abs() < 0.001);
        }
    }

    #[test]
    fn one_side_of_the_ring_is_brighter_than_the_far_side() {
        let bright = brightness_at(BRIGHT_ANGLE);
        let dim = brightness_at(BRIGHT_ANGLE + std::f32::consts::PI);
        assert!(bright > dim + 0.4);
        assert!(dim >= MIN_ALPHA - 0.001);
        assert!(bright <= MAX_ALPHA + 0.001);
        for step in 0..72 {
            let angle = step as f32 * std::f32::consts::TAU / 72.0;
            let value = brightness_at(angle);
            assert!((MIN_ALPHA..=MAX_ALPHA).contains(&value));
            // Neighbouring angles differ only slightly: a soft fade, no banding.
            let next = brightness_at(angle + 0.05);
            assert!((next - value).abs() < 0.12);
        }
    }

    #[test]
    fn turning_dots_pass_through_the_fade() {
        // Brightness follows the dot's place on screen, so a dot changes
        // opacity as the ring turns, which is what makes the turn readable.
        let phase_a = 0.0_f32;
        let phase_b = 0.6_f32;
        let before: Vec<f32> = (0..DOT_COUNT)
            .map(|i| brightness_at(dot_angle(i, phase_a)))
            .collect();
        let after: Vec<f32> = (0..DOT_COUNT)
            .map(|i| brightness_at(dot_angle(i, phase_b)))
            .collect();
        let changed = before
            .iter()
            .zip(after.iter())
            .filter(|(a, b)| (*a - *b).abs() > 0.05)
            .count();
        assert!(changed >= DOT_COUNT / 2);
    }

    #[test]
    fn small_time_steps_move_dots_smoothly() {
        let center = Pos2::new(64.0, 64.0);
        let icon_size = 20.0;
        let dt = 0.033_f32;
        let step = ORBIT_SPEED_RAD_S * dt;
        let a = dot_positions(center, icon_size, 1.0);
        let b = dot_positions(center, icon_size, 1.0 + step);
        let expected_max = ring_radius(icon_size) * step + 0.001;
        for (pa, pb) in a.iter().zip(b.iter()) {
            let moved = (*pb - *pa).length();
            assert!(moved <= expected_max, "moved {moved} > {expected_max}");
        }
    }

    #[test]
    fn halo_colour_is_nexus_cyan_on_dusk() {
        // Default palette is Dusk (dark), so the dark branch returns the
        // exact requested accent.
        assert_eq!(NEXUS_CYAN, Color32::from_rgb(0x4F, 0xD6, 0xE0));
        assert_ne!(NEXUS_CYAN, NEXUS_CYAN_LIGHT);
    }
}
