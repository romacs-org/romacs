use std::fmt::Write as _;
use super::*;

/// Parity with canvas-3d on a real Gnosis asset, when present on this host.
/// `ROMACS_MODEL_PARITY_OBJ` names an OBJ and `ROMACS_MODEL_PARITY_SUMMARY`
/// a file of "`vertices triangles f0a f0b f0c flast_a flast_b flast_c sha256`"
/// written by canvas-3d's `obj_geometry` for it, where sha256 covers every
/// vertex (little-endian f64) followed by every triangle (little-endian u32),
/// so all coordinates and the whole topology must match bit for bit.
/// `ROMACS_MODEL_REQUIRE_EVIDENCE=1` turns a missing input into a failure.
#[test]
fn parity_with_canvas_3d_on_real_asset() {
    let (Ok(obj), Ok(summary)) = (
        std::env::var("ROMACS_MODEL_PARITY_OBJ"),
        std::env::var("ROMACS_MODEL_PARITY_SUMMARY"),
    ) else {
        assert!(
            std::env::var_os("ROMACS_MODEL_REQUIRE_EVIDENCE").is_none(),
            "parity evidence required but ROMACS_MODEL_PARITY_* unset"
        );
        eprintln!("skipping: no parity asset");
        return;
    };
    let never = || false;
    let parsed = crate::model::read_obj_file(
        std::path::Path::new(&obj),
        None,
        remaining_limits(&[]),
        &never,
    )
    .unwrap();
    let summary = std::fs::read_to_string(summary).unwrap();
    let words: Vec<&str> = summary.split_whitespace().collect();
    assert_eq!(words.len(), 9, "summary fields");
    let numbers: Vec<usize> = words[..8].iter().map(|w| w.parse().unwrap()).collect();
    assert_eq!(parsed.vertices.len(), numbers[0]);
    assert_eq!(parsed.triangles.len(), numbers[1]);
    assert_eq!(
        parsed.triangles[0].map(|i| i as usize),
        [numbers[2], numbers[3], numbers[4]]
    );
    let last = parsed.triangles[parsed.triangles.len() - 1];
    assert_eq!(
        last.map(|i| i as usize),
        [numbers[5], numbers[6], numbers[7]]
    );
    let mut hasher = <sha2::Sha256 as sha2::Digest>::new();
    for v in &parsed.vertices {
        for c in v {
            sha2::Digest::update(&mut hasher, c.to_le_bytes());
        }
    }
    for t in &parsed.triangles {
        for i in t {
            sha2::Digest::update(&mut hasher, i.to_le_bytes());
        }
    }
    let mut digest = String::new();
    for byte in sha2::Digest::finalize(hasher) {
        write!(digest, "{byte:02x}").unwrap();
    }
    assert_eq!(
        digest, words[8],
        "every coordinate and triangle matches canvas-3d"
    );
    ModelScene::new(vec![parsed]).unwrap();
}
