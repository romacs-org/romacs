//! Synchronous native opacity controls, independent of replaceable scenes.
//!
//! Setters and keyboard focus serialize on this small CPU state. In particular
//! nil replaces the policy but retains the scalar already applied by the prior
//! setter, even when no scene carrying that setter was ever rendered.
use std::collections::HashMap;

#[derive(Debug)]
struct FrameOpacity {
    pair: [f32; 2],
    limit: f32,
    applied: f32,
}

#[derive(Debug, Default)]
pub(crate) struct FrameOpacityState {
    frames: HashMap<u64, FrameOpacity>,
    native_focus: Option<u64>,
}

impl FrameOpacityState {
    pub fn accept(&mut self, frame: u64, pair: [f32; 2], limit: f32) {
        let state = self.frames.entry(frame).or_insert(FrameOpacity {
            pair: [-1.0; 2],
            limit,
            applied: 1.0,
        });
        state.pair = pair;
        state.limit = limit;
        self.apply(frame);
    }

    pub fn focus(&mut self, frame: u64, focused: bool) {
        if focused {
            self.refocus(Some(frame));
        } else if self.native_focus == Some(frame) {
            // A late leave from A cannot clear a newer enter on B.
            self.refocus(None);
        }
    }

    pub fn applied(&self, frame: u64) -> Option<f32> {
        self.frames.get(&frame).map(|state| state.applied)
    }

    /// A frame with no control keeps its current opacity.
    #[expect(clippy::float_cmp, reason = "a change of even one step from 1.0 requires a new composition target")]
    pub(crate) fn update(&self, frame: u64, current: &mut f32) -> bool {
        let Some(alpha) = self.applied(frame) else { return false };
        if alpha == *current { return false; }
        *current = alpha;
        true
    }

    fn refocus(&mut self, focus: Option<u64>) {
        // GNU re-highlights only the old/new participants on a real change:
        // a stale focus event must not replay unrelated policies.
        let old = std::mem::replace(&mut self.native_focus, focus);
        if old != focus {
            for frame in old.into_iter().chain(focus) {
                self.apply(frame);
            }
        }
    }

    fn apply(&mut self, frame: u64) {
        if let Some(state) = self.frames.get_mut(&frame) {
            let alpha = state.pair[usize::from(self.native_focus != Some(frame))];
            if alpha >= 0.0 {
                state.applied = if (0.0..=1.0).contains(&state.limit) {
                    alpha.max(state.limit)
                } else {
                    alpha
                };
            }
        }
    }
}

#[cfg(test)]
mod tests;
