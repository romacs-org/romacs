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
    let bytes = b"% caf\xe9\r\n@online{x,title={caf\xe9}}\r\n";
    let book = Bibliography::parse(bytes.to_vec(), Dialect::BibLatex);
    let entry = &book.entries[0];
    assert_eq!((entry.line, entry.span.start), (2, 8));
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
