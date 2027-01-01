use super::{Bibliography, Dialect};

#[test]
fn recover_after_broken_but_keep_balanced_embedded_entry() {
    let input = br#"@book{k,title={first
@book{notreal,title="embedded"}
end}}
@article{broken,title={unclosed
@string{pub = "Ac" # {me}}
@book(k,author={M{\"u}ller, Ada and {A and B}},publisher=PUB)
@inbook{child,crossref={k}}
"#;
    let book = Bibliography::parse(input.to_vec(), Dialect::BibTex);
    assert_eq!(book.problems, [4]);
    assert_eq!(book.entries.len(), 3);
    assert_eq!(book.entries[0].key, "k");
    assert_eq!(book.lookup("k"), Some(1));
    let child = &book.entries[2];
    assert_eq!(&input[child.span.clone()], b"@inbook{child,crossref={k}}");
    assert_eq!(book.field(child, "publisher").as_deref(), Some("Acme"));
    assert_eq!(
        book.field(child, "author").as_deref(),
        Some("Ada Müller and A and B")
    );
}

#[test]
fn original_offsets_across_encodings_and_dialects() {
    let invalid = Bibliography::parse(b"@book{x,title={caf\xe9}}".to_vec(), Dialect::BibTex);
    assert_eq!(invalid.problems, [1]);
    let bytes = "% café\r\n@online{x,title={café}}\r\n".as_bytes();
    let book = Bibliography::parse(bytes.to_vec(), Dialect::BibLatex);
    let entry = &book.entries[0];
    assert_eq!((entry.line, entry.span.start), (2, 9));
    assert_eq!(book.field(entry, "title").as_deref(), Some("café"));
    assert!(
        Bibliography::parse(bytes.to_vec(), Dialect::BibTex)
            .entries
            .is_empty()
    );
    let greek = Bibliography::parse(
        "@book{x,title={Ελληνικά}}".as_bytes().to_vec(),
        Dialect::BibTex,
    );
    assert_eq!(
        greek.field(&greek.entries[0], "title").as_deref(),
        Some("Ελληνικά")
    );
}

#[test]
fn recover_only_at_real_entry_boundaries() {
    let input = br#"@article{10.1016/S0140-6736(20)30183-5,title={First}}
% @book{k,title={Commented}}
@comment{Ignore
@book{hidden,title={Another}}
}
@book{broken,title={unclosed
 note={see @book{phantom,title={Wrong}}}
  @article{a#="b,title={Use \} safely} year=2001} @book(z,OPTnote={n})
@unknown{no,title={t}}
"#;
    let book = Bibliography::parse(input.to_vec(), Dialect::BibTex);
    assert_eq!(book.problems, [6, 8, 9]);
    assert_eq!(book.entries.len(), 3);
    assert_eq!(book.entries[0].key, "10.1016/S0140-6736(20)30183-5");
    assert_eq!(book.entries[1].key, "a#=\"b");
    assert_eq!(
        book.field(&book.entries[1], "title").as_deref(),
        Some("Use } safely")
    );
    assert_eq!(
        book.field(&book.entries[1], "year").as_deref(),
        Some("2001")
    );
    assert_eq!(book.field(&book.entries[2], "note").as_deref(), Some("n"));
}

#[test]
fn resolve_display_without_leaking_parent_fields_into_export() {
    let input = br#"@string{prefix = "Roma"}
@string{pub = prefix # "cs"}
@book{parent,title={Parent},publisher=pub,year=1900,crossref={child}}
@inbook{child,title={Mart{\'\i}nez {\o} {\ss} {\AA} \~{}},date={2020-03},month="3~" # mar,crossref={parent}}
"#;
    let book = Bibliography::parse(input.to_vec(), Dialect::BibTex);
    let child = &book.entries[1];
    assert_eq!(book.parents(child).take(3).count(), 2);
    assert_eq!(book.year(child).as_deref(), Some("2020"));
    let raw = book.fields(child, true);
    assert!(!raw.iter().any(|(name, _)| name == "publisher"));
    assert_eq!(book.field(child, "publisher").as_deref(), Some("Romacs"));
    assert_eq!(book.field(child, "missing"), None);
    assert_eq!(
        book.field(child, "title").as_deref(),
        Some("Martínez ø ß Å ~")
    );
    assert_eq!(book.field(child, "month").as_deref(), Some("3~March"));
}
