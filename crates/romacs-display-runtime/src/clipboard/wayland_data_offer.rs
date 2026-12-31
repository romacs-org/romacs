//! Romacs's own text on the clipboard and PRIMARY, through `ext-data-control-v1`.
//!
//! The request is written by the clipboard worker, on the connection its reads
//! use, so a read asked after a kill finds that kill. It needs no focus and no
//! input serial: the compositor drops a `wl_data_device` selection without
//! them and tells nobody, as after another program's copy.

use super::text_policy::TextMime;
use super::wayland_data_control::{Bound, bind};
use crate::wayland_guest::Guest;
use romacs_display_protocol::Selection;

use std::io::{ErrorKind, Write as _};
use std::sync::Arc;

use rustix::event::{PollFd, PollFlags, poll};
use wayland_backend::client::WaylandError;
use wayland_client::globals::GlobalListContents;
use wayland_client::protocol::{wl_registry, wl_seat};
use wayland_client::{Connection, Dispatch, DispatchError, EventQueue, QueueHandle, delegate_noop, event_created_child};
use wayland_protocols::ext::data_control::v1::client::{
    ext_data_control_device_v1, ext_data_control_manager_v1, ext_data_control_offer_v1, ext_data_control_source_v1,
};

/// The serving thread's dispatch state: each source carries its own text.
struct Serving;

delegate_noop!(Serving: ignore wl_seat::WlSeat);
delegate_noop!(Serving: ignore ext_data_control_manager_v1::ExtDataControlManagerV1);
delegate_noop!(Serving: ignore ext_data_control_offer_v1::ExtDataControlOfferV1);

impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for Serving {
    fn event(_: &mut Self, _: &wl_registry::WlRegistry, _: wl_registry::Event, _: &GlobalListContents, _: &Connection, _: &QueueHandle<Self>) {}
}

impl Dispatch<ext_data_control_device_v1::ExtDataControlDeviceV1, ()> for Serving {
    fn event(
        _: &mut Self,
        _: &ext_data_control_device_v1::ExtDataControlDeviceV1,
        event: ext_data_control_device_v1::Event,
        (): &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        // The device hears of every copy on the desktop. Reads have their own.
        if let ext_data_control_device_v1::Event::DataOffer { id } = event {
            id.destroy();
        }
    }

    event_created_child!(Serving, ext_data_control_device_v1::ExtDataControlDeviceV1, [
        ext_data_control_device_v1::EVT_DATA_OFFER_OPCODE => (ext_data_control_offer_v1::ExtDataControlOfferV1, ()),
    ]);
}

impl Dispatch<ext_data_control_source_v1::ExtDataControlSourceV1, Arc<str>> for Serving {
    fn event(
        _: &mut Self,
        source: &ext_data_control_source_v1::ExtDataControlSourceV1,
        event: ext_data_control_source_v1::Event,
        text: &Arc<str>,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            ext_data_control_source_v1::Event::Send { fd, .. } => send(fd.into(), text.clone()),
            ext_data_control_source_v1::Event::Cancelled => source.destroy(),
            _ => {}
        }
    }
}

/// Write TEXT to a program that pastes it, on a thread of its own: one that
/// stops reading holds up no other.
fn send(mut to: std::fs::File, text: Arc<str>) {
    let sent = std::thread::Builder::new().name("romacs-clipboard-send".to_owned())
        .spawn(move || if let Err(err) = to.write_all(text.as_bytes()) {
            tracing::debug!("a program stopped its paste: {err}");
        });
    if let Err(err) = sent {
        tracing::warn!("failed to start a clipboard transfer: {err}");
    }
}

/// Serve QUEUE's pastes until the display goes.
fn serve(mut queue: EventQueue<Serving>, connection: &Connection) {
    loop {
        match queue.blocking_dispatch(&mut Serving) {
            Ok(_) => {}
            // The whole display shares one socket, and a frame can fill it.
            Err(DispatchError::Backend(WaylandError::Io(err))) if err.kind() == ErrorKind::WouldBlock => {
                let _ = poll(&mut [PollFd::new(&connection.backend().poll_fd(), PollFlags::OUT)], None);
            }
            Err(err) => {
                tracing::warn!("the clipboard's text is served no more: {err}");
                return;
            }
        }
    }
}

/// Offers text as this session's selections, and serves it to who pastes.
pub(super) struct DataControlOwner {
    connection: Connection,
    handle: QueueHandle<Serving>,
    manager: ext_data_control_manager_v1::ExtDataControlManagerV1,
    device: ext_data_control_device_v1::ExtDataControlDeviceV1,
    clipboard: Option<ext_data_control_source_v1::ExtDataControlSourceV1>,
    primary: Option<ext_data_control_source_v1::ExtDataControlSourceV1>,
}

impl DataControlOwner {
    /// Bind data-control on GUEST's display and start serving, or `Ok(None)`
    /// as for `bind`.
    pub(super) fn connect(guest: &Guest) -> Result<Option<Self>, String> {
        let Some(Bound { queue, manager, seat }) = bind::<Serving>(guest)? else {
            return Ok(None);
        };
        let handle = queue.handle();
        let device = manager.get_data_device(&seat, &handle, ());
        std::thread::Builder::new().name("romacs-clipboard-owner".to_owned())
            .spawn({
                let connection = guest.connection().clone();
                move || serve(queue, &connection)
            })
            .map_err(|err| format!("failed to start the clipboard owner: {err}"))?;
        Ok(Some(Self { connection: guest.connection().clone(), handle, manager, device, clipboard: None, primary: None }))
    }

    /// Make TEXT the SELECTION, or leave it empty.
    pub(super) fn set_text(&mut self, selection: Selection, text: Option<&str>) -> Result<(), String> {
        let source = text.map(|text| {
            let source = self.manager.create_data_source(&self.handle, Arc::from(text));
            for mime in TextMime::OFFERED {
                source.offer(mime.as_str().to_owned());
            }
            source
        });
        let last = match selection {
            Selection::Clipboard => {
                self.device.set_selection(source.as_ref());
                std::mem::replace(&mut self.clipboard, source)
            }
            Selection::Primary => {
                self.device.set_primary_selection(source.as_ref());
                std::mem::replace(&mut self.primary, source)
            }
        };
        // A compositor without PRIMARY ignores the offer and never cancels it.
        if let Some(last) = last {
            last.destroy();
        }
        super::wayland_data_control::flush(&self.connection)
    }
}
