//! Region bounds and Lisp trees for GNU xml.c and xml.el (VM2-LIBXML1).
//! The readers in `romacs_core::markup` take plain text.
use super::{Fault, Kind, Leaf, Value};
use crate::quit::Steps;
use romacs_core::markup::{self, Node, Read};

defsubr! { name = "libxml-available-p", gnu = "xml.c:321", effect = Pure,
fn libxml_available_p(cx) -> Value {
    let _ = cx;
    Value::TRUE
}}

/// `parse_region`'s text: START..END (default the accessible buffer, in
/// either order).
fn region_text(cx: &mut Leaf<'_>, start: Value, end: Value, base_url: Value) -> std::result::Result<Vec<u8>, Fault> {
    if base_url != Value::NIL && !matches!(cx.kind(base_url), Kind::String | Kind::Bytes) {
        return Err(Fault::Wrong("stringp", base_url));
    }
    let (start, end) = if start == Value::NIL || end == Value::NIL {
        let (_, begv, zv) = cx.point_extent()?;
        let position = |n: i64| Value::integer(n).map_err(Fault::Error);
        (if start == Value::NIL { position(begv)? } else { start }, if end == Value::NIL { position(zv)? } else { end })
    } else { (start, end) };
    if matches!(cx.kind(start), Kind::String | Kind::Bytes) { return Err(Fault::Wrong("integer-or-marker-p", start)); }
    Ok(cx.text_span(start, end, true)?.bytes)
}

// Fparse_region with HTMLP: the region as libxml2 reads it; nil when it
// holds no element. Unless DISCARD-COMMENTS, top-level comments come back
// with the root elements as (top nil NODE...), with the quirk of GNU's
// loop: a lone top-level node that is no element gives nil.
defsubr! { name = "libxml-parse-html-region", gnu = "xml.c:285", effect = Global,
fn libxml_parse_html_region(cx; optional start: Value, end: Value, base_url: Value, discard_comments: Value) {
    let text = region_text(cx, start, end, base_url)?;
    let text = String::from_utf8_lossy(&text);
    cx.quittable(|cx| {
        let nodes = cx.unless_stopped(|stop| markup::parse_html(&text, &mut || stop.due()).ok())?;
        document(cx, &nodes, discard_comments)
    })
}}

// Fparse_region without HTMLP: nil when the region is not well-formed.
// Unless DISCARD-COMMENTS, GNU's loop over the top-level nodes gives (top
// nil NODE...) when a node other than the last is not nil: such a node is
// dropped, the last one kept, nil or not. Otherwise, the root element.
defsubr! { name = "libxml-parse-xml-region", gnu = "xml.c:297", effect = Global,
fn libxml_parse_xml_region(cx; optional start: Value, end: Value, base_url: Value, discard_comments: Value) {
    let text = region_text(cx, start, end, base_url)?;
    let Ok(text) = std::str::from_utf8(&text) else { return Ok(Value::NIL) };
    cx.quittable(|cx| match cx.unless_stopped(|stop| markup::parse_xml(text, &mut || stop.due()).ok())? {
        Some(nodes) => document(cx, &nodes, discard_comments),
        None => Ok(Value::NIL),
    })
}}

fn document(cx: &mut Leaf<'_>, nodes: &[Node], discard_comments: Value) -> std::result::Result<Value, Fault> {
    let steps = &mut Steps::default();
    let Some((last, earlier)) = nodes.split_last() else { return Ok(Value::NIL) };
    if discard_comments != Value::NIL || earlier.iter().all(|n| matches!(n, Node::Other)) {
        let root = nodes.iter().find(|n| matches!(n, Node::Element { .. }));
        return root.map_or(Ok(Value::NIL), |n| dom(cx, n, steps));
    }
    let mut items = vec![cx.intern("top"), Value::NIL];
    for node in earlier.iter().filter(|n| !matches!(n, Node::Other)).chain([last]) {
        items.push(dom(cx, node, steps)?);
    }
    Ok(cx.list(&items))
}

/// An element as xml.el and `make_dom` build it,
/// (NAME ATTRS . CHILDREN), names interned, text a string; a comment and
/// what else `make_dom` knows. A C-g quits between two nodes.
fn dom(cx: &mut Leaf<'_>, node: &Node, steps: &mut Steps) -> std::result::Result<Value, Fault> {
    if steps.tick() { cx.native_poll()?; }
    let string = |cx: &mut Leaf<'_>, s: &str| cx.make_string(s.as_bytes().to_vec(), !s.is_ascii());
    Ok(match node {
        Node::Text(text) | Node::Cdata(text) => string(cx, text),
        Node::Comment(text) => {
            let items = [cx.intern("comment"), Value::NIL, string(cx, text)];
            cx.list(&items)
        }
        Node::Other => Value::NIL,
        Node::Element { name, attrs, children } => {
            let attrs: Vec<Value> = attrs.iter().map(|(k, v)| {
                let (k, v) = (cx.intern(k), string(cx, v));
                cx.cons(k, v)
            }).collect();
            let mut items = vec![cx.intern(name), cx.list(&attrs)];
            for child in children { items.push(dom(cx, child, steps)?); }
            cx.list(&items)
        }
    })
}

/// The first 4 KiB of a region read first, then four times as much while
/// the element runs past it: an element is almost always shorter, and a
/// connection's buffer can hold many, so a read copies what it needs and
/// the reads of a buffer stay linear in it.
const XML_READ_WINDOW: i64 = 4 * 1024;

// The first complete element of the current buffer's START..END, as
// xml.el's `xml-parse-region' reads it: (ELEMENT .
// POSITION) with POSITION just after it, `incomplete' while the region
// ends inside it or holds no `<', or nil for what it leaves to xml.el.
// jabber-xml.el's `jabber-xml-parse-next-stanza' reads stanzas with it.
defsubr! { name = "romacs--xml-read-element", gnu = "romacs:xml", effect = Reads,
fn romacs_xml_read_element(cx, start: Value, end: Value) {
    let (Some(from), Some(to)) = (start.integer_value(), end.integer_value()) else {
        return Err(Fault::Wrong("integerp", if start.integer_value().is_none() { start } else { end }));
    };
    cx.quittable(|cx| read_element(cx, start, from, to))
}}

fn read_element(cx: &mut Leaf<'_>, start: Value, from: i64, to: i64) -> std::result::Result<Value, Fault> {
    let mut window = XML_READ_WINDOW;
    let mut limit = to.min(from.saturating_add(window));
    loop {
        let bound = Value::integer(limit).map_err(Fault::Error)?;
        let span = cx.text_span(start, bound, false)?;
        let Ok(text) = std::str::from_utf8(&span.bytes) else { return Ok(Value::NIL) };
        if !span.multibyte && !text.is_ascii() {
            return Ok(Value::NIL);
        }
        match cx.unless_stopped(|stop| markup::read_first_element(text, &mut || stop.due()).ok())? {
            Read::Element(node, after) => {
                let position = from + crate::coordinates::text_count(text[..after].chars().count());
                let element = dom(cx, &node, &mut Steps::default())?;
                let position = Value::integer(position).map_err(Fault::Error)?;
                return Ok(cx.cons(element, position));
            }
            Read::Declined => return Ok(Value::NIL),
            Read::Incomplete if limit < to => {
                window = window.saturating_mul(4);
                limit = to.min(from.saturating_add(window));
            }
            Read::Incomplete => return Ok(cx.intern("incomplete")),
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn xml_reader_returns_character_positions_beyond_the_first_window() -> crate::Result<()> {
        let mut vm = crate::Vm::new();
        let result = vm.eval_source_raw(r#"(with-temp-buffer
            (insert "α<p>" (make-string 5000 955) "</p><next/>")
            (let ((pair (romacs--xml-read-element 2 (point-max))))
              (list (car (car pair)) (length (nth 2 (car pair))) (cdr pair)
                    (romacs--xml-read-element 2 101))))"#)?;
        assert_eq!(vm.display(result)?, "(p 5000 5009 incomplete)");
        Ok(())
    }
}
