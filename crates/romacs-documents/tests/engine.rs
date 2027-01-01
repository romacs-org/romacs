//! The engine against a small PDF written here: three pages of Helvetica
//! text, an outline, a `GoTo` and a URI link, and page labels.

use std::fmt::Write;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use romacs_documents::{
    DocId, Engine, Error, Heading, JobHandle, Pixels, Priority, RenderJob, Target,
};

const WAIT: Duration = Duration::from_secs(30);

/// Page 1's text: two lines of 24-point Helvetica at baselines 700 and 660.
const PAGE_ONE: &str = "BT /F1 24 Tf 72 700 Td (Hello World) Tj 0 -40 Td (Second line here) Tj ET";
const PAGE_TWO: &str = "BT /F1 24 Tf 72 700 Td (Target page) Tj ET";
/// Page 3's: a line, and a label turned a quarter, reading upwards.
const PAGE_THREE: &str =
    "BT /F1 12 Tf 20 300 Td (Small page) Tj ET BT /F1 10 Tf 0 1 -1 0 250 100 Tm (Deep palmar arch) Tj ET";

fn stream(body: &str) -> String {
    format!("<< /Length {} >>\nstream\n{body}\nendstream", body.len())
}

fn objects() -> Vec<String> {
    let page = |contents: u32, media: &str, extra: &str| {
        format!(
            "<< /Type /Page /Parent 2 0 R /MediaBox [{media}] \
             /Resources << /Font << /F1 6 0 R >> >> /Contents {contents} 0 R {extra}>>"
        )
    };
    vec![
        "<< /Type /Catalog /Pages 2 0 R /Outlines 9 0 R \
         /PageLabels << /Nums [0 << /S /r >> 1 << /S /D >>] >> >>"
            .into(),
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>".into(),
        page(7, "0 0 612 792", "/Annots [12 0 R 13 0 R] "),
        page(8, "0 0 612 792", ""),
        page(14, "0 0 300 400", ""),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".into(),
        stream(PAGE_ONE),
        stream(PAGE_TWO),
        "<< /Type /Outlines /First 10 0 R /Last 11 0 R /Count 2 >>".into(),
        "<< /Title (Chapter One) /Parent 9 0 R /Next 11 0 R /Dest [3 0 R /XYZ 0 792 0] \
         /First 15 0 R /Last 15 0 R /Count 1 >>"
            .into(),
        "<< /Title (Chapter Two) /Parent 9 0 R /Prev 10 0 R /Dest [5 0 R /Fit] >>".into(),
        "<< /Type /Annot /Subtype /Link /Rect [72 600 200 620] /Border [0 0 0] \
         /A << /S /GoTo /D [4 0 R /XYZ 0 700 0] >> >>"
            .into(),
        "<< /Type /Annot /Subtype /Link /Rect [72 560 200 580] /Border [0 0 0] \
         /A << /S /URI /URI (https://example.org/) >> >>"
            .into(),
        stream(PAGE_THREE),
        "<< /Title (Section A) /Parent 10 0 R /Dest [4 0 R /XYZ 0 700 0] >>".into(),
    ]
}

/// The objects as a PDF file, with the cross-reference table computed.
fn pdf_bytes() -> Vec<u8> {
    encode_pdf(&objects())
}

fn encode_pdf(objects: &[String]) -> Vec<u8> {
    let mut out = String::from("%PDF-1.4\n");
    let mut offsets = Vec::new();
    for (index, object) in objects.iter().enumerate() {
        offsets.push(out.len());
        let _ = write!(out, "{} 0 obj\n{object}\nendobj\n", index + 1);
    }
    let xref = out.len();
    let _ = write!(out, "xref\n0 {}\n0000000000 65535 f \n", offsets.len() + 1);
    for offset in &offsets {
        let _ = writeln!(out, "{offset:010} 00000 n ");
    }
    let _ = write!(
        out,
        "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
        offsets.len() + 1
    );
    out.into_bytes()
}

/// A fresh directory of this test's own, removed by nothing: the system's
/// temporary directory is cleared by the host.
fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "romacs-documents-{}-{name}",
        std::process::id()
    ));
    std::fs::create_dir_all(&dir).expect("scratch directory");
    dir
}

fn private_engine(workers: usize) -> Engine {
    Engine::with_cache(workers, Some(scratch("cache")))
}

fn fixture(name: &str) -> PathBuf {
    let path = scratch(name).join("fixture.pdf");
    std::fs::write(&path, pdf_bytes()).expect("write fixture");
    path
}

fn open(engine: &Engine, path: &Path) -> DocId {
    engine.open(path, None).expect("open fixture").id
}

fn render_now(engine: &Engine, job: RenderJob) -> Result<Pixels, Error> {
    let (sender, receiver) = channel();
    engine.render(job, Box::new(move |result| sender.send(result).expect("send")));
    receiver.recv_timeout(WAIT).expect("render calls back")
}

fn job(doc: DocId, page: u32, width: u32, priority: Priority) -> RenderJob {
    RenderJob {
        doc,
        page,
        width,
        rect: None,
        invert: false,
        priority,
    }
}

#[test]
fn open_reports_pages_and_reuses_the_id() {
    let engine = Engine::with_workers(2);
    let path = fixture("open");
    let info = engine.open(&path, None).expect("open");
    assert_eq!(info.pages, 3);
    assert_eq!(info.title, None);
    assert_eq!(engine.open(&path, None).expect("again").id, info.id);
}

#[test]
fn page_sizes_are_points_and_cached() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("sizes"));
    let sizes = engine.page_sizes(doc).expect("sizes");
    assert_eq!(*sizes, [(612.0, 792.0), (612.0, 792.0), (300.0, 400.0)]);
    assert!(Arc::ptr_eq(&sizes, &engine.page_sizes(doc).expect("cached")));
}

#[test]
fn labels_follow_the_page_label_tree() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("labels"));
    let expected = [Some("i".to_owned()), Some("1".to_owned()), Some("2".to_owned())];
    assert_eq!(engine.labels(doc).expect("labels"), expected);
    assert_eq!(engine.label(doc, 2).expect("label"), Some("1".to_owned()));
    assert!(matches!(
        engine.label(doc, 4),
        Err(Error::PageOutOfRange { page: 4, pages: 3 })
    ));
}

#[test]
fn text_and_words_come_in_reading_order() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("text"));
    let text = engine.text(doc, 1).expect("text");
    assert!(text.contains("Hello World"), "{text:?}");
    assert!(text.find("Hello") < text.find("Second"), "{text:?}");
    let words: Vec<_> = engine.words(doc, 1).expect("words");
    let texts: Vec<_> = words.iter().map(|word| word.text.as_str()).collect();
    assert_eq!(texts, ["Hello", "World", "Second", "line", "here"]);
    let hello = words[0].rect;
    assert!(hello[0] >= 71.0 && hello[0] < 74.0, "{hello:?}");
    assert!(hello[1] > 60.0 && hello[3] < 100.0, "top-left origin: {hello:?}");
}

/// Hand-built analogue of the Noto Serif IPA sample. A `ToUnicode` map
/// supplies the text, with ten-point letters and zero-advance marks.
/// The surrounding x's make a whole-word highlight fail.
fn grapheme_page(engine: &Engine, name: &str) -> DocId {
    let mut pdf = objects();
    pdf[5] = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 16 0 R \
              /FirstChar 65 /LastChar 76 /Widths [500 500 0 500 0 500 0 500 500 500 500 500] >>".into();
    pdf[6] = stream("BT /F1 20 Tf 50 700 Td (ABCADEABCAFGHAIJEKJLBCDEA) Tj ET");
    pdf.push(stream("begincmap
1 begincodespacerange <00> <FF> endcodespacerange
12 beginbfchar
<41> <0078> <42> <006E> <43> <0329> <44> <0071> <45> <0301> <46> <0074>
<47> <0361> <48> <0283> <49> <03BB> <4A> <03BF> <4B> <03B3> <4C> <03C2>
endbfchar
endcmap"));
    let path = scratch(name).join("marks.pdf");
    std::fs::write(&path, encode_pdf(&pdf)).expect("write fixture");
    let doc = open(engine, &path);
    assert_eq!(engine.text(doc, 1).expect("text").trim(), "xn̩xq́xn̩xt͡ʃxλο\u{301}γοςn̩q́x");
    doc
}

#[test]
fn dragging_either_way_copies_the_whole_grapheme() {
    let engine = Engine::with_workers(2);
    let doc = grapheme_page(&engine, "drag");
    let drag = |x: f32| {
        let a = (x + 1., 85.);
        let b = (x + 9., 85.);
        [engine.select(doc, 1, a, b), engine.select(doc, 1, b, a)]
            .map(|s| s.expect("select").text)
    };
    assert_eq!([drag(60.), drag(80.)], [["n̩", "n̩"], ["q́", "q́"]]);
}

fn hit_edges(name: &str, needles: &[&str]) -> Vec<Vec<(f32, f32)>> {
    let engine = Engine::with_workers(2);
    let doc = grapheme_page(&engine, name);
    needles.iter().map(|needle| {
        engine.search(doc, 1, needle).expect("search").iter().map(|hit| {
            assert_eq!(hit.len(), 1);
            let [left, top, right, bottom] = hit[0];
            assert!(top < bottom);
            (left, right)
        }).collect()
    }).collect()
}

#[test]
fn repeated_hits_cover_each_grapheme_without_its_neighbors() {
    let hits = hit_edges("repeated", &["n̩", "q́", "q", "X"]);
    assert_eq!(hits[0], [(60., 70.), (100., 110.), (200., 210.)]);
    assert_eq!(hits[1], [(80., 90.), (210., 220.)]);
    assert_eq!(hits[2], hits[1]);
    assert_eq!(hits[3], [(50., 60.), (70., 80.), (90., 100.), (110., 120.), (140., 150.), (220., 230.)]);
}

#[test]
fn tied_phone_hit_covers_both_phones() {
    let hits = hit_edges("tied", &["t͡ʃ", "ʃ", "tʃ"]);
    assert_eq!(hits[0], [(120., 140.)]);
    assert_eq!(hits[1], [(130., 140.)]);
    assert!(hits[2].is_empty());
}

#[test]
fn greek_hit_keeps_the_accent_and_matches_final_sigma() {
    let hits = hit_edges("greek", &["ΌΓΟΣ", "ο\u{301}γοσ", "ογος"]);
    assert_eq!(hits[0], [(160., 200.)]);
    assert_eq!(hits[1], hits[0]);
    assert!(hits[2].is_empty());
}

/// Hand-set reductions of the reviewer's IPA and RTL examples. The widths
/// and `ToUnicode` map give us ten-point letters and independently positioned
/// marks without embedding fonts or requiring a typesetter.
fn sample_pdf(body: &str, turn: bool) -> Vec<u8> {
    let mut pdf = objects();
    let rotation = if turn { 90 } else { 0 };
    pdf[2] = pdf[2].replace("/F1 6 0 R", "/F1 6 0 R /F2 17 0 R")
        .replace("/MediaBox", &format!("/Rotate {rotation} /MediaBox"));
    pdf[5] = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 16 0 R \
        /FirstChar 65 /LastChar 82 /Widths [500 0 500 0 500 500 500 0 500 0 500 500 500 0 500 0 500 500] >>".into();
    pdf[6] = stream(&format!("BT /F1 20 Tf 60 700 Td {body} ET"));
    pdf.push(stream("begincmap
1 begincodespacerange <00> <FF> endcodespacerange
18 beginbfchar
<41> <006E> <42> <0329> <43> <0071> <44> <0301> <45> <0254> <46> <00E9>
<47> <05D1> <48> <05B0> <49> <05E8> <4A> <05B5> <4B> <05D0> <4C> <05E9>
<4D> <0633> <4E> <0652> <4F> <0628> <50> <0650> <51> <0078> <52> <D800>
endbfchar
endcmap"));
    pdf.push(pdf[5].replace("Helvetica", "Times-Roman"));
    encode_pdf(&pdf)
}

fn sample_hits(name: &str, body: &str, turn: bool, needle: &str) -> Vec<Vec<romacs_documents::Rect>> {
    let path = scratch(name).join("sample.pdf");
    std::fs::write(&path, sample_pdf(body, turn)).expect("write fixture");
    let engine = Engine::with_workers(1);
    let doc = open(&engine, &path);
    engine.search(doc, 1, needle).expect("search")
}

fn search_sample(name: &str, body: &str, turn: bool, needle: &str) -> Vec<(f32, f32)> {
    sample_hits(name, body, turn, needle).iter().map(|hit| {
        assert_eq!(hit.len(), 1);
        let [x, y, right, bottom] = hit[0];
        assert!(x < right && y < bottom);
        if turn { (y, bottom) } else { (x, right) }
    }).collect()
}

#[test]
fn a_surrogate_keeps_its_slot_before_a_marked_hit() {
    // R maps to the unpaired surrogate D800, which has no Rust char.
    assert_eq!(search_sample("surrogate", "(QRQCDQ) Tj", false, "q́"), [(90., 100.)]);
}

#[test]
fn a_search_cluster_stops_before_a_mark_on_the_next_line() {
    let body = "(ABQ) Tj 0 -40 Td (DC) Tj";
    assert_eq!(search_sample("line-mark", body, false, "x"), [(70., 80.)]);
}

#[test]
fn letter_spacing_keeps_a_marked_word_in_one_box() {
    // Ten-point letters with two points of extra advance between clusters.
    let body = "(CD) Tj 12 0 Td (Q) Tj 12 0 Td (Q) Tj";
    for (name, turn) in [("spaced", false), ("spaced-turned", true)] {
        assert_eq!(search_sample(name, body, turn, "q́xx"), [(60., 94.)]);
    }
}

#[test]
fn a_marked_hit_skips_intervening_rtl_letters() {
    // Visual order q́בראש, reading order q́שארב.
    let hits = sample_hits("bidi", "(CDGIKL) Tj", false, "q́שא");
    assert_eq!(hits.len(), 1);
    let edges: Vec<_> = hits[0].iter().map(|r| (r[0], r[2])).collect();
    assert_eq!(edges, [(60., 70.), (90., 110.)]);
}

/// A change to `add_quad` that merges tags would corrupt the matched indices,
/// even on the first two ordinary letters. A font-size change separates
/// the third letter in the original result.
#[test]
fn tagged_search_preserves_native_splits_for_unmarked_hits() {
    let pdf = sample_pdf("(ABQQ) Tj /F2 8 Tf (Q) Tj", false);
    let path = scratch("native-split").join("sample.pdf");
    std::fs::write(&path, &pdf).expect("write fixture");
    let page = mupdf::Document::from_bytes(&pdf, "application/pdf").expect("pdf")
        .load_page(0).expect("page").to_text_page(mupdf::TextPageFlags::empty()).expect("text");
    let native: Vec<_> = page.search("xxx").expect("native search").into_iter()
        .map(|q| [q.ul.x, q.ul.y, q.lr.x, q.lr.y]).collect();
    assert_eq!(native.len(), 2);
    let engine = Engine::with_workers(1);
    let hits = engine.search(open(&engine, &path), 1, "xxx").expect("search");
    assert_eq!(hits, [native]);
}

#[test]
fn doubled_accents_include_the_first_letter() {
    assert_eq!(search_sample("double", "(EDED) Tj", false, "ɔ́ɔ́"), [(60., 80.)]);
}

#[test]
fn rotated_adjacent_clusters_keep_both_bases() {
    assert_eq!(search_sample("turned-q", "(CDCD) Tj", true, "q́q́"), [(60., 80.)]);
}

#[test]
fn a_plain_hit_and_a_longer_hit_can_end_at_the_same_n() {
    let body = "(ABA) Tj";
    assert_eq!(search_sample("plain-n", body, false, "n"), [(60., 70.), (70., 80.)]);
    assert_eq!(search_sample("long-n", body, false, "n̩n"), [(60., 80.)]);
}

#[test]
fn marks_in_a_smaller_font_still_cover_both_bases() {
    let body = "(A) Tj /F2 8 Tf (B) Tj /F1 20 Tf (A) Tj /F2 8 Tf (B) Tj";
    assert_eq!(search_sample("small", body, false, "n̩n̩"), [(60., 80.)]);
}

#[test]
fn a_decomposed_query_for_a_precomposed_letter_leaves_its_neighbor_alone() {
    assert_eq!(search_sample("decomp", "(EDF) Tj", false, "e\u{301}"), [(70., 80.)]);
}

#[test]
fn a_hebrew_letter_excludes_the_previous_vowel() {
    let body = "(G) Tj 0 0 Td (H) Tj -10 0 Td (I) Tj 0 0 Td (J) Tj -10 0 Td (K) Tj -10 0 Td (L) Tj";
    assert_eq!(search_sample("hebrew", body, false, "א"), [(40., 50.)]);
}

#[test]
fn arabic_sukun_belongs_to_the_letter_on_its_right() {
    let body = "(M) Tj 0 0 Td (N) Tj -10 0 Td (O) Tj 0 0 Td (P) Tj";
    assert_eq!(search_sample("arabic", body, false, "سْ"), [(60., 70.)]);
}

#[test]
fn an_isolated_mark_does_not_take_the_following_cluster() {
    assert_eq!(search_sample("adjacent", "(ABAB) Tj", false, "n̩"), [(60., 70.), (70., 80.)]);
}

#[test]
fn coincident_marks_identify_distinct_letters() {
    let body = "(ABC) Tj 10 0 Td (D) Tj";
    assert_eq!(search_sample("second-mark", body, false, "q́"), [(70., 80.)]);
    assert_eq!(search_sample("first-mark", body, false, "n̩"), [(60., 70.)]);
}

#[test]
fn search_ignores_case_and_boxes_each_hit() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("search"));
    let hits = engine.search(doc, 1, "WORLD").expect("search");
    assert_eq!(hits.len(), 1);
    let [x0, y0, x1, y1] = hits[0][0];
    assert!(x0 > 72.0 && x1 > x0 && y0 > 60.0 && y1 < 100.0, "{:?}", hits[0]);
    assert!(engine.search(doc, 1, "absent").expect("search").is_empty());
    assert!(engine.search(doc, 1, "").expect("search").is_empty());
}

#[test]
fn a_hit_across_lines_keeps_all_its_boxes() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("search-lines"));
    let hits = engine.search(doc, 1, "world second").expect("search");
    assert_eq!(hits.len(), 1, "{hits:?}");
    assert_eq!(hits[0].len(), 2, "one box per line: {hits:?}");
    assert!(hits[0][0][1] < hits[0][1][1]);
}

#[test]
fn words_are_boxed_and_join_into_lines() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("words"));
    let words = engine.words(doc, 1).expect("words");
    let texts: Vec<&str> = words.iter().map(|word| word.text.as_str()).collect();
    assert_eq!(texts, ["Hello", "World", "Second", "line", "here"]);
    let lines = romacs_documents::lines(&words);
    let texts: Vec<&str> = lines.iter().map(|line| line.text.as_str()).collect();
    assert_eq!(texts, ["Hello World", "Second line here"]);
    let first = romacs_documents::within(words, Some(lines[0].rect));
    assert_eq!(first.len(), 2, "a line's box holds its words");
}

#[test]
fn a_turned_label_stays_one_line() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("turned"));
    let words = engine.words(doc, 3).expect("words");
    let label: Vec<_> = words.iter().filter(|word| word.rect[0] > 200.0).collect();
    assert_eq!(label.len(), 3, "{words:?}");
    assert!(label.iter().all(|word| word.rect[3] - word.rect[1] > word.rect[2] - word.rect[0]), "{label:?}");
    let lines = romacs_documents::lines(&romacs_documents::within(words, Some([200.0, 0.0, 300.0, 400.0])));
    let texts: Vec<&str> = lines.iter().map(|line| line.text.as_str()).collect();
    assert_eq!(texts, ["Deep palmar arch"]);
}

#[test]
#[expect(clippy::float_cmp, reason = "the area is the rect asked for, copied")]
fn a_crop_renders_its_area_at_the_width_asked() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("crop"));
    let line = romacs_documents::lines(&engine.words(doc, 1).expect("words"))[0].rect;
    let mut crop = job(doc, 1, 1000, Priority::Visible);
    crop.rect = Some(line);
    let pixels = render_now(&engine, crop).expect("render");
    assert_eq!(pixels.width, 1000);
    assert_eq!(pixels.area, line);
    let aspect = f64::from((line[3] - line[1]) / (line[2] - line[0]));
    assert!((f64::from(pixels.height) / 1000.0 - aspect).abs() < 0.01, "{} for {line:?}", pixels.height);
    assert!(count(&pixels, |p| p[0] < 100) > 1000, "the line's ink fills the crop");
    // 60 points at 4000 pixels: the whole page at that scale would be some
    // 40000 pixels wide, yet the limit holds the image drawn, not the page.
    crop.width = 4000;
    crop.rect = Some([line[0], line[1], line[0] + 60.0, line[3]]);
    let (sender, receiver) = channel();
    let _ = engine.render_with_limit(crop, Some(8192), Box::new(move |result| sender.send(result).expect("send")));
    assert_eq!(receiver.recv_timeout(WAIT).expect("render calls back").expect("render").width, 4000);
    crop.rect = Some([700.0, 0.0, 800.0, 10.0]);
    assert_eq!(render_now(&engine, crop), Err(Error::EmptyRender));
}

#[test]
fn select_takes_the_text_between_two_points() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("select"));
    let selection = engine.select(doc, 1, (70.0, 85.0), (300.0, 125.0)).expect("select");
    assert!(selection.text.starts_with("Hello World"), "{:?}", selection.text);
    assert!(selection.text.contains("\nSecond"), "{:?}", selection.text);
    assert_eq!(selection.rects.len(), 2);
    assert!(selection.rects[0][1] < selection.rects[1][1]);
}

#[test]
#[expect(clippy::float_cmp, reason = "PDF integer coordinates are exact")]
fn links_lead_to_pages_and_uris() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("links"));
    let links = engine.links(doc, 1).expect("links");
    assert_eq!(links.len(), 2, "{links:?}");
    let goto = links.iter().find(|link| matches!(link.target, Target::Page { .. }));
    let goto = goto.expect("a GoTo link");
    assert_eq!(goto.target, Target::Page { page: 2, y: Some(92.0) });
    assert_eq!(goto.rect, [72.0, 172.0, 200.0, 192.0]);
    let uri = links.iter().find(|link| matches!(link.target, Target::Uri(_)));
    assert_eq!(
        uri.expect("a URI link").target,
        Target::Uri("https://example.org/".to_owned())
    );
    assert!(engine.links(doc, 2).expect("links").is_empty());
}

#[test]
fn the_outline_is_flattened_depth_first() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("outline"));
    let heading = |level, title: &str, page| Heading {
        level,
        title: title.to_owned(),
        page: Some(page),
    };
    assert_eq!(
        engine.outline(doc).expect("outline"),
        [
            heading(1, "Chapter One", 1),
            heading(2, "Section A", 2),
            heading(1, "Chapter Two", 3),
        ]
    );
}

fn pixel(pixels: &Pixels, x: u32, y: u32) -> [u8; 4] {
    let at = ((y * pixels.width + x) * 4) as usize;
    [pixels.rgba[at], pixels.rgba[at + 1], pixels.rgba[at + 2], pixels.rgba[at + 3]]
}

fn count(pixels: &Pixels, keep: impl Fn([u8; 4]) -> bool) -> usize {
    pixels
        .rgba
        .chunks_exact(4)
        .filter(|p| keep([p[0], p[1], p[2], p[3]]))
        .count()
}

#[test]
fn render_is_exactly_as_wide_as_asked_on_white() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("render"));
    let pixels = render_now(&engine, job(doc, 1, 306, Priority::Visible)).expect("render");
    assert_eq!((pixels.width, pixels.height), (306, 396));
    assert_eq!(pixels.rgba.len(), 306 * 396 * 4);
    assert_eq!(pixel(&pixels, 0, 0), [255, 255, 255, 255]);
    assert!(count(&pixels, |p| p[0] < 100) > 50, "dark text pixels");
    assert_eq!(count(&pixels, |p| p[3] != 255), 0, "opaque");
    let odd = render_now(&engine, job(doc, 3, 101, Priority::Visible)).expect("render");
    assert_eq!((odd.width, odd.height), (101, 135));
}

#[test]
fn bounded_prefetch_renders_the_loaded_page_within_the_texture_limit() {
    let engine = Engine::with_workers(1);
    let doc = open(&engine, &fixture("bounded"));
    let (sender, receiver) = channel();
    engine.render_with_limit(job(doc, 3, 128, Priority::Ahead), Some(64),
        Box::new(move |result| sender.send(result).expect("send")));
    let pixels = receiver.recv_timeout(WAIT).expect("callback").expect("render");
    assert_eq!((pixels.width, pixels.height), (48, 64));
    assert_eq!(pixels.rgba.len(), 48 * 64 * 4);
}

#[test]
fn invert_reverses_the_colours() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("invert"));
    let plain = render_now(&engine, job(doc, 1, 306, Priority::Visible)).expect("render");
    let mut inverted_job = job(doc, 1, 306, Priority::Visible);
    inverted_job.invert = true;
    let inverted = render_now(&engine, inverted_job).expect("render");
    assert_eq!(pixel(&inverted, 0, 0), [0, 0, 0, 255]);
    // Black text on white: each grey turns one grey, darker ones lighter.
    let mut turned = std::collections::BTreeMap::new();
    for (a, b) in plain.rgba.chunks_exact(4).zip(inverted.rgba.chunks_exact(4)) {
        assert!(a[0] == a[1] && a[1] == a[2] && b[0] == b[1] && b[1] == b[2] && b[3] == 255);
        assert_eq!(*turned.entry(a[0]).or_insert(b[0]), b[0]);
    }
    let order: Vec<u8> = turned.values().copied().collect();
    assert!(order.windows(2).all(|pair| pair[0] >= pair[1]), "{turned:?}");
    assert_eq!(turned.get(&255), Some(&0));
}

#[test]
fn bad_pages_and_widths_are_errors() {
    let engine = Engine::with_workers(2);
    let doc = open(&engine, &fixture("bad-pages"));
    let out_of_range = Error::PageOutOfRange { page: 4, pages: 3 };
    assert_eq!(engine.text(doc, 4), Err(out_of_range.clone()));
    assert!(engine.text(doc, 0).is_err());
    assert_eq!(render_now(&engine, job(doc, 4, 100, Priority::Visible)), Err(out_of_range));
    assert_eq!(render_now(&engine, job(doc, 1, 0, Priority::Visible)), Err(Error::EmptyRender));
    assert_eq!(engine.text(DocId(u64::MAX), 1), Err(Error::NotOpen(DocId(u64::MAX))));
}

#[test]
fn a_corrupt_or_missing_file_is_an_error() {
    let engine = Engine::with_workers(2);
    let dir = scratch("corrupt");
    let garbage = dir.join("garbage.pdf");
    std::fs::write(&garbage, b"%PDF-1.4\nthis is not a document\x00\xff").expect("write");
    assert!(engine.open(&garbage, None).is_err());
    let truncated = dir.join("truncated.pdf");
    std::fs::write(&truncated, &pdf_bytes()[..200]).expect("write");
    if let Ok(info) = engine.open(&truncated, None) {
        let _ = engine.text(info.id, 1);
        let _ = render_now(&engine, job(info.id, 1, 50, Priority::Visible));
    }
    assert!(engine.open(&dir.join("missing.pdf"), None).is_err());
}

#[test]
fn an_encrypted_file_needs_its_password() {
    let path = fixture("password");
    let locked = path.with_file_name("locked.pdf");
    let pdf = mupdf::pdf::PdfDocument::open(path.to_str().expect("utf-8")).expect("open");
    let mut options = mupdf::pdf::PdfWriteOptions::default();
    options
        .set_encryption(mupdf::pdf::Encryption::Aes128)
        .set_user_password("secret")
        .set_owner_password("owner");
    pdf.save_with_options(locked.to_str().expect("utf-8"), options).expect("save");
    let engine = private_engine(2);
    assert_eq!(engine.open(&locked, None), Err(Error::NeedsPassword));
    assert_eq!(engine.open(&locked, Some("wrong")), Err(Error::NeedsPassword));
    let view = engine.view(&locked, Some("secret")).unwrap();
    let (doc, copy) = (view.id(), view.file().to_path_buf());
    drop(view);
    assert!(matches!(engine.view(&locked, Some("wrong")), Err(Error::NeedsPassword)));
    let again = engine.view(&locked, Some("secret")).unwrap();
    assert_eq!((again.id(), again.file()), (doc, copy.as_path()));
    // Another worker opens its own handle with the same password.
    let texts: Vec<_> = (0..4).map(|_| engine.text(doc, 2)).collect();
    assert!(texts.iter().all(|text| text.as_ref().is_ok_and(|t| t.contains("Target"))));
}

/// One worker, held busy by a render whose callback waits for `release`.
struct Held {
    engine: Engine,
    doc: DocId,
    release: Sender<()>,
}

fn held(name: &str) -> Held {
    let engine = private_engine(1);
    let doc = open(&engine, &fixture(name));
    let (started, has_started) = channel();
    let (release, released): (Sender<()>, Receiver<()>) = channel();
    let gate = job(doc, 1, 10, Priority::Visible);
    engine.render(
        gate,
        Box::new(move |_| {
            started.send(()).expect("started");
            let _ = released.recv_timeout(WAIT);
        }),
    );
    has_started.recv_timeout(WAIT).expect("the gate runs");
    Held { engine, doc, release }
}

fn record(engine: &Engine, job: RenderJob, log: &Arc<Mutex<Vec<String>>>, name: &str) -> JobHandle {
    let log = Arc::clone(log);
    let name = name.to_owned();
    engine.render(job, Box::new(move |_| log.lock().expect("log").push(name)))
}

/// Queues a last Background job and waits for it: every job before it ran.
fn drain(engine: &Engine, doc: DocId) {
    let (sender, receiver) = channel();
    let last = job(doc, 1, 10, Priority::Background);
    engine.render(last, Box::new(move |_| sender.send(()).expect("drained")));
    receiver.recv_timeout(WAIT).expect("the queue drains");
}

#[test]
fn visible_jobs_overtake_queued_background_jobs() {
    let Held { engine, doc, release } = held("priority");
    let log = Arc::new(Mutex::new(Vec::new()));
    for name in ["bg0", "bg1"] {
        record(&engine, job(doc, 2, 10, Priority::Background), &log, name);
    }
    record(&engine, job(doc, 2, 10, Priority::Ahead), &log, "ahead");
    record(&engine, job(doc, 3, 10, Priority::Visible), &log, "visible");
    let cancelled = record(&engine, job(doc, 2, 10, Priority::Visible), &log, "cancelled");
    cancelled.cancel();
    release.send(()).expect("release");
    drain(&engine, doc);
    assert_eq!(*log.lock().expect("log"), ["visible", "ahead", "bg0", "bg1"]);
}

#[test]
fn close_drops_pending_jobs_and_forgets_the_document() {
    let Held { engine, doc, release } = held("close");
    let log = Arc::new(Mutex::new(Vec::new()));
    record(&engine, job(doc, 1, 10, Priority::Background), &log, "never");
    engine.close(doc);
    release.send(()).expect("release");
    let other = open(&engine, &fixture("close-other"));
    drain(&engine, other);
    assert!(log.lock().expect("log").is_empty());
    assert_eq!(engine.text(doc, 1), Err(Error::NotOpen(doc)));
    assert_eq!(engine.page_sizes(doc).map(drop), Err(Error::NotOpen(doc)));
}

#[test]
fn the_global_engine_renders_pages() {
    let engine = Engine::global();
    let doc = open(engine, &fixture("global"));
    let receivers: Vec<_> = (1..=3)
        .map(|page| {
            let (sender, receiver) = channel();
            engine.render(
                job(doc, page, 120, Priority::Ahead),
                Box::new(move |result| sender.send(result.map(|p| p.height)).expect("send")),
            );
            receiver
        })
        .collect();
    let heights: Vec<_> = receivers
        .iter()
        .map(|receiver| receiver.recv_timeout(WAIT).expect("callback").expect("render"))
        .collect();
    assert_eq!(heights, [155, 155, 160]);
    engine.close(doc);
}

/// Leases and drops a document of its own `count` times over.
fn churn(engine: &Engine, name: &str, count: usize) -> DocId {
    let mut last = None;
    for index in 0..count {
        let lease = engine.lease(&fixture(&format!("{name}-{index}")), None).expect("lease");
        last = Some(lease.info().id);
    }
    last.expect("at least one lease")
}

#[test]
fn a_released_lease_stays_warm_until_many_others_follow_it() {
    let engine = Engine::with_workers(1);
    let path = fixture("lease-warm");
    let first = engine.lease(&path, None).expect("lease").info().id;
    let again = engine.lease(&path, None).expect("lease again");
    assert_eq!(again.info().id, first);
    assert_eq!(again.info().pages, 3);
    drop(again);
    let latest = churn(&engine, "lease-churn", 20);
    engine.text(latest, 1).unwrap(); // the one worker reaps before it answers
    assert_eq!(engine.text(first, 1), Err(Error::NotOpen(first)));
    assert!(engine.text(latest, 1).expect("the latest stays open").contains("Hello"));
    let reopened = engine.lease(&path, None).expect("lease after eviction");
    assert_ne!(reopened.info().id, first);
}

#[test]
fn a_held_lease_and_a_viewer_open_outlive_any_number_of_released_ones() {
    let engine = Engine::with_workers(2);
    let path = fixture("lease-viewed");
    let viewed = engine.open(&path, None).expect("open").id;
    let held = engine.lease(&fixture("lease-held"), None).expect("lease");
    let asked = engine.lease(&path, None).expect("lease the viewed one");
    assert_eq!(asked.info().id, viewed);
    drop(asked);
    churn(&engine, "lease-pressure", 20);
    assert!(engine.text(viewed, 1).expect("viewed stays open").contains("Hello"));
    assert!(engine.text(held.info().id, 1).expect("held stays open").contains("Hello"));
}

#[test]
fn replacing_a_warm_source_with_equal_size_and_mtime_reads_the_new_inode() {
    let engine = Engine::with_workers(1);
    let path = fixture("lease-replaced");
    let read = || {
        let lease = engine.lease(&path, None).expect("lease");
        engine.text(lease.info().id, 1).expect("text")
    };
    assert!(read().contains("Hello World"));
    let other = path.with_extension("new");
    let bytes = String::from_utf8(pdf_bytes()).expect("fixture");
    std::fs::write(&other, bytes.replace("Hello World", "Later World")).expect("rewrite");
    let time = path.metadata().unwrap().modified().unwrap();
    std::fs::File::open(&other).unwrap().set_modified(time).unwrap();
    std::fs::rename(other, &path).expect("replace");
    assert!(read().contains("Later World"));
}

#[test]
fn a_file_rewritten_in_place_leases_afresh() {
    let engine = Engine::with_workers(1);
    let path = fixture("lease-rewritten");
    let before = engine.lease(&path, None).expect("lease").info().id;
    let mut bytes = pdf_bytes();
    bytes.extend_from_slice(b"% rewritten\n");
    std::fs::write(&path, bytes).expect("rewrite");
    assert_ne!(engine.lease(&path, None).expect("lease again").info().id, before);
}

#[test]
fn search_pages_answers_each_page_and_a_cancel_withdraws_the_rest() {
    let Held { engine, doc, release } = held("search-pages");
    let (sender, receiver) = channel();
    let cancelled = engine.search_pages(doc, &[1, 2, 3], "world", move |page, _| {
        sender.send(page).expect("send");
    });
    cancelled.cancel();
    let (sender, found) = channel();
    engine.search_pages(doc, &[1, 2, 3], "world", move |page, hits| {
        sender.send((page, hits.expect("search").len())).expect("send");
    });
    release.send(()).expect("release");
    let mut pages: Vec<_> = (0..3).map(|_| found.recv_timeout(WAIT).expect("a page")).collect();
    pages.sort_unstable();
    assert_eq!(pages, [(1, 1), (2, 0), (3, 0)]);
    drain(&engine, doc);
    assert!(receiver.try_recv().is_err());
}

#[test]
fn snapshot_refuses_partial_and_repaired_pdfs() {
    let path = fixture("incomplete");
    let engine = private_engine(1);
    let bytes = pdf_bytes();
    let trailer = bytes.windows(9).position(|w| w == b"startxref").unwrap();
    for cut in [bytes.len() / 2, trailer] {
        std::fs::write(&path, &bytes[..cut]).unwrap();
        assert!(engine.snapshot(&path, None).is_err(), "accepted {cut} bytes");
    }
}

#[test]
fn leaving_removes_every_copy_and_allows_no_later_one() {
    let path = fixture("snapshot-leaving");
    let engine = private_engine(1);
    let held = engine.snapshot(&path, None).unwrap();
    let session = held.file().parent().unwrap().to_path_buf();
    // A worker still copying has made its file, and no reader knows it.
    let mut writer = std::fs::File::create(session.join("copy-Half01.pdf")).unwrap();
    std::io::Write::write_all(&mut writer, b"%PDF-1.7").unwrap();
    engine.shutdown();
    std::io::Write::write_all(&mut writer, b"still running").unwrap();
    assert!(!session.exists());
    assert!(engine.snapshot(&path, None).is_err());
    assert_eq!(engine.text(held.id(), 1), Err(Error::NotOpen(held.id())));
}

#[test]
fn a_cache_cleared_under_the_session_costs_no_later_open_or_reload() {
    let path = fixture("snapshot-cleared");
    let engine = private_engine(1);
    drop(engine.view(&path, None).unwrap());
    let copy = engine.snapshot(&path, None).unwrap();
    std::fs::remove_dir_all(copy.file().parent().unwrap()).unwrap();
    let view = engine.view(&path, None).unwrap();
    assert!(engine.text(view.id(), 1).unwrap().contains("Hello World"));
    assert!(engine.snapshot(&path, None).unwrap().file().exists());
}

#[test]
fn reopening_finds_the_same_edition_warm_and_never_another() {
    let path = fixture("view-again");
    let engine = private_engine(1);
    let read = || {
        let view = engine.view(&path, None).unwrap();
        (view.id(), engine.text(view.id(), 1).unwrap())
    };
    let (first, text) = read();
    assert!(text.contains("Hello World"));
    assert_eq!(read().0, first);
    let later = String::from_utf8(pdf_bytes()).unwrap().replace("Hello World", "Later World");
    let time = path.metadata().unwrap().modified().unwrap();
    std::fs::write(&path, &later).unwrap();
    std::fs::File::options().write(true).open(&path).unwrap().set_modified(time).unwrap();
    assert!(read().1.contains("Later World"));
    replace(&path, &pdf_bytes());
    assert!(read().1.contains("Hello World"));
}

/// Put `bytes` in the place of `path`, as an atomic save does.
fn replace(path: &Path, bytes: &[u8]) {
    let other = path.with_extension("new");
    std::fs::write(&other, bytes).unwrap();
    std::fs::rename(other, path).unwrap();
}

/// A PDF on a file system that cannot clone into the cache.
fn unclonable() -> (tempfile::TempDir, PathBuf, Engine) {
    let dir = if cfg!(target_os = "linux") {
        tempfile::tempdir_in("/dev/shm").unwrap()
    } else {
        tempfile::tempdir().unwrap()
    };
    let path = dir.path().join("book.pdf");
    std::fs::write(&path, pdf_bytes()).unwrap();
    // Force the same fallback on APFS by giving it a non-directory.
    let engine = if cfg!(target_os = "linux") {
        private_engine(1)
    } else {
        Engine::with_cache(1, Some(path.clone()))
    };
    (dir, path, engine)
}

#[test]
fn an_id_never_answers_from_another_edition() {
    let (_dir, path, engine) = unclonable();
    let view = engine.view(&path, None).unwrap();
    let identity = view.identity().to_owned();
    // No worker has opened its own handle yet: it would open the later file.
    let later = String::from_utf8(pdf_bytes()).unwrap().replace("Hello World", "Later World");
    replace(&path, later.as_bytes());
    assert_eq!(engine.text(view.id(), 1), Err(Error::Changed));
    assert_eq!(render_now(&engine, job(view.id(), 1, 60, Priority::Visible)), Err(Error::Changed));
    assert_eq!(view.identity(), identity);
    let next = engine.view(&path, None).unwrap();
    assert_ne!((next.id(), next.identity()), (view.id(), view.identity()));
    assert!(engine.text(next.id(), 1).unwrap().contains("Later World"));
    engine.labels(next.id()).unwrap();
    std::fs::write(&path, pdf_bytes()).unwrap();
    assert_eq!(engine.text(next.id(), 1), Err(Error::Changed));
    assert_eq!(engine.labels(next.id()), Err(Error::Changed));
}

#[test]
fn an_answer_nobody_collects_takes_its_copy_along() {
    let cache = tempfile::tempdir().unwrap();
    let engine = Engine::with_cache(1, Some(cache.path().into()));
    let doc = open(&engine, &fixture("uncollected-other"));
    let (ticket, answer) = channel();
    ticket.send(engine.snapshot(&fixture("uncollected"), None).unwrap()).unwrap();
    let file = answer.recv().unwrap().file().to_path_buf();
    ticket.send(engine.snapshot(&fixture("uncollected"), None).unwrap()).unwrap();
    let session = file.parent().unwrap().to_path_buf();
    drop(answer);
    engine.text(doc, 1).unwrap(); // the one worker reaps before it answers
    assert!(!file.exists());
    assert_eq!(std::fs::read_dir(session).unwrap().count(), 1, "only the lock");
}

#[test]
fn a_copy_lives_through_its_last_queued_reader() {
    let path = fixture("snapshot");
    let Held { engine, doc, release } = held("deferred");
    let copy = engine.snapshot(&path, None).unwrap();
    let file = copy.file().to_path_buf();
    let view = engine.view(&file, None).unwrap();
    assert_eq!((view.id(), view.file()), (copy.id(), copy.file()));
    std::fs::write(&path, b"being rebuilt").unwrap();
    drop(copy);
    let (pixels, result) = channel();
    engine.render(job(view.id(), 3, 300, Priority::Ahead), Box::new(move |p| pixels.send(p).unwrap()));
    let (tx, rx) = channel();
    let _job = engine.search_pages(view.id(), &[2], "Target", move |_, hits| tx.send(hits).unwrap());
    drop(view);
    assert!(file.exists(), "a queued reader still needs the file");
    release.send(()).unwrap();
    drain(&engine, doc);
    assert!(!rx.recv_timeout(WAIT).unwrap().unwrap().is_empty());
    assert_eq!(result.recv_timeout(WAIT).unwrap().unwrap().height, 400);
    engine.text(doc, 1).unwrap();
    assert!(!file.exists());
    assert_eq!(std::fs::read(path).unwrap(), b"being rebuilt");
}

#[test]
fn an_ordinary_view_can_fall_back_but_a_replacement_needs_a_complete_trailer() {
    let path = fixture("padded");
    let engine = private_engine(1);
    let mut bytes = pdf_bytes();
    bytes.extend_from_slice(b"\0\0printer job ends here");
    std::fs::write(&path, &bytes).unwrap();
    assert!(engine.snapshot(&path, None).is_ok());
    let trailer = bytes.windows(9).position(|w| w == b"startxref").unwrap();
    bytes.truncate(trailer);
    bytes.extend_from_slice(b"startxref\n9999999\n%%EOF");
    std::fs::write(&path, bytes).unwrap();
    assert!(engine.snapshot(&path, None).is_err());
    let view = engine.view(&path, None).unwrap();
    assert!(!view.is_private());
    assert_eq!(view.info().pages, 3);
}

#[test]
fn first_view_uses_the_public_source_when_cloning_is_unavailable() {
    let (_dir, path, engine) = unclonable();
    let view = engine.view(&path, None).unwrap();
    assert!(!view.is_private());
    assert_eq!(view.id(), engine.lease(view.file(), None).unwrap().info().id);
    drop(view);
    assert_eq!(std::fs::read(&path).unwrap(), pdf_bytes());
}

#[test]
fn same_volume_clone_keeps_the_original_bytes_private() {
    use std::os::unix::fs::PermissionsExt;
    let path = fixture("same-volume");
    let engine = Engine::with_cache(1, Some(path.parent().unwrap().into()));
    let edition = engine.view(&path, None).unwrap();
    if edition.is_private() {
        assert_ne!(edition.file(), path);
        assert_eq!(edition.file().metadata().unwrap().permissions().mode() & 0o777, 0o600);
        replace(&path, b"being rebuilt");
        assert!(engine.text(edition.id(), 1).unwrap().contains("Hello World"));
        let file = edition.file().to_path_buf();
        drop(edition);
        engine.text(open(&engine, &fixture("clone-join")), 1).unwrap();
        assert!(!file.exists());
    } else {
        assert_eq!(edition.file(), path.canonicalize().unwrap());
        replace(&path, b"being rebuilt");
        assert_eq!(engine.text(edition.id(), 1), Err(Error::Changed));
    }
}
