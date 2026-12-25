//! Where a source text spells the APIs `host_boundary_lint` lists.
use super::{Api, PURE_FS, ident};

/// One way to spell API: the bytes of a needle, and whether they are a prefix.
struct Form {
    api: &'static Api,
    bytes: Vec<u8>,
    prefix: bool,
}

/// Every form of a list of APIs by its first two bytes, so one pass over a
/// text finds them all: a pass for each form took half a minute.
pub struct Spellings(Vec<Vec<Form>>);

impl Spellings {
    pub fn new(apis: &'static [Api]) -> Self {
        let mut forms: Vec<Vec<Form>> = std::iter::repeat_with(Vec::new).take(1 << 16).collect();
        for (api, needle) in apis.iter().flat_map(|api| api.needles.iter().map(move |needle| (api, *needle))) {
            let (stem, prefix) = needle.strip_suffix('*').map_or((needle, false), |s| (s, true));
            let qualified = stem.starts_with(|c: char| c.is_ascii_uppercase()).then(|| stem.replacen("::", ">::", 1));
            for bytes in std::iter::once(stem.to_owned()).chain(qualified).map(String::into_bytes) {
                forms[Self::lead(&bytes)].push(Form { api, bytes, prefix });
            }
        }
        Self(forms)
    }

    /// Where the forms that start as BYTES does are.
    fn lead(bytes: &[u8]) -> usize {
        usize::from(u16::from_ne_bytes([bytes[0], bytes[1]]))
    }

    /// The offsets in TEXT at which an API is spelled, with that API.
    pub fn find(&self, text: &[u8]) -> Vec<(usize, &'static Api)> {
        text.windows(2).enumerate().flat_map(|(i, lead)| {
            self.0[Self::lead(lead)].iter().filter(move |f| text[i..].starts_with(&f.bytes) && spelled(f.api, &f.bytes, f.prefix, text, i))
                .map(move |f| (i, f.api))
        }).collect()
    }
}

fn spelled(api: &Api, needle: &[u8], prefix: bool, text: &[u8], i: usize) -> bool {
    let before = &text[..i];
    let end = i + needle.len();
    // host.rs's own items (`host::read_dir`, `host::OpenOptions`) share a
    // plain name with an API; no path reaches an API through it.
    let host = before.strip_suffix(b"host::").is_some_and(|b| !b.last().is_some_and(|&c| ident(c)));
    let through_host = host && !needle.windows(2).any(|w| w == b"::");
    let left = !ident(needle[0]) || (!before.last().is_some_and(|&b| ident(b)) && !through_host);
    let right = prefix || !ident(needle[needle.len() - 1]) || !text.get(end).is_some_and(|&b| ident(b));
    let exempt = (!api.unless_after.is_empty() && before.ends_with(api.unless_after.as_bytes()))
        || (!api.unless_before.is_empty() && text[end..].starts_with(api.unless_before.as_bytes()))
        || (api.unless_pure && pure_items(&text[end..]));
    left && right && !exempt
}

/// Whether REST starts with a pure `fs` item, or a `{…}` group of them.
fn pure_items(rest: &[u8]) -> bool {
    let group = rest.first() == Some(&b'{');
    let body = if group {
        let Some(close) = rest.iter().position(|&b| b == b'}') else { return false };
        &rest[1..close]
    } else {
        &rest[..rest.iter().position(|&b| !ident(b)).unwrap_or(rest.len())]
    };
    let names: Vec<&str> = std::str::from_utf8(body).unwrap_or("").split(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
        .filter(|n| !n.is_empty()).collect();
    !names.is_empty() && names.iter().all(|n| PURE_FS.contains(n) || n.ends_with("Ext"))
}
