//! Surfaces as Lisp holds them (lisp/graphics/romacs-surface.el): freed
//! at once, and fed by other processes' pictures over a stream
//! (`surface-frames`, `doc/external-surfaces.org`). The display side owns
//! the streams (`romacs_display_runtime::paint_host::PaintSender`); Lisp
//! holds their ids and binds their producers to surfaces it allocates.
use super::{Fault, Leaf, Value};
use crate::prim::Out;

type R<T> = std::result::Result<T, Fault>;

/// VALUE as a stream or producer id: a natural number.
fn id(value: Value) -> R<u64> {
    value.integer_value().and_then(|n| u64::try_from(n).ok()).ok_or_else(|| Fault::Wrong("natnump", value))
}

/// N as a Lisp integer.
fn integer(n: u64) -> Out {
    i64::try_from(n).map_err(|error| Fault::Error(error.to_string())).and_then(|n| Value::integer(n).map_err(Fault::Error))
}

/// A connection to the local socket PATH, made without waiting: a peer
/// whose listen queue is full refuses it at once (`EAGAIN`) rather than
/// freezing the evaluator. The stream blocks from then on, for the
/// display's import thread.
fn connect(path: &std::path::Path) -> std::io::Result<std::os::unix::net::UnixStream> {
    let stream = std::os::unix::net::UnixStream::from(crate::host::connect_local_nonblocking(path)?);
    stream.set_nonblocking(false)?;
    Ok(stream)
}

impl Leaf<'_> {
    /// `romacs-surface-destroy` ID: free a live surface; a freed or unknown
    /// one is left alone, so a finalizer after an explicit destroy is safe.
    /// A producer bound to it is unbound as it goes. ID must be a fixnum.
    pub(crate) fn surface_destroy(&mut self, id: Value) -> Out {
        let n = id.integer_value().ok_or_else(|| Fault::Wrong("fixnump", id))?;
        let Ok(id) = u32::try_from(n) else { return Ok(Value::NIL) };
        let freed = self.vm.with_display(|display| {
            let freed = display.surfaces.remove(id);
            if freed { display.host.free_surface(id); }
            freed
        }).unwrap_or(false);
        if freed {
            // Its glyphs show their text from the next redisplay: every
            // window republishes, as after `force-window-update' nil.
            self.vm.display_state.free_realized_faces();
            return Ok(Value::TRUE);
        }
        Ok(Value::NIL)
    }

    /// `romacs-surface-connect-stream` PATH: connect to the local socket
    /// PATH and attach the connection to the display as a stream of
    /// pictures; its id.
    pub(crate) fn surface_connect_stream(&mut self, path: Value) -> Out {
        let file = self.string_text(path)?;
        if !self.vm.with_display(|display| display.open).unwrap_or(false) {
            return Err(Fault::Error("no display: surfaces need a GUI session".into()));
        }
        let stream = connect(std::path::Path::new(&file)).map_err(|error| Fault::Error(format!("{file}: {error}")))?;
        let attached = self.vm.with_display(|display| display.host.attach_surface_stream(stream));
        integer(attached.unwrap_or_else(|| Err("the display closed".into())).map_err(Fault::Error)?)
    }

    /// `romacs-surface-detach-stream` STREAM: t when STREAM was attached
    /// and is now detached, nil when it was not. A busy display signals,
    /// the stream still attached.
    pub(crate) fn surface_detach_stream(&mut self, stream: Value) -> Out {
        let stream = id(stream)?;
        let detached = self.vm.with_display(|display| display.host.detach_surface_stream(stream)).unwrap_or(Ok(false));
        Ok(if detached.map_err(Fault::Error)? { Value::TRUE } else { Value::NIL })
    }

    /// `romacs-surface-bind` STREAM PRODUCER: a fresh surface on the open
    /// display that PRODUCER's pictures on STREAM draw as, or nil with no
    /// display.
    pub(crate) fn surface_bind(&mut self, stream: Value, producer: Value) -> Out {
        let (stream, producer) = (id(stream)?, id(producer)?);
        let surface = self.vm.with_display(|display| -> R<Option<u32>> {
            if !display.open { return Ok(None) }
            let surface = display.surfaces.allocate();
            display.host.bind_external_surface(stream, producer, surface).map_err(Fault::Error)?;
            display.surfaces.insert(surface, 0);
            Ok(Some(surface))
        }).transpose()?.flatten();
        surface.map_or(Ok(Value::NIL), |surface| integer(u64::from(surface)))
    }

    /// `romacs-surface-unbind` STREAM PRODUCER: PRODUCER's pictures on
    /// STREAM are dropped from now on; its surface keeps the last. Nil.
    pub(crate) fn surface_unbind(&mut self, stream: Value, producer: Value) -> Out {
        let (stream, producer) = (id(stream)?, id(producer)?);
        self.vm.with_display(|display| display.host.unbind_external_surface(stream, producer));
        Ok(Value::NIL)
    }
}
