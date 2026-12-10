use super::*;

fn standalone_spleen_sfnt() -> Vec<u8> {
    let path = romacs_test_fonts::spleen_2_2_0().woff();
    let bytes = std::fs::read(&path).expect("read downloaded WOFF fixture");
    WebFont::decode_to_sfnt(&path.to_string_lossy(), 0, &bytes)
        .expect("decode fixture as standalone SFNT")
}

#[test]
fn a_webfont_source_decodes_to_a_standalone_face() {
    let path = romacs_test_fonts::spleen_2_2_0().woff();
    let source = read_outline_source(&path.to_string_lossy(), 0).expect("decode WOFF");
    assert_eq!(source.index, 0);
    assert_eq!(source.bytes.as_slice(), standalone_spleen_sfnt().as_slice());
}

#[test]
fn an_sfnt_source_is_its_own_bytes() {
    let bytes = Arc::new(standalone_spleen_sfnt());
    let source = outline_source("spleen.otf", Arc::clone(&bytes), 0).expect("SFNT source");
    assert!(Arc::ptr_eq(&source.bytes, &bytes), "an SFNT file is not copied");
    assert_eq!(source.index, 0);
}

#[test]
fn a_legacy_bitmap_source_belongs_to_freetype() {
    let bytes = Arc::new(b"STARTFONT 2.1\n".to_vec());
    assert_eq!(
        outline_source("font.bdf", bytes, 0).map(|source| source.index),
        Err(FontSourceError::Unsupported { format: LegacyBitmapFormat::Bdf })
    );
}

#[test]
fn native_table_serializer_builds_a_valid_checksummed_sfnt() {
    let source = standalone_spleen_sfnt();
    let provider = ReadScope::new(&source)
        .read::<FontData<'_>>()
        .expect("parse decoded fixture")
        .table_provider(0)
        .expect("fixture face");
    let tables = provider
        .table_tags()
        .expect("fixture table tags")
        .into_iter()
        .map(|tag| {
            let data = provider
                .table_data(tag)
                .expect("read fixture table")
                .expect("fixture table bytes")
                .into_owned();
            (tag, data)
        })
        .collect();

    let rebuilt =
        standalone_sfnt_from_tables(tables).expect("serialize native table payload");

    ttf_parser::Face::parse(&rebuilt, 0).expect("rebuilt font is a standalone face");
    assert_eq!(WebFont::checksum(&rebuilt), 0xB1B0_AFBA);
}

/// Font classification must not pay for a payload it does not need: the color
/// source layer asks about every face it is handed, and reading a whole font
/// to answer "no color tables" is most of a font cache's I/O.
#[test]
fn streamed_classification_reads_only_the_table_directory() {
    struct Counted {
        data: std::io::Cursor<Vec<u8>>,
        read: usize,
    }
    impl Read for Counted {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let count = self.data.read(buf)?;
            self.read += count;
            Ok(count)
        }
    }
    impl Seek for Counted {
        fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
            self.data.seek(pos)
        }
    }

    let mut bytes = vec![0u8; 8 * 1024 * 1024];
    bytes[..4].copy_from_slice(&TRUE_TYPE_TAG.to_be_bytes());
    bytes[4..6].copy_from_slice(&1u16.to_be_bytes());
    bytes[12..16].copy_from_slice(b"glyf");
    bytes[24..28].copy_from_slice(&100u32.to_be_bytes());

    let mut source = Counted {
        data: std::io::Cursor::new(bytes),
        read: 0,
    };
    let mut header = Vec::new();
    (&mut source).take(12).read_to_end(&mut header).unwrap();
    let classified = classify_sfnt_stream(&mut source, &header, 0).unwrap();
    let StreamedSfntSource::Sfnt(Some(sources)) = classified else {
        panic!("an SFNT face must classify as such");
    };
    assert!(sources.has_outline());
    assert!(
        sources.color_glyph_sources().next().is_none(),
        "an outline-only face carries no color source"
    );
    assert!(
        source.read <= 128,
        "classification read {} bytes of an 8 MiB font",
        source.read
    );
}

#[test]
fn streamed_classification_agrees_with_the_slice_classifier() {
    for path in [
        romacs_test_fonts::noto_color_emoji_2_051(),
        romacs_test_fonts::noto_color_emoji_colrv1(),
    ] {
        let bytes = std::fs::read(path).expect("read fixture");
        let slice = classify_sfnt_face(&bytes, 0).expect("fixture is an SFNT face");
        let mut source = std::io::Cursor::new(bytes);
        let mut header = Vec::new();
        (&mut source).take(12).read_to_end(&mut header).unwrap();
        let StreamedSfntSource::Sfnt(Some(streamed)) =
            classify_sfnt_stream(&mut source, &header, 0).unwrap()
        else {
            panic!("{} must classify as an SFNT face", path.display());
        };
        assert_eq!(
            streamed,
            slice,
            "streaming and slice classification disagree for {}",
            path.display()
        );
    }
}
