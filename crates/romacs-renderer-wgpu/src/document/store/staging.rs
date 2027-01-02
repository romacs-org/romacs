//! A hidden surface follows the live view's actual geometry, including the
//! part of the preceding page or gap that Lisp's page report rounds away.
use super::{Doc, DocumentEvent, DocumentFit, DocumentStore, Sizes, layout};
use romacs_display_protocol::document::DrawTicket;

#[derive(Clone, Copy, PartialEq)]
pub(super) struct Viewport {
    logical: (u32, u32),
    fit: DocumentFit,
    invert: bool,
    background: [f32; 3],
    anchor: layout::Anchor,
}

#[derive(Default)]
pub(super) enum Presentation {
    #[default]
    Live,
    Following {
        source: u32,
        revision: u32,
        target: Option<Viewport>,
        ticket: Option<DrawTicket>,
    },
    Publishing,
}

impl Presentation {
    pub(super) fn invalidate(&mut self) {
        if let Self::Following { ticket, .. } = self && let Some(sent) = ticket.take() {
            sent.invalidate();
        }
    }

    pub(super) fn staging(&self) -> bool {
        matches!(self, Self::Following { .. })
    }
}

impl Doc {
    fn viewport(&self) -> Option<Viewport> {
        if self.glide.is_some() || self.sizes_from != Sizes::Settled || self.target - self.top != 0.0 {
            return None;
        }
        Some(Viewport {
            logical: self.logical, fit: self.fit, invert: self.invert,
            background: self.background, anchor: self.column.anchor(self.top)?,
        })
    }

    fn follow(&mut self, view: Option<Viewport>) {
        let Presentation::Following { target, .. } = &mut self.presentation else { return };
        if *target == view { return; }
        *target = view;
        self.presentation.invalidate();
        let Some(view) = view else { return };
        self.sized &= self.logical == view.logical;
        self.logical = view.logical;
        self.fit = view.fit;
        self.invert = view.invert;
        self.background = view.background;
        self.relayout();
        self.jump(self.column.height_at(view.anchor));
    }

    pub(super) fn staged(&mut self) -> Option<DocumentEvent> {
        let place = self.place()?;
        let Presentation::Following { revision, target: Some(_), ticket, .. } = &mut self.presentation else { return None };
        if ticket.is_some() { return None; }
        let drawn = DrawTicket::default();
        *ticket = Some(drawn.clone());
        Some(DocumentEvent::Staged {
            revision: *revision, pages: u32::try_from(self.sizes.len()).ok()?, place, ticket: drawn,
        })
    }

    pub(super) fn failure(&mut self, id: u32, error: String, events: &mut Vec<(u32, DocumentEvent)>) {
        if self.presentation.staging() && !self.failed {
            self.presentation.invalidate();
            self.failed = true;
            events.push((id, DocumentEvent::Failed { error, password: false }));
        } else {
            tracing::warn!("document {id}: {error}");
        }
    }
}

impl DocumentStore {
    pub(super) fn follow_views(&mut self) {
        let targets: Vec<_> = self.docs.iter().filter_map(|(&id, doc)| {
            let Presentation::Following { source, .. } = doc.presentation else { return None };
            let view = self.docs.get(&source)?.viewport();
            Some((id, view))
        }).collect();
        for (id, view) in targets {
            if let Some(doc) = self.docs.get_mut(&id) {
                doc.follow(view);
            }
        }
    }

    /// Called only after a frame reached the platform.
    pub fn presented(&mut self, shows: impl Fn(u32) -> bool) {
        for (&id, doc) in &mut self.docs {
            if matches!(doc.presentation, Presentation::Publishing) && shows(id) {
                self.events.push((id, DocumentEvent::Presented));
                doc.presentation = Presentation::Live;
            }
        }
    }
}
