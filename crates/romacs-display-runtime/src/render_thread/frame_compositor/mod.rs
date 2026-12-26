//! Compositor-owned visual state for one top-level GUI frame.
//!
//! The compositor holds the immutable editor scene the render thread is
//! currently presenting, plus every piece of renderer-owned visual state
//! layered over it: the root pass's kept rows, cursor visuals, child-frame
//! presentations, and media surfaces.
//!
//! GNU-compatible editor state stays authoritative and changes atomically;
//! nothing here mutates window geometry or re-runs Lisp.

use std::collections::{HashMap, HashSet};

use super::child_frames::ChildFrameManager;
use super::motion_clock::Motion;
use romacs_display_protocol::frame_glyphs::FrameGlyphBuffer;
use romacs_display_protocol::types::Point;
use romacs_renderer_wgpu::WgpuGlyphAtlas;

mod child_frames;
#[cfg(test)]
mod motion_test;

/// What can move in a window, each by a rule of its own for when it next
/// looks different (`Motion`).
#[derive(Debug, enumset::EnumSetType, strum::EnumCount, strum::VariantNames)]
#[strum(serialize_all = "snake_case")]
pub(crate) enum Mover {
    /// Text animations: marks, sweeps, flashes, the landing.
    Text,
    Films,
    /// Text easing into another face.
    Faces,
    /// The afterglow of a selection.
    Glow,
    /// Child frames revealing and their ghosts fading.
    Layers,
    /// The busy mark's bursts.
    Busy,
    /// A document scrolling to where a key sent it.
    Documents,
}

/// Whether nobody looks at a window. Films, face changes, glows and the busy
/// mark then rest. The text animations keep their own, as they stop midway.
#[derive(Default)]
struct Unwatched {
    unfocused: bool,
    occluded: bool,
}

/// Glyph composition and rendering state for a frame window.
pub(crate) struct FrameCompositor {
    /// The presentation drawn from, shared with the draw that reads it: a
    /// draw copies it only to change it (`take_current_frame_for_render`).
    pub current_frame: Option<std::sync::Arc<FrameGlyphBuffer>>,
    /// Text animations drawn over the current frame at every draw.
    pub(in crate::render_thread) text_animations: super::text_animations::TextAnimations,
    /// Text easing into the face it changed to, drawn over the current
    /// frame at every draw.
    pub(in crate::render_thread) face_transitions: super::face_transitions::FaceTransitions,
    /// What a list's selected row leaves glowing as it goes to another,
    /// drawn under the selections of every frame.
    pub(in crate::render_thread) afterglow: super::afterglow::Afterglow,
    /// What the current frame plays.
    pub(in crate::render_thread) playing: super::playing::Playing,
    unwatched: Unwatched,
    /// Unique generation of the composed editor scene. Frame replacement and
    /// renderer-owned terminal replacement both advance it, so face
    /// aggregation cannot observe stale state.
    pub current_scene_generation: u64,
    pub child_frames: ChildFrameManager,
    hidden_child_frames: HashSet<u64>,
    pub(super) pending_child_frame_removals_to_present: Vec<u64>,
    pub glyph_atlas: Option<WgpuGlyphAtlas>,
    /// Content of the scene changed: the next frame must repaint layers.
    pub dirty: bool,
    /// The root glyph pass's rows, kept across frames
    /// (`romacs_renderer_wgpu::RowCache`, `render_pass::scene`). Its
    /// instances sample the glyph atlas: it goes with it on a device reset.
    pub(in crate::render_thread) root_picture: Option<romacs_renderer_wgpu::RowCache>,
    /// What each child frame's glyph pass last drew, by frame ID, a live
    /// frame's or its ghost's, while one is drawn. It goes with the glyph
    /// atlas on a device reset, as `root_picture` does.
    pub(in crate::render_thread) child_pictures: HashMap<u64, romacs_renderer_wgpu::GlyphPicture>,
    /// The surfaces the last presented picture referenced, root and child
    /// frames, drawn or not: the window to redraw when one is written.
    shown_surfaces: HashSet<u32>,
    /// The models in the last picture, each as it was drawn; empty after a
    /// draw that failed, which the coordinator or the next scene draws again.
    pub(in crate::render_thread) shown_models: super::models::ModelPicture,
}

impl FrameCompositor {
    /// Halt or resume the text animations and what plays, and settle the
    /// face transitions and glows, as the window loses or regains focus.
    pub(in crate::render_thread) fn focus_animations(&mut self, focused: bool) {
        self.text_animations.focus(focused);
        self.unwatched.unfocused = !focused;
        if !focused {
            self.face_transitions.settle();
            self.afterglow.douse();
        }
    }

    /// The same, as the window is occluded or exposed.
    pub(in crate::render_thread) fn occlude_animations(&mut self, occluded: bool) {
        self.text_animations.occlude(occluded);
        self.unwatched.occluded = occluded;
        if occluded {
            self.face_transitions.settle();
            self.afterglow.note_drawn(|_| false);
        }
    }

    /// Whether the window has the focus and shows, as far as it was told.
    pub(in crate::render_thread) fn watched(&self) -> bool { !self.unwatched.unfocused && !self.unwatched.occluded }

    /// Whether what plays moves here, where the display ALLOWS it.
    pub(in crate::render_thread) fn plays(&self, allows: bool) -> bool { allows && self.watched() }

    /// What each mover the compositor holds asks of the window's clock, films
    /// only where `PLAYS_MOVE`.
    pub(in crate::render_thread) fn motions(&self, plays_move: bool) -> [(Mover, Motion); 5] {
        [
            (Mover::Text, self.text_animations.motion()),
            (Mover::Films, if self.plays(plays_move) { self.playing.motion() } else { Motion::default() }),
            (Mover::Faces, self.face_transitions.motion()),
            (Mover::Glow, self.afterglow.motion()),
            (Mover::Layers, self.child_frames.motion()),
        ]
    }

    /// All of them together, the pointer at POINTER.
    pub(in crate::render_thread) fn motion(&mut self, pointer: Option<Point>, plays_move: bool) -> Motion {
        self.text_animations.point(pointer);
        self.motions(plays_move).into_iter().fold(Motion::default(), |all, (_, motion)| all.and(motion))
    }

    /// A compositor holding no scene yet.
    ///
    /// `glyph_atlas` is `None` before the wgpu device exists (and again after
    /// device loss); every other field starts empty, so this is the single
    /// construction path for both frame-render-state constructors.
    pub(super) fn new(glyph_atlas: Option<WgpuGlyphAtlas>) -> Self {
        Self {
            current_frame: None,
            text_animations: super::text_animations::TextAnimations::default(),
            face_transitions: super::face_transitions::FaceTransitions::default(),
            afterglow: super::afterglow::Afterglow::default(),
            playing: super::playing::Playing::default(),
            unwatched: Unwatched::default(),
            current_scene_generation: 0,
            child_frames: ChildFrameManager::new(),
            hidden_child_frames: HashSet::new(),
            pending_child_frame_removals_to_present: Vec::new(),
            glyph_atlas,
            dirty: false,
            root_picture: None,
            child_pictures: HashMap::new(),
            shown_surfaces: HashSet::new(),
            shown_models: super::models::ModelPicture::new(),
        }
    }

    /// A frame presented: its glyph passes referenced REFERENCED.
    pub(in crate::render_thread) fn note_shown_surfaces(&mut self, referenced: HashSet<u32>) {
        self.shown_surfaces = referenced;
    }

    /// Whether the last presented picture shows SURFACE.
    pub(in crate::render_thread) fn shows(&self, surface: u32) -> bool { self.shown_surfaces.contains(&surface) }

    /// Whether the last presented picture shows any of SURFACES.
    pub(in crate::render_thread) fn shows_any(&self, surfaces: &HashSet<u32>) -> bool {
        !self.shown_surfaces.is_disjoint(surfaces)
    }
}
