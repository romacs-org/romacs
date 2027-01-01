//! Document views on the render thread: the glue between the
//! renderer-independent [`DocumentStore`], the document engine
//! (crates/romacs-documents) that opens documents and renders pages on its
//! threads, the renderer that draws them, the frame loop and the input
//! channel. Nothing here waits on the engine: opens, pages and answers come
//! back through the store's channel and are taken at each loop wake. A scroll
//! is on the clock of each window showing it: its frames alone move it.

use std::path::PathBuf;
use std::sync::Arc;

use romacs_display_protocol::document::{DocumentChange, DocumentEvent, EditionHandle, PageRect};
use romacs_display_protocol::frame_time::EventTime;
use romacs_display_protocol::modifier_policy::EventKind;
use romacs_documents::{DocId, Engine, Priority, RenderJob, Target};
use romacs_renderer_wgpu::WgpuRenderer;
use romacs_renderer_wgpu::document::{DocumentGpuHost, Message, Opened, Opening, PageKey, PageSource, Pending, Picture};
use romacs_renderer_wgpu::document::store::MAX_PICTURE;

use super::RenderApp;

/// How often the loop looks for the engine's work while some is out.
const ENGINE_POLL: std::time::Duration = std::time::Duration::from_millis(8);

/// One open document as the store asks the engine for it. The lease keeps
/// the document open while a view holds this source; the last drop releases
/// it to the engine's idle list.
struct Source {
    engine: &'static Engine,
    edition: Arc<EditionHandle>,
}

impl Source {
    fn doc(&self) -> DocId {
        DocId(self.edition.doc)
    }
}

struct Job(romacs_documents::JobHandle);

impl Pending for Job {
    fn cancel(&self) {
        self.0.cancel();
    }
}

impl PageSource for Source {
    fn edition(&self) -> Option<Arc<EditionHandle>> {
        Some(self.edition.clone())
    }

    fn render(&self, key: PageKey, ahead: bool, done: Box<dyn FnOnce(Result<Picture, String>) + Send>) -> Box<dyn Pending> {
        let priority = if ahead { Priority::Ahead } else { Priority::Visible };
        let job = RenderJob { doc: self.doc(), page: key.page, width: key.width, rect: None, invert: key.invert, priority };
        Box::new(Job(self.engine.render_with_limit(job, Some(MAX_PICTURE), Box::new(move |pixels| {
            done(pixels.map(|p| Picture { width: p.width, height: p.height, rgba: p.rgba }).map_err(|e| e.to_string()));
        }))))
    }

    fn link_at(&self, page: u32, x: f32, y: f32) -> Option<DocumentEvent> {
        let links = self.engine.links(self.doc(), page).ok()?;
        let link = links.into_iter().find(|l| l.rect[0] <= x && x <= l.rect[2] && l.rect[1] <= y && y <= l.rect[3])?;
        Some(match link.target {
            Target::Page { page, y } => DocumentEvent::Link { page: Some(page), y, uri: None },
            Target::Uri(uri) => DocumentEvent::Link { page: None, y: None, uri: Some(uri) },
        })
    }

    fn select(&self, page: u32, from: (f32, f32), to: (f32, f32)) -> Result<(String, Vec<PageRect>), String> {
        let selection = self.engine.select(self.doc(), page, from, to).map_err(|e| e.to_string())?;
        Ok((selection.text, selection.rects))
    }

    fn page_sizes(&self) -> Result<Vec<(f32, f32)>, String> {
        Ok(self.engine.page_sizes(self.doc()).map_err(|e| e.to_string())?.as_ref().clone())
    }
}

/// Whether ERROR says the document needs a (better) password.
fn needs_password(error: &romacs_documents::Error) -> bool {
    matches!(error, romacs_documents::Error::NeedsPassword)
}

/// Open PATH with the engine: its source, page count and first page's
/// size, or why not. Every page's size is asked for later, by the store.
fn open(path: &std::path::Path, password: Option<&str>) -> Opened {
    let engine = Engine::global();
    let edition = engine.view(path, password).map_err(|e| (e.to_string(), needs_password(&e)))?;
    let (pages, first_page) = (edition.info().pages, edition.info().first_page);
    let edition = crate::host_types::document_edition(edition);
    Ok(Opening { source: Arc::new(Source { engine, edition }), pages, first_page })
}

/// RENDERER as the store's GPU, borrowed apart from the store.
fn host(renderer: &mut Option<WgpuRenderer>) -> Option<&mut dyn DocumentGpuHost> {
    renderer.as_mut().map(|renderer| renderer as &mut dyn DocumentGpuHost)
}

impl RenderApp {
    pub(super) fn note_documents_presented(&mut self, frame: u64) {
        if !self.documents.is_empty() && let Some(window) = self.frame_windows.get(frame) {
            self.documents.presented(|id| window.render.compositor.shows(id));
            self.flush_document_events();
        }
    }

    /// Send every pending document event to the evaluator, in order.
    pub(super) fn flush_document_events(&mut self) {
        for (id, event) in self.documents.take_events() {
            self.comms.send_input(crate::thread_comm::InputEvent::Document { id, event });
        }
    }

    pub(super) fn handle_document_create(&mut self, id: u32, path: PathBuf, password: Option<String>, logical: (u32, u32)) {
        self.documents.create(id, logical);
        let sender = self.documents.sender();
        std::thread::spawn(move || {
            let _ = sender.send(Message::Opened(id, open(&path, password.as_deref())));
        });
    }

    pub(super) fn handle_document_update(&mut self, id: u32, change: DocumentChange) {
        if let Some(retired) = self.documents.update(id, change) {
            self.handle_document_free(retired);
        }
    }

    pub(super) fn handle_document_free(&mut self, id: u32) {
        self.documents.free(id, host(&mut self.renderer));
    }

    /// The loop's part, at NOW: follow the device scale, take the engine's
    /// work and draw every view that changed and stands still. A view drawn is
    /// a surface written (`redraw_written_surfaces`).
    pub(super) fn serve_documents(&mut self, now: EventTime) {
        if self.documents.is_empty() {
            return;
        }
        self.documents.set_scale(self.frame_windows.max_scale());
        if let Some(host) = host(&mut self.renderer) {
            self.documents.serve(now.into_instant(), host);
        }
        self.flush_document_events();
    }

    /// The part of window FRAME's frame, before it composites: move the
    /// scrolls it shows to its time and draw every view that changed. It shows
    /// what it drew, so only the other windows showing that are asked.
    pub(super) fn draw_documents(&mut self, frame: u64) {
        if self.documents.is_empty() {
            return;
        }
        self.documents.set_scale(self.frame_windows.max_scale());
        if let (Some(renderer), Some(window)) = (self.renderer.as_mut(), self.frame_windows.get(frame)) {
            let now = renderer.frame_sample().frame_time().into_instant();
            self.documents.draw(now, |id| window.render.compositor.shows(id), renderer);
        }
        self.flush_document_events();
        self.redraw_written_surfaces(Some(frame));
    }

    /// When the loop next looks at the documents at the latest, after NOW:
    /// soon while the engine works, else to end a scroll no frame ends.
    pub(super) fn documents_deadline(&self, now: EventTime) -> Option<std::time::Instant> {
        let soon = now.plus(ENGINE_POLL).into_instant();
        if self.documents.busy() { Some(soon) } else { self.documents.overdue().map(|at| at.max(soon)) }
    }

    /// Serve the views a drain's commands made or changed, which came after
    /// the pass's `service_surfaces`, and redraw the windows showing them.
    pub(super) fn redraw_updated_documents(&mut self) {
        self.serve_documents(romacs_display_protocol::frame_time::observe_platform_now());
        self.redraw_written_surfaces(None);
    }
}

/// Logical pixels a wheel DELTA scrolls a view by (positive down), at
/// SCALE device pixels per logical one.
pub(super) fn wheel_pixels(delta: winit::event::MouseScrollDelta, scale: f64) -> f32 {
    match delta {
        winit::event::MouseScrollDelta::LineDelta(_, lines)
        | winit::event::MouseScrollDelta::ContinuousLineDelta(_, lines) => -lines * 3.0 * 40.0,
        #[expect(clippy::cast_possible_truncation, reason = "a wheel's pixels are small")]
        winit::event::MouseScrollDelta::PixelDelta(position) => -(position.y / scale.max(0.1)) as f32,
        _ => 0.0,
    }
}

impl RenderApp {
    /// The left button over a document view: a press starts a drag there,
    /// the release ends it, selecting the text it covered or following the
    /// link clicked. Lisp still gets the button afterwards.
    pub(super) fn route_document_button(&mut self, state: winit::event::ElementState, hit: Option<super::pointer_events::SurfaceHitAt>) {
        if self.documents.is_empty() {
            return;
        }
        let hit = hit.filter(|hit| hit.role == super::pointer_events::SurfaceRole::Document);
        match state {
            winit::event::ElementState::Pressed => {
                if let Some(hit) = hit.filter(|_| self.modifiers_for(EventKind::Mouse) == 0) {
                    self.documents.press(hit.id, (hit.u, hit.v));
                    self.document_press = Some(hit.id);
                }
            }
            winit::event::ElementState::Released => {
                if let Some(id) = self.document_press.take() {
                    self.documents.release(id);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests;
