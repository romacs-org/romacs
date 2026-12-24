//! The Latin letter of a key typed under a layout of another script: what a
//! shortcut falls back on, as `C-χ` on `C-x`. It is the key's US position.
//! The user's own Latin layout needs the keymap, which winit keeps to
//! itself: with a level-0 character of each layout group on its `KeyEvent`,
//! `us_character` would become the first Latin one and nothing after this
//! file would change.
use super::input::physical_key_code;
use crate::host_types::FrontendKey;
use winit::event::KeyEvent;
use winit::keyboard::{Key, PhysicalKey};

/// Whether the layout in use writes another script, as the last letter
/// typed told. An ASCII character on a letter's key means the letter only
/// then: Greek has `;` on Q, but so has Dvorak on Z.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct LayoutScript { foreign: bool }

impl LayoutScript {
    /// The Latin letter of the key EVENT presses. Several characters at
    /// once are a composition, no key's own.
    pub(super) fn latin_letter(&mut self, event: &KeyEvent) -> Option<char> {
        let (Key::Character(typed), Key::Character(plain)) = (&event.logical_key, &event.key_without_modifiers) else { return None };
        let mut typed = typed.chars();
        let first = typed.next().filter(|_| typed.next().is_none())?;
        self.latin(first, plain, event.physical_key)
    }

    /// The Latin letter of TYPED, on the key PHYSICAL whose own character
    /// is PLAIN. A composed or a third-level character, which is not the
    /// key's own, has none.
    fn latin(&mut self, typed: char, plain: &str, physical: PhysicalKey) -> Option<char> {
        let own = typed.to_uppercase().eq(plain.chars().flat_map(char::to_uppercase));
        if typed.is_alphabetic() {
            if !own { return None; }
            self.foreign = !latin_script(typed);
            if !self.foreign { return None; }
            return us_character(physical, !plain.chars().eq([typed]));
        }
        if !self.foreign || !typed.is_ascii_punctuation() { return None; }
        us_character(physical, !own).filter(char::is_ascii_alphabetic)
    }
}

/// KEY, a character, with its LATIN letter if it has one.
pub(super) fn with_latin(key: FrontendKey, latin: Option<char>) -> FrontendKey {
    match (key, latin) {
        (FrontendKey::Character(typed), Some(latin)) => FrontendKey::Foreign { typed, latin },
        _ => key,
    }
}

/// Whether C is of the blocks that hold Latin letters.
fn latin_script(c: char) -> bool {
    matches!(u32::from(c), 0..=0x2af | 0x1e00..=0x1eff | 0x2c60..=0x2c7f | 0xa720..=0xa7ff | 0xab30..=0xab6f | 0xfb00..=0xfb06 | 0xff21..=0xff5a)
}

/// The character of the key at PHYSICAL on a US keyboard, SHIFTED or not:
/// None for a key other scripts put no letter on.
fn us_character(physical: PhysicalKey, shifted: bool) -> Option<char> {
    let code = physical_key_code(physical)?;
    let pair = match code {
        "BracketLeft" => ['[', '{'],
        "BracketRight" => [']', '}'],
        "Semicolon" => [';', ':'],
        "Quote" => ['\'', '"'],
        "Backquote" => ['`', '~'],
        "Backslash" => ['\\', '|'],
        "Comma" => [',', '<'],
        "Period" => ['.', '>'],
        "Slash" => ['/', '?'],
        _ => {
            let letter = code.strip_prefix("Key")?.chars().next()?;
            [letter.to_ascii_lowercase(), letter]
        }
    };
    Some(pair[usize::from(shifted)])
}

#[cfg(test)]
mod tests {
    use super::*;
    use winit::keyboard::KeyCode;

    /// The keys that must carry nothing are the danger: a composed letter
    /// would run a command, and a Latin layout would change.
    #[test]
    fn only_a_foreign_layouts_own_letter_has_a_latin_one() {
        let mut script = LayoutScript::default();
        let mut latin = |typed, plain, code| script.latin(typed, plain, PhysicalKey::Code(code));
        // Dvorak: I is on G and `;' on Z.
        assert_eq!(latin('i', "i", KeyCode::KeyG), None);
        assert_eq!(latin(';', ";", KeyCode::KeyZ), None);
        // German ö, and the Greek π a Mac's Option+p types.
        assert_eq!(latin('ö', "ö", KeyCode::Semicolon), None);
        assert_eq!(latin('π', "p", KeyCode::KeyP), None);
        // Greek, its two sigmas on one key, then a composed ά.
        assert_eq!(latin('γ', "γ", KeyCode::KeyG), Some('g'));
        assert_eq!(latin('Γ', "γ", KeyCode::KeyG), Some('G'));
        assert_eq!(latin('Σ', "ς", KeyCode::KeyW), Some('W'));
        assert_eq!(latin('ά', "α", KeyCode::KeyA), None);
        // Greek's Q types `;' and `:'; its own punctuation stays.
        assert_eq!(latin(';', ";", KeyCode::KeyQ), Some('q'));
        assert_eq!(latin(':', ";", KeyCode::KeyQ), Some('Q'));
        assert_eq!(latin(',', ",", KeyCode::Comma), None);
        // Russian writes letters on the US punctuation keys.
        assert_eq!(latin('Б', "б", KeyCode::Comma), Some('<'));
        // Back to Dvorak: one Latin letter tells.
        assert_eq!(latin('a', "a", KeyCode::KeyA), None);
        assert_eq!(latin(';', ";", KeyCode::KeyZ), None);
    }
}
