//! Kitty branch nodes. Each pair is a disk then a ring with the same arms.
//! See <https://github.com/kovidgoyal/kitty/pull/7681>.

use super::{Canvas, StrokeMetrics, box_drawing};
use romacs_display_protocol::{Color, px};

const ARMS: [char; 16] = [
    ' ', '╶', '╴', '─', '╷', '╵', '│', '┌', '┐', '└', '┘', '├', '┤', '┬', '┴', '┼',
];

pub(super) fn draw(cp: u32, canvas: &mut Canvas) {
    let pair = ((cp - 0xF5EE) / 2) as usize;
    if pair != 0 {
        box_drawing::draw(u32::from(ARMS[pair]), canvas);
    }
    let ring = cp & 1 != 0;
    let (w, h) = (canvas.width(), canvas.height());
    let metrics = StrokeMetrics::for_cell(canvas);
    let cx = metrics.vx_light.center_f32();
    let cy = metrics.hy_light.center_f32();
    let size = px::of(w.min(h));
    let radius = size * if ring { 0.39 } else { 0.30 };
    let hole = radius * 0.58;
    for y in 0..h {
        for x in 0..w {
            let d = (px::of(x) + 0.5 - cx).hypot(px::of(y) + 0.5 - cy);
            let coverage = (radius + 0.5 - d).clamp(0.0, 1.0);
            let pixel = &mut canvas.pixels[(y * w + x) as usize];
            *pixel = (*pixel).max(Color::channel(coverage));
            if ring {
                *pixel = (*pixel).min(Color::channel((d + 0.5 - hole).clamp(0.0, 1.0)));
            }
        }
    }
}

/// The horizontal edge passes over a live lane without joining it.
pub(super) fn bridge(canvas: &mut Canvas) {
    let (w, h) = (canvas.width(), canvas.height());
    let metrics = StrokeMetrics::for_cell(canvas);
    let (rail, edge) = (metrics.vx_light, metrics.hy_light);
    canvas.fill_rect(0, edge.start, w, edge.end, 255);
    canvas.fill_rect(rail.start, 0, rail.end, edge.start.saturating_sub(2), 255);
    canvas.fill_rect(rail.start, edge.end + 2, rail.end, h, 255);
}

/// Disk/ring with a missing parent, with or without a visible child.
/// Two short dots run down the same axis as a solid parent edge.
pub(super) fn gap(cp: u32, canvas: &mut Canvas) {
    let kind = cp - 0xF60F;
    let base = if kind < 2 { 0xF5EE } else { 0xF5F8 };
    draw(base + (kind & 1), canvas);
    let (w, h) = (canvas.width(), canvas.height());
    let metrics = StrokeMetrics::for_cell(canvas);
    let rail = metrics.vx_light;
    let size = metrics.light;
    let pitch = (h.saturating_sub(w) / 4).max(size + 1);
    for step in [1, 2] {
        let y = h.saturating_sub(pitch * step);
        canvas.fill_rect(rail.start, y, rail.end, y + size, 255);
    }
}
