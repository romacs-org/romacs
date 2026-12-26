//! Selection reads over the X11 core protocol: text, offer probes and images.
//!
//! arboard takes no deadline for text, decodes images to RGBA and never exposes
//! the owner's targets, so it only owns the selection and this reader reads.
//! It owns a private connection on the clipboard worker thread and makes one
//! input-only requestor window per operation, so an abandoned transfer (a
//! limit passed mid-INCR, a stalled owner) leaves nothing behind for the next.

use super::bounded_read::{BoundedBytes, readable_before};
use super::image::{ClipboardOffer, ImageRead, ImageRequest, Transfer};
use super::text_policy::{TextMime, TextRead};

use romacs_display_protocol::Selection;
use std::time::Instant;

use x11rb::connection::Connection;
use x11rb::protocol::Event;
use x11rb::protocol::xproto::{
    Atom, AtomEnum, ConnectionExt as _, CreateWindowAux, EventMask, Property, Window,
    WindowClass,
};
use x11rb::rust_connection::RustConnection;

/// The most one `GetProperty` reads, in 32-bit units.
const MAX_WORDS: u32 = u32::MAX / 4;

/// More text than an INCR announcement can name.
const TEXT_LIMIT: usize = u32::MAX as usize;

/// A read in progress: the SELECTION asked for and the WINDOW it comes to.
#[derive(Clone, Copy)]
struct Asked {
    selection: Atom,
    window: Window,
}

struct Atoms {
    clipboard: Atom,
    targets: Atom,
    incr: Atom,
    property: Atom,
}

pub(super) struct X11SelectionReader {
    connection: RustConnection,
    root: Window,
    atoms: Atoms,
}

impl X11SelectionReader {
    /// Connect to DISPLAY, or `$DISPLAY` for `None`.
    pub(super) fn connect(display: Option<&str>) -> Result<Self, String> {
        let (connection, screen) =
            RustConnection::connect(display).map_err(|err| format!("X11 clipboard connect: {err}"))?;
        let root = connection.setup().roots[screen].root;
        let intern = |name: &[u8]| -> Result<Atom, String> {
            Ok(connection
                .intern_atom(false, name)
                .map_err(x11_error)?
                .reply()
                .map_err(x11_error)?
                .atom)
        };
        let atoms = Atoms {
            clipboard: intern(b"CLIPBOARD")?,
            targets: intern(b"TARGETS")?,
            incr: intern(b"INCR")?,
            property: intern(b"ROMACS_CLIPBOARD")?,
        };
        Ok(Self {
            connection,
            root,
            atoms,
        })
    }

    /// The MIME types the CLIPBOARD owner offers by DEADLINE; empty without
    /// an owner.
    pub(super) fn offer(&self, deadline: Instant) -> Result<ClipboardOffer, String> {
        let names = self.with_requestor(Selection::Clipboard, |asked| self.target_names(asked, deadline))?;
        Ok(ClipboardOffer::from_targets(&names))
    }

    /// SELECTION's text from its owner, abandoned at DEADLINE.  An owner that
    /// names no targets is asked for text all the same.
    pub(super) fn read_text(&self, selection: Selection, deadline: Instant) -> Result<TextRead, String> {
        self.with_requestor(selection, |asked| {
            let names = self.target_names(asked, deadline)?;
            let text = |name| match self.transfer(asked, name, TEXT_LIMIT, deadline)? {
                Transfer::Complete(bytes) => Ok(Some(bytes)),
                Transfer::Refused => Ok(None),
                Transfer::TooLarge => Err("the selected text is too large to read over X11".to_owned()),
            };
            let unnamed = names.is_empty().then_some((TextMime::Utf8String, TextMime::Utf8String.as_str()));
            if let Some((mime, name)) = TextMime::choose(&names).or(unnamed)
                && let Some(bytes) = text(name)?
            {
                return Ok(TextRead::Text(mime.decode(&bytes)));
            }
            // The core protocol's own text type, Latin-1.
            if (names.is_empty() || names.iter().any(|name| name == "STRING"))
                && let Some(bytes) = text("STRING")?
            {
                return Ok(TextRead::Text(bytes.into_iter().map(char::from).collect()));
            }
            Ok(if names.is_empty() { TextRead::NoSelection } else { TextRead::TargetUnavailable })
        })
    }

    /// REQUEST's image type from the CLIPBOARD owner, bounded by its limit
    /// and abandoned at DEADLINE.
    pub(super) fn read_image(
        &self,
        request: &ImageRequest,
        deadline: Instant,
    ) -> Result<ImageRead, String> {
        self.with_requestor(Selection::Clipboard, |asked| {
            request.read_offered(self.target_names(asked, deadline)?, |name| {
                self.transfer(asked, name, request.limit(), deadline)
            })
        })
    }

    /// The owner's bytes for the target NAME, converted onto ASKED's window.
    fn transfer(
        &self,
        asked: Asked,
        name: &str,
        limit: usize,
        deadline: Instant,
    ) -> Result<Transfer, String> {
        let target = self
            .connection
            .intern_atom(false, name.as_bytes())
            .map_err(x11_error)?
            .reply()
            .map_err(x11_error)?
            .atom;
        if !self.convert(asked, target, deadline)? {
            return Ok(Transfer::Refused);
        }
        self.take_property(asked.window, limit, deadline)
    }

    /// Run OPERATION on SELECTION with a fresh requestor window, destroyed afterwards.
    fn with_requestor<T>(
        &self,
        selection: Selection,
        operation: impl FnOnce(Asked) -> Result<T, String>,
    ) -> Result<T, String> {
        let window = self.connection.generate_id().map_err(x11_error)?;
        self.connection
            .create_window(
                x11rb::COPY_DEPTH_FROM_PARENT,
                window,
                self.root,
                0,
                0,
                1,
                1,
                0,
                WindowClass::INPUT_ONLY,
                x11rb::COPY_FROM_PARENT,
                &CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE),
            )
            .map_err(x11_error)?;
        let selection = match selection {
            Selection::Clipboard => self.atoms.clipboard,
            Selection::Primary => AtomEnum::PRIMARY.into(),
        };
        let result = operation(Asked { selection, window });
        let _ = self.connection.destroy_window(window);
        let _ = self.connection.flush();
        result
    }

    /// The owner's target names; empty when there is no owner.
    fn target_names(&self, asked: Asked, deadline: Instant) -> Result<Vec<String>, String> {
        if !self.convert(asked, self.atoms.targets, deadline)? {
            return Ok(Vec::new());
        }
        let reply = self
            .connection
            .get_property(true, asked.window, self.atoms.property, AtomEnum::ATOM, 0, 4096)
            .map_err(x11_error)?
            .reply()
            .map_err(x11_error)?;
        let atoms: Vec<Atom> = reply.value32().map(Iterator::collect).unwrap_or_default();
        // Pipeline the name lookups: one round trip for all of them.
        let cookies = atoms
            .iter()
            .map(|atom| self.connection.get_atom_name(*atom).map_err(x11_error))
            .collect::<Result<Vec<_>, _>>()?;
        cookies
            .into_iter()
            .map(|cookie| {
                cookie
                    .reply()
                    .map(|reply| String::from_utf8_lossy(&reply.name).into_owned())
                    .map_err(x11_error)
            })
            .collect()
    }

    /// Ask the selection's owner to put TARGET on the window's property:
    /// whether it did (`false`: no owner, or it refused the target).
    fn convert(&self, Asked { selection, window }: Asked, target: Atom, deadline: Instant) -> Result<bool, String> {
        self.connection
            .convert_selection(
                window,
                selection,
                target,
                self.atoms.property,
                x11rb::CURRENT_TIME,
            )
            .map_err(x11_error)?;
        self.connection.flush().map_err(x11_error)?;
        let notify = self.wait_for(deadline, |event| match event {
            Event::SelectionNotify(notify)
                if notify.requestor == window && notify.selection == selection =>
            {
                Some(notify.property)
            }
            _ => None,
        })?;
        Ok(notify != x11rb::NONE)
    }

    /// The converted bytes on WINDOW's property, read whole or by INCR.
    fn take_property(
        &self,
        window: Window,
        limit: usize,
        deadline: Instant,
    ) -> Result<Transfer, String> {
        let words = limit_words(limit);
        let reply = self
            .connection
            .get_property(false, window, self.atoms.property, AtomEnum::ANY, 0, words)
            .map_err(x11_error)?
            .reply()
            .map_err(x11_error)?;
        if reply.type_ != self.atoms.incr {
            let _ = self.connection.delete_property(window, self.atoms.property);
            return Ok(if reply.bytes_after > 0 {
                Transfer::TooLarge
            } else {
                Transfer::Complete(reply.value)
            });
        }
        // INCR: the value is a lower bound on the size.  Deleting the
        // property asks for the first chunk; an empty chunk ends it.
        let announced = reply.value32().and_then(|mut size| size.next()).unwrap_or(0);
        if !usize::try_from(announced).is_ok_and(|size| size <= limit) {
            return Ok(Transfer::TooLarge);
        }
        let mut bytes = BoundedBytes::new(limit);
        self.connection
            .delete_property(window, self.atoms.property)
            .map_err(x11_error)?;
        loop {
            self.connection.flush().map_err(x11_error)?;
            self.wait_for(deadline, |event| match event {
                Event::PropertyNotify(notify)
                    if notify.window == window
                        && notify.atom == self.atoms.property
                        && notify.state == Property::NEW_VALUE =>
                {
                    Some(())
                }
                _ => None,
            })?;
            let chunk = self
                .connection
                .get_property(true, window, self.atoms.property, AtomEnum::ANY, 0, words)
                .map_err(x11_error)?
                .reply()
                .map_err(x11_error)?;
            if chunk.bytes_after > 0 || bytes.extend(&chunk.value).is_err() {
                return Ok(Transfer::TooLarge);
            }
            if chunk.value.is_empty() {
                return Ok(Transfer::Complete(bytes.into_bytes()));
            }
        }
    }

    /// The first event ACCEPT accepts, before DEADLINE.
    fn wait_for<T>(
        &self,
        deadline: Instant,
        mut accept: impl FnMut(&Event) -> Option<T>,
    ) -> Result<T, String> {
        loop {
            while let Some(event) = self.connection.poll_for_event().map_err(x11_error)? {
                if let Some(found) = accept(&event) {
                    return Ok(found);
                }
            }
            if !readable_before(self.connection.stream(), deadline)
                .map_err(|err| format!("X11 clipboard poll: {err}"))?
            {
                return Err("X11 clipboard owner did not answer in time".to_owned());
            }
        }
    }
}

/// `GetProperty`'s length, in 32-bit units, that reads one byte past LIMIT,
/// so `bytes_after` tells an oversized value apart from one that fits. The
/// server counts the bytes in 32 bits: more words than that would read none.
fn limit_words(limit: usize) -> u32 {
    u32::try_from(limit / 4 + 1).map_or(MAX_WORDS, |words| words.min(MAX_WORDS))
}

fn x11_error(err: impl std::fmt::Display) -> String {
    format!("X11 clipboard: {err}")
}

#[cfg(test)]
#[path = "tests/x11_selection_test.rs"]
mod tests;
