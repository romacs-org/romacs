use super::*;

/// OBJ coordinates retain exact XYZ components, including IEEE equality of
/// signed zeros.
#[track_caller]
fn assert_xyz<T: Copy + PartialEq + std::fmt::Debug>(actual: [T; 3], expected: [T; 3]) {
    assert_eq!(actual, expected);
}

mod numbers;

const WIDE: ObjLimits = ObjLimits {
    max_vertices: 1000,
    max_triangles: 1000,
};

fn parse(text: &str) -> Result<ObjMesh, ObjError> {
    parse_obj(text.as_bytes(), WIDE)
}

#[test]
fn triangle_with_comments_and_ignored_records() {
    let mesh = parse(
        "# header\nmtllib x.mtl\no part\nv 0 0 0\nv 1 0 0 # trailing\nv 0 1 0 1.0\n\
         vt 0 0\nvn 0 0 1\ng grp\nusemtl m\ns 1\nf 1/1/1 2//1 3\n",
    )
    .unwrap();
    assert_xyz(mesh.vertices[1], [1.0, 0.0, 0.0]);
    assert_xyz(mesh.vertices[2], [0.0, 1.0, 0.0]); // extra w ignored
    assert_eq!(mesh.triangles, vec![[0, 1, 2]]);
}

#[test]
fn polygons_fan_in_file_order_and_number_faces_from_zero() {
    let mesh =
        parse("v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nv 0 2 0\nf 1 2 3 4 5\nf 3 4 5\n").unwrap();
    assert_eq!(
        mesh.triangles,
        vec![[0, 1, 2], [0, 2, 3], [0, 3, 4], [2, 3, 4]],
        "fan (p0,pi,pi+1), faces in file order"
    );
}

#[test]
fn negative_indices_are_relative_to_vertices_defined_so_far() {
    let mesh = parse("v 0 0 0\nv 1 0 0\nv 0 1 0\nf -3 -2 -1\nv 5 5 5\nf -4 -3 -1\n").unwrap();
    assert_eq!(mesh.triangles, vec![[0, 1, 2], [0, 1, 3]]);
}

#[test]
fn tabs_and_crlf_separate_words() {
    let mesh = parse("v\t0 0 0\r\nv 1\t0 0\r\nv 0 1 0\r\nf 1 2 3\r\n").unwrap();
    assert_eq!(mesh.triangles.len(), 1);
}

#[test]
fn strict_gnosis_number_syntax() {
    for good in ["1", "-1", "+1", "1.", ".5", "1.5e3", "1E-2", "-0.0"] {
        assert!(parse_number(good, 1).is_ok(), "{good}");
    }
    for bad in [
        "inf", "nan", "1e", "e5", ".", "1_0", "0x1", "1.5.2", "--1", "",
    ] {
        assert!(
            matches!(parse_number(bad, 1), Err(ObjError::BadNumber { .. })),
            "{bad}"
        );
    }
    assert_eq!(
        parse_number("1000001", 1),
        Err(ObjError::NumberOutOfBounds { line: 1 })
    );
    assert!(parse_number("1e6", 1).is_ok());
}

#[test]
fn each_error_names_its_line() {
    let cases: &[(&str, ObjError)] = &[
        ("v 0 0\n", ObjError::ShortVertex { line: 1 }),
        (
            "v 0 0 x\n",
            ObjError::BadNumber {
                line: 1,
                text: "x".into(),
            },
        ),
        ("v 0 0 0\nv 1 0 0\nf 1 2\n", ObjError::ShortFace { line: 3 }),
        (
            "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 +3\n",
            ObjError::BadIndex {
                line: 4,
                text: "+3".into(),
            },
        ),
        (
            "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 4\n",
            ObjError::IndexOutOfRange { line: 4 },
        ),
        (
            "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 0 1 2\n",
            ObjError::IndexOutOfRange { line: 4 },
        ),
        (
            "v 0 0 0\nv 1 0 0\nv 0 1 0\nf -4 1 2\n",
            ObjError::IndexOutOfRange { line: 4 },
        ),
        ("v 0 0 0\n", ObjError::NoTriangles),
    ];
    for (text, expected) in cases {
        assert_eq!(&parse(text).unwrap_err(), expected, "{text:?}");
    }
    assert_eq!(
        parse_obj(b"v 0 0 0\n\xff\n", WIDE).unwrap_err(),
        ObjError::NotUtf8 { line: 2 }
    );
}

#[test]
fn limits_fail_as_soon_as_exceeded() {
    let tight = ObjLimits {
        max_vertices: 3,
        max_triangles: 1,
    };
    assert_eq!(
        parse_obj(b"v 0 0 0\nv 1 0 0\nv 0 1 0\nv 1 1 0\nf 1 2 3\n", tight).unwrap_err(),
        ObjError::TooManyVertices { max: 3 }
    );
    let tight = ObjLimits {
        max_vertices: 10,
        max_triangles: 1,
    };
    assert_eq!(
        parse_obj(b"v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nf 1 2 3 4\n", tight).unwrap_err(),
        ObjError::TooManyTriangles { max: 1 },
        "a quad is two triangles"
    );
}

/// Gnosis and canvas-3d read an index by numeric value, so zero padding of
/// any length is valid; only the value decides the range.
#[test]
fn zero_padded_indices_resolve_by_value() {
    let mesh = parse(
        "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 0000000000000000001 00000000000000000000000002 -0000000000000000000001\n",
    )
    .unwrap();
    assert_eq!(mesh.triangles, vec![[0, 1, 2]]);
    for face in [
        "f 1 2 00000000000000000000000",
        "f 1 2 -0000000000000000000000",
        "f 1 2 99999999999999999999999999",
        "f 1 2 -99999999999999999999999999",
    ] {
        assert_eq!(
            parse(&format!("v 0 0 0\nv 1 0 0\nv 0 1 0\n{face}\n")).unwrap_err(),
            ObjError::IndexOutOfRange { line: 4 },
            "{face}"
        );
    }
}

/// A face is rejected once it alone exceeds the remaining triangle allowance,
/// before the rest of its references are collected.
#[test]
fn oversized_polygon_stops_at_the_triangle_allowance() {
    let tight = ObjLimits {
        max_vertices: 10,
        max_triangles: 2,
    };
    // The bad reference after the fifth vertex is never parsed: the polygon
    // already needs 3 triangles there.
    assert_eq!(
        parse_obj(
            b"v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nv 0 2 0\nf 1 2 3 4 5 x\n",
            tight
        )
        .unwrap_err(),
        ObjError::TooManyTriangles { max: 2 }
    );
}

// ----------------------------------------------------------------------
// Review MUST 2: cancellation reaches the parse, including long lines.

const TRIANGLE_HEAD: &[u8] = b"v 0 0 0\nv 1 0 0\nv 0 1 0\n";

/// One face line of `refs` references.
fn one_long_face(refs: usize) -> Vec<u8> {
    let mut body = TRIANGLE_HEAD.to_vec();
    body.extend_from_slice(b"f");
    for i in 0..refs {
        body.extend_from_slice([&b" 1"[..], b" 2", b" 3"][i % 3]);
    }
    body.push(b'\n');
    body
}

/// The incremental parser gives the same mesh whatever the chunking, and
/// polls inside one long line.
#[test]
fn the_incremental_parser_is_chunking_independent_and_polls_long_lines() {
    let text = b"# c\nv 0 0 0\nv 1 0 0 # x\r\nv 1 1 0\nv 0 1 0\nf 1 2 3 4\nf -4 -2 -1";
    let whole = parse_obj(text, WIDE).unwrap();
    for step in 1..text.len() {
        let mut parser = ObjParser::new(WIDE);
        for piece in text.chunks(step) {
            parser.feed(piece, &|| false).unwrap();
        }
        assert_eq!(parser.finish(&|| false).unwrap(), whole, "step {step}");
    }
    // Line numbers survive chunking.
    let mut parser = ObjParser::new(WIDE);
    parser.feed(b"v 0 0 0\nv 1 ", &|| false).unwrap();
    assert_eq!(
        parser.feed(b"0\n", &|| false).unwrap_err(),
        ObjError::ShortVertex { line: 2 }
    );
    // Invalid UTF-8 split across chunks is still found, with its line.
    let mut parser = ObjParser::new(WIDE);
    parser.feed(b"v 0 0 0\n# \xc3", &|| false).unwrap();
    assert_eq!(
        parser.feed(b"\xa9\n# \xff\n", &|| false).unwrap_err(),
        ObjError::NotUtf8 { line: 3 }
    );
    // One long face: polled within the line, stopping at the first `true`.
    let body = one_long_face(1_500_000);
    let calls = std::cell::Cell::new(0usize);
    let late = || {
        calls.set(calls.get() + 1);
        calls.get() >= 3
    };
    let limits = ObjLimits {
        max_vertices: 1000,
        max_triangles: 2_000_000,
    };
    assert_eq!(
        parse_obj_cancellable(&body, limits, &late).unwrap_err(),
        ObjError::Cancelled
    );
    assert_eq!(calls.get(), 3);
}

// ----------------------------------------------------------------------
// Round 3 (SOL-REVIEW-2 MUST 1, OPUS-REVIEW SHOULD 2): one huge token is
// processed in bounded, cancellable steps, an unfinished face line meets
// its reference allowance as it arrives, and errors quote a short prefix.

/// SOL-REVIEW-2 MUST 1: an unterminated face line fails at its reference
/// allowance as the references arrive, not once the whole line is in.
#[test]
fn an_unfinished_face_line_fails_at_its_reference_allowance() {
    let tight = ObjLimits {
        max_vertices: 10,
        max_triangles: 4,
    };
    let mut parser = ObjParser::new(tight);
    parser
        .feed(b"v 0 0 0\nv 1 0 0\nv 0 1 0\nf", &|| false)
        .unwrap();
    // Six references are four triangles: the seventh exceeds them.
    let mut outcome = Ok(());
    for _ in 0..1000 {
        outcome = parser.feed(b" 1 2 3", &|| false);
        if outcome.is_err() {
            break;
        }
    }
    assert_eq!(outcome, Err(ObjError::TooManyTriangles { max: 4 }));
}

/// OPUS-REVIEW SHOULD 2: an error quotes at most a short prefix of the
/// offending word, however long the word is.
#[test]
fn errors_quote_a_short_prefix_of_the_offending_word() {
    let long = "x".repeat(1 << 20);
    for (text, quoted) in [
        (format!("v 0 0 {long}\n"), "number"),
        (
            format!("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 {long}\n"),
            "index",
        ),
        (
            format!("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3{long}/7\n"),
            "index",
        ),
    ] {
        let error = parse(&text).unwrap_err();
        let shown = match &error {
            ObjError::BadNumber { text, .. } | ObjError::BadIndex { text, .. } => text.clone(),
            other => panic!("{quoted}: unexpected {other:?}"),
        };
        assert!(
            shown.len() <= 40 && shown.ends_with('…'),
            "{quoted}: quoted {} bytes",
            shown.len()
        );
        assert!(error.to_string().len() < 80, "{quoted}: {error}");
    }
    // A short word is quoted whole.
    assert_eq!(
        parse("v 0 0 0x1\n").unwrap_err(),
        ObjError::BadNumber {
            line: 1,
            text: "0x1".into()
        }
    );
    // A multi-byte character is never cut.
    let accented = format!("v 0 0 {}\n", "é".repeat(40));
    match parse(&accented).unwrap_err() {
        ObjError::BadNumber { text, .. } => {
            assert!(text.starts_with("éé") && text.ends_with('…'), "{text}");
        }
        other => panic!("unexpected {other:?}"),
    }
}

/// SOL-REVIEW-3 SHOULD 4: the public incremental parser polls once per
/// [`SCAN_WINDOW`] bytes whatever the feeds' sizes: uneven feeds (one byte
/// short of a window, then a whole window) inside one long comment, which
/// has no line or word checkpoint, still poll at every window boundary.
#[test]
fn the_incremental_parser_polls_every_window_for_uneven_feeds() {
    let polls = std::cell::Cell::new(0usize);
    let count = || {
        polls.set(polls.get() + 1);
        false
    };
    let mut parser = ObjParser::new(WIDE);
    parser.feed(b"#", &count).unwrap();
    let mut fed = 1usize;
    let filler = vec![b'x'; SCAN_WINDOW];
    for round in 0..8 {
        let len = if round % 2 == 0 {
            SCAN_WINDOW - 2
        } else {
            SCAN_WINDOW
        };
        parser.feed(&filler[..len], &count).unwrap();
        fed += len;
        assert_eq!(
            polls.get(),
            fed / SCAN_WINDOW,
            "polls after {fed} bytes in feeds of {len}"
        );
    }
}
