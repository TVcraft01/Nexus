//! Vector icons drawn with the painter, so the Rust screens do not depend on
//! a bundled icon font. Each icon is drawn on a 24x24 grid scaled to its rect.

use eframe::egui::{self, Color32, Pos2, Rect, Stroke};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Icon {
    Home,
    Folder,
    Devices,
    Settings,
    Science,
    Plus,
    ChevronRight,
    Lock,
    Bell,
    Shield,
    Chat,
    Hub,
    Dns,
    Phone,
    Public,
    Memory,
    Refresh,
    FolderShared,
    Sync,
    Send,
    Radar,
    Info,
    Upload,
    Mouse,
    LinkOff,
    Palette,
    Widgets,
    ArrowBack,
    Robot,
    Image,
    Doc,
    Sheet,
    Archive,
    Audio,
    Video,
    File,
    Check,
    Play,
    TouchApp,
}

pub fn draw_icon(painter: &egui::Painter, rect: Rect, icon: Icon, color: Color32) {
    draw_icon_weighted(painter, rect, icon, color, 1.0);
}

/// Solid version for active or hovered icon buttons: the same paths with a
/// heavier stroke, so the glyph reads as filled at button sizes.
pub fn draw_icon_filled(painter: &egui::Painter, rect: Rect, icon: Icon, color: Color32) {
    draw_icon_weighted(painter, rect, icon, color, 2.6);
}

fn draw_icon_weighted(
    painter: &egui::Painter,
    rect: Rect,
    icon: Icon,
    color: Color32,
    weight: f32,
) {
    let scale = rect.width().min(rect.height()) / 24.0;
    let sw = (1.8 * scale * weight).max(1.3 * weight.min(1.4));
    let dot_weight = if weight > 1.0 { 1.45 } else { 1.0 };
    let stroke = Stroke::new(sw, color);
    let p = |x: f32, y: f32| -> Pos2 {
        Pos2::new(
            rect.center().x + (x - 12.0) * scale,
            rect.center().y + (y - 12.0) * scale,
        )
    };
    let line = |a: (f32, f32), b: (f32, f32)| {
        painter.line_segment([p(a.0, a.1), p(b.0, b.1)], stroke);
    };
    let poly = |pts: &[(f32, f32)]| {
        let points: Vec<Pos2> = pts.iter().map(|(x, y)| p(*x, *y)).collect();
        if points.len() >= 2 {
            painter.add(egui::Shape::line(points, stroke));
        }
    };
    let circle =
        |cx: f32, cy: f32, r: f32| painter.circle_stroke(p(cx, cy), r * scale, stroke);
    let dot = |cx: f32, cy: f32, r: f32| painter.circle_filled(p(cx, cy), r * scale * dot_weight, color);
    let round_rect = |x0: f32, y0: f32, x1: f32, y1: f32, radius: f32| {
        painter.rect_stroke(
            Rect::from_min_max(p(x0, y0), p(x1, y1)),
            egui::CornerRadius::same((radius * scale).round().max(0.0) as u8),
            stroke,
            egui::StrokeKind::Inside,
        );
    };
    let arc = |cx: f32, cy: f32, r: f32, a0: f32, a1: f32| {
        let mut points = Vec::new();
        let steps = 10;
        for i in 0..=steps {
            let t = i as f32 / steps as f32;
            let a = (a0 + (a1 - a0) * t).to_radians();
            points.push(p(cx + r * a.cos(), cy + r * a.sin()));
        }
        painter.add(egui::Shape::line(points, stroke));
    };
    match icon {
        Icon::Home => {
            poly(&[(4.0, 11.0), (12.0, 4.0), (20.0, 11.0)]);
            poly(&[(6.5, 10.5), (6.5, 20.0), (17.5, 20.0), (17.5, 10.5)]);
            poly(&[(10.0, 20.0), (10.0, 14.5), (14.0, 14.5), (14.0, 20.0)]);
        }
        Icon::Folder => {
            poly(&[
                (3.5, 7.0),
                (9.5, 7.0),
                (11.5, 9.0),
                (20.5, 9.0),
                (20.5, 19.0),
                (3.5, 19.0),
                (3.5, 7.0),
            ]);
        }
        Icon::FolderShared => {
            poly(&[
                (3.5, 7.0),
                (9.5, 7.0),
                (11.5, 9.0),
                (20.5, 9.0),
                (20.5, 19.0),
                (3.5, 19.0),
                (3.5, 7.0),
            ]);
            circle(14.0, 13.0, 1.8);
            arc(14.0, 17.5, 3.4, 190.0, 350.0);
        }
        Icon::Devices => {
            round_rect(3.0, 5.0, 15.0, 15.5, 2.0);
            line((6.0, 19.0), (12.0, 19.0));
            line((9.0, 15.5), (9.0, 19.0));
            round_rect(16.0, 10.0, 21.0, 20.0, 1.6);
        }
        Icon::Settings => {
            line((4.0, 7.0), (20.0, 7.0));
            line((4.0, 12.0), (20.0, 12.0));
            line((4.0, 17.0), (20.0, 17.0));
            dot(9.0, 7.0, 2.3);
            dot(15.0, 12.0, 2.3);
            dot(8.0, 17.0, 2.3);
        }
        Icon::Science => {
            poly(&[(9.0, 4.0), (15.0, 4.0)]);
            poly(&[(10.0, 4.0), (10.0, 10.0), (5.0, 19.0), (19.0, 19.0), (14.0, 10.0), (14.0, 4.0)]);
            line((8.0, 15.5), (16.0, 15.5));
        }
        Icon::Plus => {
            line((12.0, 5.0), (12.0, 19.0));
            line((5.0, 12.0), (19.0, 12.0));
        }
        Icon::ChevronRight => {
            poly(&[(9.5, 5.5), (16.0, 12.0), (9.5, 18.5)]);
        }
        Icon::ArrowBack => {
            line((5.0, 12.0), (19.0, 12.0));
            poly(&[(11.0, 6.0), (5.0, 12.0), (11.0, 18.0)]);
        }
        Icon::Lock => {
            round_rect(5.0, 11.0, 19.0, 20.0, 2.0);
            arc(12.0, 11.0, 4.2, 180.0, 360.0);
            line((8.0, 11.0), (8.0, 12.0));
            line((16.0, 11.0), (16.0, 12.0));
            dot(12.0, 15.5, 1.2);
        }
        Icon::Bell => {
            poly(&[(6.0, 17.0), (7.5, 15.0), (7.5, 11.0)]);
            arc(12.0, 10.5, 4.5, 180.0, 360.0);
            poly(&[(16.5, 11.0), (16.5, 15.0), (18.0, 17.0)]);
            line((5.5, 17.0), (18.5, 17.0));
            poly(&[(10.0, 19.5), (14.0, 19.5)]);
        }
        Icon::Shield => {
            poly(&[(12.0, 3.5), (19.0, 6.5), (19.0, 12.0), (12.0, 20.5), (5.0, 12.0), (5.0, 6.5), (12.0, 3.5)]);
            poly(&[(9.0, 12.0), (11.2, 14.2), (15.0, 10.0)]);
        }
        Icon::Chat => {
            round_rect(4.0, 5.0, 20.0, 16.5, 3.0);
            poly(&[(8.0, 16.5), (7.0, 20.0), (11.5, 16.5)]);
            line((8.0, 10.0), (16.0, 10.0));
            line((8.0, 13.0), (13.5, 13.0));
        }
        Icon::Hub => {
            circle(12.0, 12.0, 2.5);
            line((12.0, 9.5), (12.0, 5.0));
            line((12.0, 14.5), (12.0, 19.0));
            line((9.5, 12.0), (5.0, 12.0));
            line((14.5, 12.0), (19.0, 12.0));
            dot(12.0, 4.0, 1.4);
            dot(12.0, 20.0, 1.4);
            dot(4.0, 12.0, 1.4);
            dot(20.0, 12.0, 1.4);
        }
        Icon::Dns => {
            round_rect(4.0, 4.5, 20.0, 10.5, 2.0);
            round_rect(4.0, 13.5, 20.0, 19.5, 2.0);
            dot(7.5, 7.5, 1.0);
            dot(7.5, 16.5, 1.0);
            line((11.0, 7.5), (17.0, 7.5));
            line((11.0, 16.5), (17.0, 16.5));
        }
        Icon::Phone => {
            round_rect(7.0, 3.0, 17.0, 21.0, 2.6);
            line((10.5, 5.8), (13.5, 5.8));
            dot(12.0, 18.4, 0.9);
        }
        Icon::Public => {
            circle(12.0, 12.0, 8.0);
            painter.add(egui::Shape::line(
                (0..=20)
                    .map(|i| {
                        let a = (i as f32 / 20.0) * std::f32::consts::TAU;
                        p(12.0 + 3.6 * a.cos(), 12.0 + 8.0 * a.sin())
                    })
                    .collect(),
                stroke,
            ));
            line((4.0, 12.0), (20.0, 12.0));
        }
        Icon::Memory => {
            round_rect(5.5, 7.0, 18.5, 17.0, 1.8);
            round_rect(8.5, 10.0, 15.5, 14.0, 0.8);
            line((8.0, 7.0), (8.0, 4.0));
            line((12.0, 7.0), (12.0, 4.0));
            line((16.0, 7.0), (16.0, 4.0));
            line((8.0, 17.0), (8.0, 20.0));
            line((12.0, 17.0), (12.0, 20.0));
            line((16.0, 17.0), (16.0, 20.0));
        }
        Icon::Refresh => {
            arc(12.0, 12.0, 7.0, -60.0, 240.0);
            poly(&[(15.5, 4.0), (17.0, 8.5), (12.5, 9.0)]);
        }
        Icon::Sync => {
            arc(12.0, 12.0, 7.0, 200.0, 340.0);
            poly(&[(18.5, 6.5), (19.0, 10.5), (15.0, 10.0)]);
            arc(12.0, 12.0, 7.0, 20.0, 160.0);
            poly(&[(5.5, 17.5), (5.0, 13.5), (9.0, 14.0)]);
        }
        Icon::Send => {
            poly(&[(4.0, 11.0), (20.0, 4.0), (14.0, 20.0), (11.0, 13.0), (4.0, 11.0)]);
            line((11.0, 13.0), (20.0, 4.0));
        }
        Icon::Radar => {
            dot(12.0, 12.0, 1.4);
            arc(12.0, 12.0, 4.5, -80.0, 80.0);
            arc(12.0, 12.0, 8.0, -60.0, 60.0);
            line((12.0, 12.0), (18.0, 7.0));
        }
        Icon::Info => {
            circle(12.0, 12.0, 8.0);
            dot(12.0, 8.0, 1.0);
            line((12.0, 11.5), (12.0, 16.5));
        }
        Icon::Upload => {
            line((4.0, 17.0), (4.0, 20.0));
            line((4.0, 20.0), (20.0, 20.0));
            line((20.0, 20.0), (20.0, 17.0));
            line((12.0, 16.0), (12.0, 5.0));
            poly(&[(7.5, 9.5), (12.0, 5.0), (16.5, 9.5)]);
        }
        Icon::Mouse => {
            round_rect(7.0, 3.5, 17.0, 20.5, 4.5);
            line((12.0, 3.5), (12.0, 10.0));
            line((7.0, 10.0), (17.0, 10.0));
        }
        Icon::TouchApp => {
            poly(&[(10.5, 12.5), (10.5, 5.5)]);
            arc(12.0, 5.5, 1.5, 180.0, 360.0);
            line((13.5, 5.5), (13.5, 12.5));
            poly(&[
                (13.5, 12.5),
                (13.5, 11.0),
                (16.5, 11.0),
                (18.5, 14.0),
                (18.5, 18.0),
                (16.5, 20.5),
                (10.5, 20.5),
                (8.0, 17.0),
                (9.5, 15.5),
                (10.5, 16.5),
                (10.5, 12.5),
            ]);
        }
        Icon::LinkOff => {
            poly(&[(9.0, 8.0), (7.0, 10.0), (7.0, 13.0), (9.5, 15.5)]);
            poly(&[(15.0, 16.0), (17.0, 14.0), (17.0, 11.0), (14.5, 8.5)]);
            line((10.0, 14.0), (14.0, 10.0));
            line((4.0, 4.0), (20.0, 20.0));
        }
        Icon::Palette => {
            circle(12.0, 12.0, 8.0);
            dot(8.5, 9.5, 1.3);
            dot(13.0, 8.0, 1.3);
            dot(15.5, 12.5, 1.3);
            circle(10.5, 15.0, 1.2);
        }
        Icon::Widgets => {
            round_rect(4.0, 4.0, 10.5, 10.5, 1.8);
            round_rect(13.5, 4.0, 20.0, 10.5, 1.8);
            round_rect(4.0, 13.5, 10.5, 20.0, 1.8);
            round_rect(13.5, 13.5, 20.0, 20.0, 1.8);
        }
        Icon::Robot => {
            round_rect(5.0, 8.0, 19.0, 18.5, 3.0);
            line((12.0, 8.0), (12.0, 4.5));
            dot(12.0, 4.0, 1.1);
            dot(9.0, 12.5, 1.2);
            dot(15.0, 12.5, 1.2);
            line((9.5, 15.5), (14.5, 15.5));
        }
        Icon::Image => {
            round_rect(4.0, 5.0, 20.0, 19.0, 2.0);
            dot(8.5, 9.5, 1.4);
            poly(&[(5.0, 17.0), (10.0, 12.0), (14.0, 16.0), (16.5, 13.5), (19.0, 16.0)]);
        }
        Icon::Doc => {
            poly(&[(6.0, 3.5), (14.5, 3.5), (18.0, 7.0), (18.0, 20.5), (6.0, 20.5), (6.0, 3.5)]);
            poly(&[(14.5, 3.5), (14.5, 7.0), (18.0, 7.0)]);
            line((9.0, 11.5), (15.0, 11.5));
            line((9.0, 15.0), (15.0, 15.0));
        }
        Icon::Sheet => {
            round_rect(4.0, 5.0, 20.0, 19.5, 2.0);
            line((4.0, 10.0), (20.0, 10.0));
            line((4.0, 14.5), (20.0, 14.5));
            line((10.0, 5.0), (10.0, 19.5));
            line((15.0, 5.0), (15.0, 19.5));
        }
        Icon::Archive => {
            round_rect(4.0, 4.0, 20.0, 8.0, 1.4);
            poly(&[(5.5, 8.0), (5.5, 20.0), (18.5, 20.0), (18.5, 8.0)]);
            line((10.0, 12.0), (14.0, 12.0));
            line((12.0, 12.0), (12.0, 16.0));
        }
        Icon::Audio => {
            poly(&[(9.0, 16.0), (9.0, 6.0), (18.0, 4.0), (18.0, 14.0)]);
            dot(7.0, 16.5, 2.4);
            dot(16.0, 14.5, 2.4);
        }
        Icon::Video => {
            round_rect(3.5, 6.0, 15.5, 18.0, 2.4);
            poly(&[(15.5, 10.0), (20.5, 7.0), (20.5, 17.0), (15.5, 14.0)]);
        }
        Icon::File => {
            poly(&[(6.0, 3.5), (14.5, 3.5), (18.0, 7.0), (18.0, 20.5), (6.0, 20.5), (6.0, 3.5)]);
            poly(&[(14.5, 3.5), (14.5, 7.0), (18.0, 7.0)]);
        }
        Icon::Check => {
            poly(&[(5.0, 12.5), (9.5, 17.0), (19.0, 7.0)]);
        }
        Icon::Play => {
            poly(&[(8.0, 5.0), (19.0, 12.0), (8.0, 19.0), (8.0, 5.0)]);
        }
    }
}
