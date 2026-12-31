//! Selection reads through the `ext-data-control-v1` protocol: text, offer
//! probes and images.  Each ends at its deadline, which smithay-clipboard's
//! text read, all it has, does not.
//!
//! Romacs has two `wl_data_device` objects on its single Wayland
//! connection: winit's (drag and drop) and smithay-clipboard's.  Wayland
//! lets a client create several devices, and wlroots sends the selection to
//! all of the focused client's devices.  Hyprland sends it only to the first
//! device the client created, which is winit's, so smithay-clipboard's device
//! never receives a selection offer and every read reports an empty
//! clipboard, even while Romacs has keyboard focus.
//!
//! A data-control device is not a `wl_data_device` and is not tied to
//! keyboard focus, so it observes the selection regardless of how the
//! compositor routes data-device offers.  Each read creates one short-lived
//! device, takes the selection the compositor sends on creation, transfers
//! it and destroys every object it was given.

use super::bounded_read::read_to_end_before;
use super::image::{ClipboardOffer, ImageRead, ImageRequest, Transfer};
use super::text_policy::{TextMime, TextRead};
use crate::wayland_guest::Guest;
use romacs_display_protocol::Selection;

use std::io::ErrorKind;
use std::os::fd::AsFd;
use std::sync::Mutex;
use std::time::Instant;

use wayland_backend::client::WaylandError;
use wayland_client::globals::{BindError, GlobalListContents, registry_queue_init};
use wayland_client::protocol::{wl_registry, wl_seat};
use wayland_client::{
    Connection, Dispatch, EventQueue, Proxy, QueueHandle, delegate_noop, event_created_child,
};
use wayland_protocols::ext::data_control::v1::client::{
    ext_data_control_device_v1, ext_data_control_manager_v1, ext_data_control_offer_v1,
};

#[derive(Default)]
struct ReaderState {
    /// Every offer introduced while the per-read device existed.
    offers: Vec<ext_data_control_offer_v1::ExtDataControlOfferV1>,
    clipboard: Option<ext_data_control_offer_v1::ExtDataControlOfferV1>,
    primary: Option<ext_data_control_offer_v1::ExtDataControlOfferV1>,
}

#[derive(Default)]
struct OfferMimes(Mutex<Vec<String>>);

impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for ReaderState {
    fn event(
        _: &mut Self,
        _: &wl_registry::WlRegistry,
        _: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

delegate_noop!(ReaderState: ignore wl_seat::WlSeat);
delegate_noop!(ReaderState: ignore ext_data_control_manager_v1::ExtDataControlManagerV1);

impl Dispatch<ext_data_control_device_v1::ExtDataControlDeviceV1, ()> for ReaderState {
    fn event(
        state: &mut Self,
        _: &ext_data_control_device_v1::ExtDataControlDeviceV1,
        event: ext_data_control_device_v1::Event,
        (): &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            ext_data_control_device_v1::Event::DataOffer { id } => state.offers.push(id),
            ext_data_control_device_v1::Event::Selection { id } => state.clipboard = id,
            ext_data_control_device_v1::Event::PrimarySelection { id } => state.primary = id,
            // `finished` leaves no selection, which reads as empty.
            _ => {}
        }
    }

    event_created_child!(ReaderState, ext_data_control_device_v1::ExtDataControlDeviceV1, [
        ext_data_control_device_v1::EVT_DATA_OFFER_OPCODE =>
            (ext_data_control_offer_v1::ExtDataControlOfferV1, OfferMimes::default()),
    ]);
}

impl Dispatch<ext_data_control_offer_v1::ExtDataControlOfferV1, OfferMimes> for ReaderState {
    fn event(
        _: &mut Self,
        _: &ext_data_control_offer_v1::ExtDataControlOfferV1,
        event: ext_data_control_offer_v1::Event,
        mimes: &OfferMimes,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let ext_data_control_offer_v1::Event::Offer { mime_type } = event {
            mimes
                .0
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .push(mime_type);
        }
    }
}

/// Data-control on a guest of the display, with a queue for STATE.
pub(super) struct Bound<State> {
    pub(super) queue: EventQueue<State>,
    pub(super) manager: ext_data_control_manager_v1::ExtDataControlManagerV1,
    pub(super) seat: wl_seat::WlSeat,
}

/// Bind data-control on GUEST's display, or `Ok(None)` when the compositor
/// does not offer it (or offers no seat).
pub(super) fn bind<State>(guest: &Guest) -> Result<Option<Bound<State>>, String>
where
    State: Dispatch<wl_registry::WlRegistry, GlobalListContents>
        + Dispatch<ext_data_control_manager_v1::ExtDataControlManagerV1, ()>
        + Dispatch<wl_seat::WlSeat, ()>
        + 'static,
{
    let (globals, queue) = registry_queue_init::<State>(guest.connection())
        .map_err(|err| format!("data-control registry: {err}"))?;
    let handle = queue.handle();
    let manager: ext_data_control_manager_v1::ExtDataControlManagerV1 =
        match globals.bind(&handle, 1..=1, ()) {
            Ok(manager) => manager,
            Err(BindError::NotPresent | BindError::UnsupportedVersion) => return Ok(None),
        };
    // Take the first advertised seat.  Desktop compositors expose one.
    let seat = globals.contents().with_list(|list| {
        list.iter()
            .find(|global| global.interface == wl_seat::WlSeat::interface().name)
            .map(|global| global.name)
    });
    let Some(seat) = seat else {
        manager.destroy();
        return Ok(None);
    };
    let seat = globals
        .registry()
        .bind::<wl_seat::WlSeat, _, _>(seat, 1, &handle, ());
    Ok(Some(Bound { queue, manager, seat }))
}

/// Write what CONNECTION has queued.
pub(super) fn flush(connection: &Connection) -> Result<(), String> {
    match connection.flush() {
        // A full socket sends the requests later, in their order.
        Ok(()) => Ok(()),
        Err(WaylandError::Io(err)) if err.kind() == ErrorKind::WouldBlock => Ok(()),
        Err(err) => Err(format!("data-control flush: {err}")),
    }
}

/// A private event queue on the shared display, bound to data-control.
pub(super) struct DataControlReader {
    guest: Guest,
    queue: EventQueue<ReaderState>,
    manager: ext_data_control_manager_v1::ExtDataControlManagerV1,
    seat: wl_seat::WlSeat,
}

impl DataControlReader {
    /// A reader on GUEST's display, or `Ok(None)` as for `bind`.
    pub(super) fn connect(guest: Guest) -> Result<Option<Self>, String> {
        Ok(bind(&guest)?.map(|Bound { queue, manager, seat }| Self { guest, queue, manager, seat }))
    }

    /// SELECTION as text, abandoned at DEADLINE,
    /// keeping "no owner" distinct from "an owner with no readable text type".
    pub(super) fn read_text(&mut self, selection: Selection, deadline: Instant) -> Result<TextRead, String> {
        self.with_selection(selection, |reader, selection| {
            let Some(offer) = selection else {
                return Ok(TextRead::NoSelection);
            };
            let offered = offer_mimes(offer);
            let Some((mime, name)) = TextMime::choose(&offered) else {
                return Ok(TextRead::TargetUnavailable);
            };
            let bytes = reader
                .transfer(offer, name, usize::MAX, deadline)?
                .ok_or("data-control text transfer exceeded memory")?;
            Ok(TextRead::Text(mime.decode(&bytes)))
        })
    }

    /// The MIME types the CLIPBOARD owner offers, legacy text targets named
    /// as MIME; empty without an owner.
    pub(super) fn offer(&mut self) -> Result<ClipboardOffer, String> {
        self.with_selection(Selection::Clipboard, |_, selection| {
            let mimes = selection.map(offer_mimes).unwrap_or_default();
            Ok(ClipboardOffer::from_targets(&mimes))
        })
    }

    /// REQUEST's image type from the CLIPBOARD owner, bounded by its limit
    /// and abandoned at DEADLINE.
    pub(super) fn read_image(
        &mut self,
        request: &ImageRequest,
        deadline: Instant,
    ) -> Result<ImageRead, String> {
        self.with_selection(Selection::Clipboard, |reader, selection| {
            let Some(offer) = selection else {
                return Ok(ImageRead::NotOffered);
            };
            request.read_offered(offer_mimes(offer), |mime| {
                let bytes = reader.transfer(offer, mime, request.limit(), deadline)?;
                Ok(bytes.map_or(Transfer::TooLarge, Transfer::Complete))
            })
        })
    }

    /// Run READ on the SELECTION a fresh per-read device receives, then
    /// destroy every object the compositor gave that device.
    fn with_selection<T>(
        &mut self,
        selection: Selection,
        read: impl FnOnce(
            &Self,
            Option<&ext_data_control_offer_v1::ExtDataControlOfferV1>,
        ) -> Result<T, String>,
    ) -> Result<T, String> {
        let mut state = ReaderState::default();
        let device = self
            .manager
            .get_data_device(&self.seat, &self.queue.handle(), ());
        // The compositor sends the current selection when the device binds.
        let result = self
            .queue
            .roundtrip(&mut state)
            .map_err(|err| format!("data-control roundtrip: {err}"))
            .and_then(|_| read(self, match selection {
                Selection::Clipboard => state.clipboard.as_ref(),
                Selection::Primary => state.primary.as_ref(),
            }));
        // Collect offers announced during the transfer so they are destroyed
        // too; anything still in flight is ignored once the device is gone.
        let _ = self.queue.dispatch_pending(&mut state);
        for offer in state.offers.drain(..) {
            offer.destroy();
        }
        device.destroy();
        let _ = self.guest.connection().flush();
        result
    }

    /// OFFER's bytes as MIME by DEADLINE, or `None` once they pass LIMIT.
    fn transfer(
        &self,
        offer: &ext_data_control_offer_v1::ExtDataControlOfferV1,
        mime: &str,
        limit: usize,
        deadline: Instant,
    ) -> Result<Option<Vec<u8>>, String> {
        let (mut reader, writer) =
            std::io::pipe().map_err(|err| format!("data-control pipe: {err}"))?;
        offer.receive(mime.to_owned(), writer.as_fd());
        // Only the selection owner may hold the write end, or EOF never comes.
        drop(writer);
        flush(self.guest.connection())?;
        read_to_end_before(&mut reader, deadline, limit)
    }
}

fn offer_mimes(offer: &ext_data_control_offer_v1::ExtDataControlOfferV1) -> Vec<String> {
    offer
        .data::<OfferMimes>()
        .map(|mimes| mimes.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone())
        .unwrap_or_default()
}

impl Drop for DataControlReader {
    fn drop(&mut self) {
        self.manager.destroy();
        let _ = self.guest.connection().flush();
    }
}
