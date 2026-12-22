//! The launch screen's face and colours: the session's before a restart,
//! which hands them on as its successor starts before any theme is known,
//! else the bare VM's white on black.
use romacs_display_protocol::text_animation::LogoColours;
use romacs_layout_input::Face;
use romacs_vm::host::{LAUNCH_COLOURS, take_marker};

use super::screen::rgb;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Colours {
    background: [u8; 3],
    foreground: [u8; 3],
    mark: [u8; 3],
    word: [u8; 3],
}

/// The colour `#RRGGBB` in TEXT.
fn hex(text: &str) -> Option<[u8; 3]> {
    let digits = text.strip_prefix('#').filter(|digits| digits.len() == 6 && digits.bytes().all(|b| b.is_ascii_hexdigit()))?;
    u32::from_str_radix(digits, 16).ok().map(rgb)
}

impl Colours {
    /// Those a restart gave this process (`romacs-restart--launch-colours`,
    /// lisp/session/restart/warm-restart-launch.el).
    #[must_use]
    pub fn given() -> Option<Self> {
        take_marker(LAUNCH_COLOURS).and_then(|text| Self::read(text.to_str()?))
    }

    /// TEXT's four: background, foreground, the landing's mark and word.
    pub(super) fn read(text: &str) -> Option<Self> {
        let [background, foreground, mark, word] = text.split(' ').map(hex).collect::<Option<Vec<_>>>()?.try_into().ok()?;
        Some(Self { background, foreground, mark, word })
    }
}

/// How the screen is drawn.
pub struct Look {
    pub(super) face: Face,
    pub(super) logo: LogoColours,
    given: Option<Colours>,
}

impl Look {
    /// In the font FAMILY at SIZE pixels, and in the colours GIVEN, if any.
    #[must_use]
    pub fn new((family, size): (String, f32), given: Option<Colours>) -> Self {
        let mut face = screen_face(family, size);
        let mut logo = LogoColours::default();
        if let Some(Colours { background, foreground, mark, word }) = given {
            (face.background, face.foreground, logo.mark, logo.word) = (background, foreground, mark, word);
        }
        logo.ribbon = Some(logo.mark);
        Self { face, logo, given }
    }

    /// What the logo's own INK is drawn in.
    pub(super) fn ink(&self, ink: u32) -> [u8; 3] {
        match self.given {
            None => rgb(ink),
            Some(given) if ink == romacs_logo::WORDMARK_COLOUR => given.word,
            Some(given) => given.mark,
        }
    }
}

/// The bare VM's default face in FAMILY at SIZE pixels (white on black,
/// normal weight/slant/width, no decorations), constructed directly
/// without building a throwaway `Vm` before the world is adopted.
pub(super) fn screen_face(family: String, size: f32) -> Face {
    Face {
        foreground: [0xff, 0xff, 0xff],
        background: [0x00, 0x00, 0x00],
        family,
        pixel_size: size,
        weight: 400,
        italic: false,
        width: 5,
        decor: romacs_layout_input::Decor::default(),
    }
}
