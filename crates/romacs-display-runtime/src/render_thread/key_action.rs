//! What a key press or release means: the keys it sends the evaluator, if
//! any. Sending them is `window_events`'s.
use super::RenderApp;
use super::input::{control_text_modifiers, key_kind};
use super::latin_letter::with_latin;
use crate::host_types::FrontendKey;
use romacs_display_protocol::modifier_policy::EventKind;
use winit::keyboard::Key;

/// What the platform says of a key that went down or up.
#[derive(Clone, Copy, Debug)]
pub(super) struct KeyChange<'a> {
    pub logical: &'a Key,
    pub text: Option<&'a str>,
    pub pressed: bool,
    /// The Latin letter of a key typed under another script (`latin_letter`).
    pub latin: Option<char>,
}

/// The modifiers held, as each kind of key carries them.
#[derive(Clone, Copy, Debug)]
pub(super) struct Held {
    pub ordinary: u32,
    pub function: u32,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum KeyAction<'a> {
    /// The input method is composing with it.
    Composing,
    /// A key for each character of its text ([`typed_keys`]), these
    /// modifiers held.
    Text(&'a str, u32),
    /// The key its text, one control character, was typed with.
    Control(FrontendKey, u32),
    /// The key itself. The layout key has Shift applied, with no command
    /// modifier folded in: the identity GNU reads for a command chord.
    Key(FrontendKey, u32),
    /// A modifier, a dead key, or one with no name here.
    Unknown,
}

/// What CHANGE means with the modifiers HELD, while its window's input
/// method is COMPOSING or not.
pub(super) fn key_action(change: KeyChange<'_>, held: Held, composing: bool) -> KeyAction<'_> {
    let KeyChange { logical, text, pressed, latin } = change;
    if composing { return KeyAction::Composing; }
    if let Some(text) = text.filter(|_| pressed && RenderApp::should_use_committed_text(logical)) {
        if let Some(key) = RenderApp::translate_control_text(text, logical) {
            return KeyAction::Control(with_latin(key, latin), control_text_modifiers(held.ordinary, cfg!(not(target_os = "macos"))));
        }
        if RenderApp::commits_text(text, held.ordinary) { return KeyAction::Text(text, held.ordinary); }
    }
    let Some(key) = RenderApp::translate_key_input(logical) else { return KeyAction::Unknown };
    KeyAction::Key(with_latin(key, latin), if key_kind(key) == EventKind::Function { held.function } else { held.ordinary })
}

/// The keys of committed TEXT, whose key has the LATIN letter if any.
pub(super) fn typed_keys(text: &str, latin: Option<char>) -> impl Iterator<Item = FrontendKey> {
    text.chars().filter(|c| !c.is_control()).map(move |c| with_latin(FrontendKey::Character(c), latin))
}

#[cfg(test)]
mod tests {
    use super::*;
    use romacs_display_protocol::TransportModifierBit::{Alt, Ctrl, Meta, Shift};
    use winit::keyboard::NamedKey;

    fn press<'a>(logical: &'a Key, text: Option<&'a str>) -> KeyChange<'a> {
        KeyChange { logical, text, pressed: true, latin: None }
    }

    fn holding(mask: u32) -> Held {
        Held { ordinary: mask, function: mask }
    }

    fn character(text: &str) -> Key {
        Key::Character(text.into())
    }

    #[test]
    fn a_press_is_its_text_its_control_character_or_the_key_itself() {
        use FrontendKey::{Character, Foreign, Keysym};
        let (shift, ctrl, meta, alt) = (Shift.mask(), Ctrl.mask(), Meta.mask(), Alt.mask());
        let (a, m, chi, back, dead) = (character("a"), character("m"), character("χ"), Key::Named(NamedKey::Backspace), Key::Dead(Some('´')));
        let cases = [
            (press(&a, Some("a")), 0, KeyAction::Text("a", 0)),
            (press(&a, Some("éa")), shift, KeyAction::Text("éa", shift)),
            // A command chord is the layout's key, whatever text came with it.
            (press(&a, Some("a")), meta, KeyAction::Key(Character('a'), meta)),
            (press(&a, Some("a")), alt, KeyAction::Key(Character('a'), alt)),
            (press(&a, None), ctrl, KeyAction::Key(Character('a'), ctrl)),
            // Named keys never go by their text: Backspace is no C-h.
            (press(&back, Some("\u{8}")), 0, KeyAction::Key(Keysym(0xff08), 0)),
            (press(&dead, None), 0, KeyAction::Unknown),
            (press(&Key::Named(NamedKey::Shift), None), shift, KeyAction::Unknown),
            // A release is the key alone.
            (KeyChange { pressed: false, ..press(&a, Some("a")) }, 0, KeyAction::Key(Character('a'), 0)),
            (KeyChange { latin: Some('x'), ..press(&chi, None) }, meta, KeyAction::Key(Foreign { typed: 'χ', latin: 'x' }, meta)),
        ];
        for (change, mask, action) in cases {
            assert_eq!(key_action(change, holding(mask), false), action, "{change:?} with {mask:#x}");
            assert_eq!(key_action(change, holding(mask), true), KeyAction::Composing);
        }
        // The text may come before the modifier that made it one, but on a
        // Mac what its Control key means is the policy's to say.
        let late = if cfg!(target_os = "macos") { 0 } else { ctrl };
        assert_eq!(key_action(press(&m, Some("\r")), holding(0), false), KeyAction::Control(Character('m'), late));
        assert_eq!(
            key_action(KeyChange { latin: Some('x'), ..press(&chi, Some("\u{18}")) }, holding(ctrl), false),
            KeyAction::Control(Foreign { typed: 'χ', latin: 'x' }, ctrl)
        );
    }

    #[test]
    fn a_function_key_carries_the_modifiers_of_its_own_kind() {
        let held = Held { ordinary: Meta.mask(), function: Alt.mask() };
        let (up, a) = (Key::Named(NamedKey::ArrowUp), character("a"));
        assert_eq!(key_action(press(&up, None), held, false), KeyAction::Key(FrontendKey::Keysym(0xff52), Alt.mask()));
        assert_eq!(key_action(press(&a, None), held, false), KeyAction::Key(FrontendKey::Character('a'), Meta.mask()));
    }
}
