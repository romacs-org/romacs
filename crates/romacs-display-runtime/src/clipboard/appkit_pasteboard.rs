//! General-pasteboard offer probes and image reads through `AppKit`.
//!
//! arboard answers text on macOS but converts images to RGBA, so offers and
//! raw image bytes come from `NSPasteboard` directly.  `NSPasteboard` is not
//! main-thread-only; the clipboard worker calls it on its own thread.
//!
//! macOS screenshots and many apps put only TIFF on the pasteboard.  A PNG
//! request is answered with the original PNG when one is offered, and else
//! with the TIFF converted to PNG here, at the native edge.

use super::image::{
    ClipboardOffer, ImageRead, ImageRequest, Transfer, appkit_type_for_mime, appkit_type_mime,
};

use objc2::rc::{Retained, autoreleasepool};
use objc2::runtime::AnyObject;
use objc2_app_kit::{
    NSBitmapImageFileType, NSBitmapImageRep, NSBitmapImageRepPropertyKey, NSPasteboard,
};
use objc2_foundation::{NSData, NSDictionary, NSString};

const PNG: &str = "image/png";
const TIFF: &str = "image/tiff";

/// The MIME types the general pasteboard offers that this reader maps.
/// `image/png` is listed when only TIFF is offered, since a PNG read
/// converts it.
pub(super) fn offer() -> ClipboardOffer {
    autoreleasepool(|_| offer_in_pool(&NSPasteboard::generalPasteboard()))
}

fn offer_in_pool(pasteboard: &NSPasteboard) -> ClipboardOffer {
    let names: Vec<String> = pasteboard
        .types()
        .map(|types| types.iter().map(|name| name.to_string()).collect())
        .unwrap_or_default();
    let mut offer = ClipboardOffer::from_names(names.iter().map(String::as_str), appkit_type_mime);
    if offer.mimes.iter().any(|mime| mime == TIFF) && !offer.mimes.iter().any(|mime| mime == PNG) {
        offer.mimes.push(PNG.to_owned());
    }
    offer
}

/// REQUEST's image type from the general pasteboard, bounded by its limit.
pub(super) fn read_image(request: &ImageRequest) -> ImageRead {
    autoreleasepool(|_| read_image_in_pool(&NSPasteboard::generalPasteboard(), request))
}

fn read_image_in_pool(pasteboard: &NSPasteboard, request: &ImageRequest) -> ImageRead {
    let transfer = match image_data(pasteboard, request.mime()) {
        // The pasteboard has already materialized DATA; checking its length
        // first only avoids a second copy of an oversized image.
        Some(data) if data.len() > request.limit() => Transfer::TooLarge,
        Some(data) => Transfer::Complete(data.to_vec()),
        None => Transfer::Refused,
    };
    request.answer(request.mime(), transfer)
}

/// PASTEBOARD's data for MIME, a PNG converted from TIFF when it holds none.
fn image_data(pasteboard: &NSPasteboard, mime: &str) -> Option<Retained<NSData>> {
    let uti = appkit_type_for_mime(mime)?;
    let data = pasteboard.dataForType(&NSString::from_str(uti));
    if data.is_some() || uti != "public.png" {
        return data;
    }
    let tiff = pasteboard.dataForType(&NSString::from_str("public.tiff"))?;
    tiff_to_png(&tiff)
}

/// TIFF re-encoded as PNG, or `None` when `AppKit` cannot decode it.
#[expect(unsafe_code, reason = "AppKit types the PNG encoder's properties as untyped objects")]
fn tiff_to_png(tiff: &NSData) -> Option<Retained<NSData>> {
    let image = NSBitmapImageRep::imageRepWithData(tiff)?;
    let properties = NSDictionary::<NSBitmapImageRepPropertyKey, AnyObject>::new();
    // UNSAFE(objc2 exposes only an unchecked encoder for this property dictionary)
    // SAFETY: an empty property dictionary holds no object of a wrong type.
    unsafe { image.representationUsingType_properties(NSBitmapImageFileType::PNG, &properties) }
}

#[cfg(test)]
#[path = "tests/appkit_pasteboard_test.rs"]
mod tests;
