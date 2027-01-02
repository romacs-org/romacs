//! What a parse reads of text the runtime cannot decode: the lexer goes on a
//! byte at a time inside such a character and crashes if told of no text.
use super::native::{Language, Parser, Source};
use super::{Reader, byte_position};
use crate::coordinates::ByteOffset;
use crate::text::FrozenText;
use std::sync::Arc;

#[test]
fn a_parse_reads_on_inside_raw_bytes_and_surrogates() {
    // Two raw bytes, a surrogate and a character past Unicode among Greek,
    // in a grammar without a scanner of its own.
    let bytes = b"[\"\xce\xb1\xc1\xbf\xc0\x80\", \xed\xa0\x80, \xf4\x90\x80\x80 \xc1\xa9]";
    let piece =
        romacs_store::TextPiece::from_internal(bytes.to_vec()).expect("text a buffer holds");
    let text = FrozenText::of(&romacs_store::Text::new(&piece));
    let json = romacs_grammars::BUNDLED.iter().find(|grammar| grammar.name == "json").expect("a bundled grammar");
    let wanted = Arc::new(());
    for end in (0..=bytes.len()).filter(|&end| text.store_text().chunks(0..end).is_ok()) {
        let reader = Reader::new(Some(&text), (1, byte_position(ByteOffset(end))));
        for at in 0..end {
            let read = reader.read(at);
            assert!(!read.as_ref().is_empty(), "nothing at {at} of {end}");
            assert!(bytes[at..end].starts_with(read.as_ref()), "other text at {at} of {end}");
        }
        assert!(reader.read(end).as_ref().is_empty(), "text past the end {end}");
        let mut parser = Parser::new();
        assert!(parser.set_language(&Language::from_function(json.language)));
        assert!(matches!(parser.parse(None, &reader, &Arc::downgrade(&wanted)), Ok(Some(_))), "no tree at {end}");
    }
}
