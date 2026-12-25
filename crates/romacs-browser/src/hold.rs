//! Input is for the document the user sees. One that started and has not
//! painted keeps its input waiting for its paint, or for the longest it may
//! take (`requests.rs`), as Chromium drops input to a document it has not
//! painted. A new document drops what waited for the one before. So does a
//! stop, after which nothing waits: a document stopped before its paint may
//! never have one.
//!
//! Nothing else waits: a navigation or a stop goes to Chromium at once, and
//! until a document it starts is there, input is for the one that is. A
//! page just opened has none, and input sent to it then goes nowhere.

use romacs_browser_proto::Request;

/// Whether a page's document takes input.
#[derive(Debug, Default, PartialEq)]
pub enum Hold {
    /// Input goes in.
    #[default]
    Open,
    /// DOCUMENT, by its number, has not painted: HELD waits.
    Unpainted { document: u64, held: Vec<Request> },
}

/// What happens to a page.
#[derive(Debug)]
pub enum Event {
    /// Its document of this number started.
    Started(u64),
    /// The document of this number painted, or had its time to.
    Due(u64),
    /// Its load was stopped, its renderer is gone, or an error page takes
    /// its document's place.
    Stopped,
    /// The session sent this key, text or pointer input.
    Input(Request),
}

impl Hold {
    /// The number of the document whose paint input waits for.
    #[must_use]
    pub fn unpainted(&self) -> Option<u64> {
        match self {
            Self::Open => None,
            Self::Unpainted { document, .. } => Some(*document),
        }
    }

    /// The hold after EVENT, and the input to give the page now, in order.
    #[must_use]
    pub fn step(self, event: Event) -> (Self, Vec<Request>) {
        match (self, event) {
            (_, Event::Started(document)) => (Self::Unpainted { document, held: Vec::new() }, Vec::new()),
            (_, Event::Stopped) => (Self::Open, Vec::new()),
            (Self::Unpainted { document, held }, Event::Due(due)) if due == document => (Self::Open, held),
            (Self::Unpainted { document, mut held }, Event::Input(input)) => {
                held.push(input);
                (Self::Unpainted { document, held }, Vec::new())
            }
            (Self::Open, Event::Input(input)) => (Self::Open, vec![input]),
            (hold, Event::Due(_)) => (hold, Vec::new()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(key: u16) -> Request { Request::Key { page: 1, key, mods: 0, text: String::new(), commands: Vec::new() } }

    /// Every state with every event.
    #[test]
    fn input_waits_for_its_own_documents_paint() {
        let open = || Hold::Open;
        let unpainted = |document, held: &[u16]| Hold::Unpainted { document, held: held.iter().copied().map(key).collect() };
        let table = [
            (open(), Event::Started(1), unpainted(1, &[]), vec![]),
            (open(), Event::Due(1), open(), vec![]),
            (open(), Event::Stopped, open(), vec![]),
            (open(), Event::Input(key(1)), open(), vec![key(1)]),
            // Nothing waits.
            (unpainted(1, &[]), Event::Started(2), unpainted(2, &[]), vec![]),
            (unpainted(1, &[]), Event::Due(1), open(), vec![]),
            (unpainted(1, &[]), Event::Stopped, open(), vec![]),
            (unpainted(1, &[]), Event::Input(key(1)), unpainted(1, &[1]), vec![]),
            // Input waits: a new document drops it, and what is due for the
            // old one says nothing of the new.
            (unpainted(1, &[1, 2]), Event::Started(2), unpainted(2, &[]), vec![]),
            (unpainted(2, &[1, 2]), Event::Due(1), unpainted(2, &[1, 2]), vec![]),
            (unpainted(2, &[1, 2]), Event::Due(2), open(), vec![key(1), key(2)]),
            (unpainted(2, &[1, 2]), Event::Stopped, open(), vec![]),
            (unpainted(2, &[1, 2]), Event::Input(key(3)), unpainted(2, &[1, 2, 3]), vec![]),
        ];
        for (before, event, after, given) in table {
            let case = format!("{before:?} {event:?}");
            assert_eq!(before.step(event), (after, given), "{case}");
        }
    }
}
