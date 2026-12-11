//! Raw motion under X11's confining grab, and which pointer it holds.
//!
//! winit-x11 hands raw motion over as the X server gives it: each raw
//! event of the grabbed pointer twice, back to back, once for its grab and
//! once for its root window's selection (xserver's `FilterRawEvents` drops
//! the second only for a grab on the root window, and winit-x11 grabs on
//! its own). Only the grabbed pointer is the capture's, the client pointer
//! a core grab takes: another master pointer (MPX) moves a cursor of its
//! own. Which one that is the X server says, over a connection of its own
//! that may stall: a worker thread asks, so the render thread never waits,
//! and the motion that comes meanwhile waits for the answer.

use std::sync::mpsc::{Receiver, SyncSender, TrySendError};
use winit::event::DeviceId;

/// The raw motions kept while the grabbed pointer is asked for: when they
/// are all there before the answer, the pointer that moved first is taken.
const AWAITED: usize = 8;

/// A raw motion: the pointing device and its delta.
type RawMotion = (Option<DeviceId>, (f64, f64));

/// A confining grab's raw motion, as the capture takes it. Each motion let
/// through is remembered, and the next one identical to it is its twin,
/// dropped; a motion repeated for real comes as a second pair, whose first
/// goes.
#[derive(Debug)]
pub(in crate::render_thread) struct ConfinedMotion {
    /// The capture's generation, which an answer names.
    generation: u64,
    /// The grabbed pointer, or the first to move under the grab when the X
    /// server could not say which it is.
    device: Option<DeviceId>,
    /// While the grabbed pointer is asked for: the raw motion so far.
    awaiting: Option<Vec<RawMotion>>,
    twin: Option<(u64, u64)>,
}

impl ConfinedMotion {
    /// The grab of DEVICE, known.
    #[cfg(test)]
    pub fn of(device: Option<DeviceId>) -> Self {
        Self { generation: 0, device, awaiting: None, twin: None }
    }

    /// The grab of capture GENERATION, its pointer asked for.
    pub fn asking(generation: u64) -> Self {
        Self { generation, device: None, awaiting: Some(Vec::new()), twin: None }
    }

    /// DEVICE's raw motion DELTA, as the capture takes it: none for
    /// another pointer's, for the twin of the motion let through before,
    /// or while the grabbed pointer is not known yet; what waited, once
    /// the last motion that may wait has come.
    pub fn take(&mut self, device: Option<DeviceId>, delta: (f64, f64)) -> Option<(f64, f64)> {
        let Some(waiting) = &mut self.awaiting else { return self.filter(device, delta) };
        waiting.push((device, delta));
        if waiting.len() < AWAITED {
            return None;
        }
        self.answered(self.generation, None)
    }

    /// The X server named DEVICE as capture GENERATION's grabbed pointer,
    /// or none if it could not say: the motion that waited, as the capture
    /// takes it. Another capture's answer is nothing.
    pub fn answered(&mut self, generation: u64, device: Option<DeviceId>) -> Option<(f64, f64)> {
        if generation != self.generation {
            return None;
        }
        let waited = self.awaiting.take()?;
        self.device = device.or_else(|| waited.first().and_then(|&(device, _)| device));
        waited.into_iter()
            .filter_map(|(device, delta)| self.filter(device, delta))
            .reduce(|sum, (dx, dy)| (sum.0 + dx, sum.1 + dy))
    }

    fn filter(&mut self, device: Option<DeviceId>, delta: (f64, f64)) -> Option<(f64, f64)> {
        if self.device.is_none() {
            self.device = device;
        }
        if device != self.device {
            return None;
        }
        let bits = (delta.0.to_bits(), delta.1.to_bits());
        if self.twin.take() == Some(bits) {
            return None;
        }
        self.twin = Some(bits);
        Some(delta)
    }
}

/// Which pointer an X11 window's client grabs: the lookup.
type Lookup = Box<dyn Fn(u32) -> Option<DeviceId> + Send>;

/// The worker asking the X server which pointer a grab holds, started at
/// the first confining grab (never on Wayland). It takes one question at a
/// time; one asked while it is busy is not asked, and that capture's
/// motion goes as [`ConfinedMotion::take`] says once enough has waited.
pub(in crate::render_thread) struct ClientPointers {
    /// Until the worker starts.
    lookup: Option<Lookup>,
    worker: Option<Worker>,
}

/// The running worker: questions, an X11 window and the capture's
/// generation, and its answers, that generation and the grabbed pointer.
struct Worker {
    ask: SyncSender<(u32, u64)>,
    answers: Receiver<(u64, Option<DeviceId>)>,
}

impl Default for ClientPointers {
    fn default() -> Self {
        #[cfg(target_os = "linux")]
        return Self::with_lookup(super::client_pointer::of_window);
        #[cfg(not(target_os = "linux"))]
        Self::with_lookup(|_| None)
    }
}

impl std::fmt::Debug for ClientPointers {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ClientPointers").field("started", &self.worker.is_some()).finish_non_exhaustive()
    }
}

impl ClientPointers {
    /// Asking LOOKUP.
    pub fn with_lookup(lookup: impl Fn(u32) -> Option<DeviceId> + Send + 'static) -> Self {
        Self { lookup: Some(Box::new(lookup)), worker: None }
    }

    /// Ask which pointer X11 window WINDOW's client grabs, for capture
    /// GENERATION, never waiting; answers older than it are dropped.
    pub fn ask(&mut self, window: u32, generation: u64) {
        if self.worker.is_none()
            && let Some(lookup) = self.lookup.take()
        {
            let (ask, questions) = std::sync::mpsc::sync_channel::<(u32, u64)>(1);
            let (answer, answers) = std::sync::mpsc::channel();
            let worker = std::thread::Builder::new().name("romacs-x11-client-pointer".into()).spawn(move || {
                for (window, generation) in questions {
                    if answer.send((generation, lookup(window))).is_err() {
                        break;
                    }
                }
            });
            if worker.is_ok() {
                self.worker = Some(Worker { ask, answers });
            }
        }
        let Some(worker) = &self.worker else { return };
        while worker.answers.try_recv().is_ok() {}
        if let Err(TrySendError::Full(_) | TrySendError::Disconnected(_)) = worker.ask.try_send((window, generation)) {
            tracing::debug!("the grabbed pointer of capture {generation} is not asked: the worker is busy");
        }
    }

    /// An answer come, if any: the capture's generation and its pointer.
    pub fn answer(&self) -> Option<(u64, Option<DeviceId>)> {
        self.worker.as_ref()?.answers.try_recv().ok()
    }
}
