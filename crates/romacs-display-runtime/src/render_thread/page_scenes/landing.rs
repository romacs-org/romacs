//! The *Romacs* landing's mark: a lit, turning object (`landing_mark.wgsl`,
//! reading the mark's distance field from `landing_field.wgsl`), and where it
//! and the wordmark under it lie in a block of text cells.  It draws nothing
//! where the mark is not, so the page's own background shows through at the
//! frame's opacity.  Every motion is a function of the landing's age, which
//! the shader takes as uniforms (`uniforms`).  Each plays once and ends in
//! the still frame, which reduced motion shows at once; on the loading screen
//! the turn and the light go on ([`Turn`]).
//!
//! Pure: geometry and an age in, uniforms and WGSL out.  The mark's outlines
//! and where a view puts it and the wordmark come from romacs-logo, so this
//! rendition and the braille one sit in the same places.

use romacs_display_protocol::px;
use std::sync::OnceLock;

use kurbo::{Affine, BezPath, PathEl, Rect, Shape, Size};
use romacs_display_protocol::text_animation::{LETTER_RISE, LogoColours, ease_in_out};
use romacs_logo::landing::{ENTRANCE_MS, MOTION_MS};
use romacs_renderer_wgpu::shader_surface::SurfaceUniformInit;

/// Eight surface slots. The last carries the two independently variable
/// colours as a single vector.
pub(super) type SurfaceValues = [[f32; 4]; 8];

pub(super) fn surface_layout() -> [SurfaceUniformInit; 8] {
    std::array::from_fn(|i| SurfaceUniformInit {
        name: format!("u{i}"), value: [0.0; 4], components: if i == 7 { 2 } else { 1 },
    })
}

/// The uniforms drawing GEOMETRY in COLOURS AGE seconds into the motion, its
/// mark turning as TURN says; without an age, the still frame's.
pub(super) fn uniforms(g: &Geometry, colours: LogoColours, turn: Turn, age: Option<f64>) -> SurfaceValues {
    let [yaw, pitch, light, entrance] = age.map_or([YAW.1, PITCH.1, 1.0, 1.0], |age| pose(turn, age));
    let one = |value| [value, 0.0, 0.0, 0.0];
    [
        one(yaw), one(pitch), one(light), one(entrance),
        one(px::narrow(g.dot.width)), one(px::narrow(g.dot.height)), one(px::narrow(g.margin)),
        [packed(key_light(colours.mark)), ribbon(colours), 0.0, 0.0],
    ]
}

/// The mark's yaw, its pitch, how far its light has crossed it and how much
/// of it is assembled, AGE seconds into the motion.
fn pose(turn: Turn, age: f64) -> [f32; 4] {
    let swing = |(from, to): (f32, f32), ms| from + (to - from) * px::narrow(ease_in_out(turn.leg(age, ms, true)));
    [
        swing(YAW, 9000),
        swing(PITCH, MOTION_MS),
        px::narrow(turn.leg(age, 7000, false)),
        px::narrow(Turn::Once.leg(age, ENTRANCE_MS, false)),
    ]
}

fn ribbon(colours: LogoColours) -> f32 {
    colours.ribbon.map_or(-1.0, |rgb| packed(rgb.map(|c| f32::from(c) / 255.0)))
}

/// The turn: yaw and pitch in degrees, each swinging between two values.
const YAW: (f32, f32) = (12.0, -7.0);
const PITCH: (f32, f32) = (-6.0, 4.0);
/// The margin around the mark the glow reaches into, in mark heights.
const MARGIN: f64 = 0.17;

/// The smallest mark worth drawing as an object, in logical pixels; a
/// smaller one stays in its braille cells.
const MIN_MARK: f64 = 48.0;

/// The distance field's surface size in logical pixels: its height.
const FIELD_HEIGHT: u32 = 640;

/// Where the landing draws in a block of text cells, in logical pixels.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Geometry {
    /// The placement within the block.
    pub placement: Rect,
    /// The mark's shader box within the block; the mark is this box
    /// less `margin` above and below, with space to the sides for ribbons.
    pub mark: Rect,
    pub margin: f64,
    /// The wordmark's box within the block.
    pub word: Rect,
    /// The braille dot pitch: half a cell wide, a quarter high.
    pub dot: Size,
}

impl Geometry {
    pub(super) fn mark_size(&self) -> (u32, u32) {
        (px::extent64(self.mark.width().round()), px::extent64(self.mark.height().round()))
    }
}

/// The landing in a VIEW whose cells are CELL logical pixels, or `None`
/// when it would be too small to draw.
pub(crate) fn geometry(view: romacs_logo::View, cell: Size, ribbons: bool) -> Option<Geometry> {
    if !view.valid() || cell.width < 1.0 || cell.height < 1.0 {
        return None;
    }
    let placed = romacs_logo::placement(view);
    let px = |(x, y, w, h): (f64, f64, f64, f64)| {
        Rect::new(x, y, x + w, y + h).scale_from_origin(cell.height)
    };
    let (mark, word) = (px(placed.mark), px(placed.word));
    if mark.height() < MIN_MARK {
        return None;
    }
    let margin = (mark.height() * MARGIN).round();
    let cols = f64::from(u16::try_from(view.cols).ok()?);
    let rows = f64::from(u16::try_from(view.rows).ok()?);
    let block = Rect::new(0.0, 0.0, cols * cell.width, rows * cell.height);
    let sides = if ribbons {
        (0.5 * (block.width() - mark.width())).min(mark.height() * 1.1).max(margin)
    } else {
        margin
    };
    let shader = mark.inflate(sides, margin);
    let placement = shader.union(word.inflate(2.0, f64::from(LETTER_RISE) + 2.0)).intersect(block).expand();
    if placement.is_zero_area() {
        return None;
    }
    Some(Geometry {
        placement,
        mark: shader,
        margin,
        word,
        dot: Size::new(cell.width / 2.0, cell.height / 4.0),
    })
}

/// How long the mark turns under its light.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Turn {
    /// Into its pose, once: the page's.
    Once,
    /// For as long as it shows: the loading screen's, while work goes on.
    Forever,
}

impl Turn {
    /// How far through a motion MS milliseconds long AGE seconds are, from 0
    /// to 1.  One that goes on starts over at its end, or, BACK and forth,
    /// returns the way it came every other time.
    fn leg(self, age: f64, ms: u64, back: bool) -> f64 {
        let legs = age / std::time::Duration::from_millis(ms).as_secs_f64();
        match self {
            Self::Once => legs.min(1.0),
            Self::Forever if back && legs % 2.0 >= 1.0 => 1.0 - legs.fract(),
            Self::Forever => legs.fract(),
        }
    }
}

/// The distance field's surface size in logical pixels.
pub(crate) fn field_size() -> (u32, u32) {
    let (half, _) = halves();
    (px::extent64((f64::from(FIELD_HEIGHT) * half.0 / half.1).round()), FIELD_HEIGHT)
}

/// The mark's key light for the theme colour MARK: white tinted toward
/// MARK at its full brightness, so it keeps the mark lit on any theme and
/// takes the theme's hue.  The stock accent gives the warm light the mark
/// was drawn with.
pub(crate) fn key_light(mark: [u8; 3]) -> [f32; 3] {
    let peak = f32::from(mark.into_iter().max().unwrap_or(0)).max(1.0);
    mark.map(|c| 1.0 - KEY_TINT * (1.0 - f32::from(c) / peak))
}

/// How far the key light is tinted toward the theme colour.
const KEY_TINT: f32 = 0.43;

/// RGB, each from 0 to 1, as one uniform: 8 bits a channel, 0xRRGGBB, which
/// an f32 holds exactly (`landing_mark.wgsl` `key_light` unpacks it).
pub(crate) fn packed(rgb: [f32; 3]) -> f32 {
    let [r, g, b] = rgb.map(romacs_display_protocol::Color::channel);
    f32::from(u16::from_be_bytes([r, g])) * 256.0 + f32::from(b)
}

/// The mark's outlines in object space: its height spans y -1 to 1, y up,
/// centred.  The R (with its counter) first, then the crescent.
fn mark_outlines() -> (BezPath, BezPath) {
    let mut paths = romacs_logo::mark_paths()
        .into_iter()
        .map(|(_, d)| BezPath::from_svg(d).unwrap_or_default());
    let (mut r, mut crescent) = (paths.next().unwrap_or_default(), paths.next().unwrap_or_default());
    let bounds = r.bounding_box().union(crescent.bounding_box());
    let to_object = Affine::scale_non_uniform(2.0 / bounds.height(), -2.0 / bounds.height())
        * Affine::translate(-bounds.center().to_vec2());
    r.apply_affine(to_object);
    // Leave room between the two bevels as the mark turns.
    let centre = crescent.bounding_box().center().to_vec2();
    let inset = Affine::translate(centre) * Affine::scale_non_uniform(0.98, 0.89) * Affine::translate(-centre);
    crescent.apply_affine(Affine::translate((-0.035, 0.0)) * to_object * inset);
    (r, crescent)
}

/// The mark's half extent in object space and the field's.
fn halves() -> ((f64, f64), (f64, f64)) {
    static HALVES: OnceLock<((f64, f64), (f64, f64))> = OnceLock::new();
    *HALVES.get_or_init(|| {
        let (r, crescent) = mark_outlines();
        let b = r.bounding_box().union(crescent.bounding_box());
        let mark = (b.width() / 2.0, b.height() / 2.0);
        (mark, (mark.0 + 0.38, mark.1 + 0.38))
    })
}

/// Line segments along PATH, within TOLERANCE.
fn segments(path: &BezPath, tolerance: f64) -> Vec<[f64; 4]> {
    let mut out = Vec::new();
    let (mut start, mut at) = (kurbo::Point::ZERO, kurbo::Point::ZERO);
    kurbo::flatten(path, tolerance, |el| match el {
        PathEl::MoveTo(p) => (start, at) = (p, p),
        PathEl::LineTo(p) => {
            out.push([at.x, at.y, p.x, p.y]);
            at = p;
        }
        PathEl::ClosePath => {
            if at != start {
                out.push([at.x, at.y, start.x, start.y]);
            }
            at = start;
        }
        _ => {}
    });
    out
}

fn vec2(name: &str, (x, y): (f64, f64)) -> String {
    format!("const {name}: vec2<f32> = vec2<f32>({x:.5}, {y:.5});\n")
}

/// The distance field's WGSL: `landing_field.wgsl` after the mark's segments.
pub(crate) fn field_wgsl() -> &'static str {
    static SOURCE: OnceLock<String> = OnceLock::new();
    SOURCE.get_or_init(|| {
        let (r, crescent) = mark_outlines();
        let (r, crescent) = (segments(&r, 0.00055), segments(&crescent, 0.00055));
        let all: Vec<String> = r.iter().chain(&crescent)
            .map(|[ax, ay, bx, by]| format!("vec4<f32>({ax:.5}, {ay:.5}, {bx:.5}, {by:.5})"))
            .collect();
        let (_, field) = halves();
        format!(
            "const SEGMENT_COUNT: u32 = {n}u;\nconst R_SEGMENTS: u32 = {nr}u;\n{half}\
             var<private> SEGMENTS: array<vec4<f32>, {n}> = array<vec4<f32>, {n}>(\n{list});\n{body}",
            n = all.len(),
            nr = r.len(),
            half = vec2("FIELD_HALF", field),
            list = all.join(",\n"),
            body = include_str!("landing_field.wgsl"),
        )
    })
}

/// The lit mark's WGSL: `landing_mark.wgsl` after the extents it shares with
/// the field.
pub(crate) fn mark_wgsl() -> &'static str {
    static SOURCE: OnceLock<String> = OnceLock::new();
    SOURCE.get_or_init(|| {
        let (mark, field) = halves();
        format!("{}{}{}", vec2("FIELD_HALF", field), vec2("MARK_HALF", mark), include_str!("landing_mark.wgsl"))
    })
}

#[cfg(test)]
#[path = "tests/landing_test.rs"]
mod tests;
