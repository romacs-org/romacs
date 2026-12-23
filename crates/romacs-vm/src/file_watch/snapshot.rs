//! Translate a batch of directory changes into the routing table's records.
//! Pair by identity across directories. A replacement whose temporary name
//! was never visible is a change, never a deletion of the watched pathname.
use super::sample::is_fd_pressure;
use super::table::{IN_CREATE, IN_DELETE, IN_MODIFY, IN_MOVED_FROM, IN_MOVED_TO};
use crate::prim::InotifyRecord as Record;
use std::collections::{BTreeMap, HashMap};
use std::io;

pub(super) type Identity = (u64, u64);
pub(super) type Listing = BTreeMap<Vec<u8>, Identity>;

/// What `read` lists, asked again when no descriptor was left and
/// `make_room` freed one.
pub(super) fn list(read: impl Fn() -> io::Result<Listing>, make_room: impl FnOnce() -> bool) -> io::Result<Listing> {
    match read() {
        Err(error) if is_fd_pressure(&error) && make_room() => read(),
        listing => listing,
    }
}

#[derive(Default)]
pub(super) struct Changes {
    removed: HashMap<Identity, Vec<Record>>,
    added: Vec<(Identity, Record)>,
}

impl Changes {
    pub(super) fn compare(&mut self, wd: i32, before: &Listing, after: &Listing) {
        for (name, inode) in before {
            if after.get(name) != Some(inode) {
                let mask = if after.contains_key(name) { 0 } else { IN_DELETE };
                self.removed.entry(*inode).or_default().push(Record { wd, mask, cookie: 0, name: name.clone() });
            }
        }
        for (name, inode) in after {
            if before.get(name) != Some(inode) {
                let mask = if before.contains_key(name) { IN_MODIFY } else { IN_CREATE };
                self.added.push((*inode, Record { wd, mask, cookie: 0, name: name.clone() }));
            }
        }
    }

    pub(super) fn emit(self, out: &mut Vec<Record>) {
        let Self { mut removed, added } = self;
        for (inode, mut to) in added {
            if let Some(mut from) = removed.get_mut(&inode).and_then(Vec::pop) {
                // Pairs are adjacent and complete, so one cookie suffices.
                from.mask = IN_MOVED_FROM;
                to.mask = IN_MOVED_TO;
                from.cookie = 1;
                to.cookie = 1;
                out.push(from);
            }
            out.push(to);
        }
        out.extend(removed.into_values().flatten().filter(|r| r.mask != 0));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::file_watch::table::{Action, Client, Spec, Table, Target};
    use std::time::Instant;

    #[test]
    fn a_listing_out_of_descriptors_is_read_again_only_once_one_is_freed() {
        let free = std::cell::Cell::new(false);
        let read = || if free.get() { Ok(Listing::new()) } else { Err(io::Error::from_raw_os_error(libc::EMFILE)) };
        assert!(is_fd_pressure(&list(read, || false).unwrap_err()));
        assert_eq!(list(read, || { free.set(true); true }).unwrap(), Listing::new());
        let missing = || Err(io::Error::from_raw_os_error(libc::ENOENT));
        assert_eq!(list(missing, || panic!("only pressure makes room")).unwrap_err().raw_os_error(), Some(libc::ENOENT));
    }

    #[test]
    fn replacement_keeps_watch_then_rename_stops_it() {
        let mut table = Table::default();
        let spec = Spec {
            target: Target::File { dir: b"/d".to_vec(), name: b"f".to_vec() },
            change: true,
            attributes: false,
            client: Client::Callback,
        };
        table.add(1, 1, 0, spec);
        let old = Listing::from([(b"f".to_vec(), (1, 1))]);
        let new = Listing::from([(b"f".to_vec(), (1, 2))]);
        let moved = Listing::from([(b"g".to_vec(), (1, 2))]);
        let mut out = Vec::new();
        let mut rm = Vec::new();
        for (before, after) in [(&old, &new), (&new, &moved)] {
            let mut changes = Changes::default();
            changes.compare(1, before, after);
            let mut records = Vec::new();
            changes.emit(&mut records);
            table.route(&records, Instant::now(), &mut out, &mut rm);
        }
        assert_eq!(
            out.iter().map(|d| d.action).collect::<Vec<_>>(),
            [Action::Changed, Action::Renamed, Action::Stopped]
        );
        assert_eq!(out[1].file1.as_deref(), Some(b"/d/g".as_slice()));
        assert_eq!(rm, [1]);
    }

    #[test]
    fn paired_move_over_target_and_independent_deletion() {
        let source = Listing::from([(b"tmp".to_vec(), (1, 1)), (b"other".to_vec(), (1, 3))]);
        let old = Listing::from([(b"f".to_vec(), (1, 2))]);
        let new = Listing::from([(b"f".to_vec(), (1, 1))]);
        let mut changes = Changes::default();
        changes.compare(2, &old, &new);
        changes.compare(1, &source, &Listing::new());
        let mut records = Vec::new();
        changes.emit(&mut records);
        assert_eq!(
            records.iter().map(|r| (r.wd, r.mask)).collect::<Vec<_>>(),
            [(1, IN_MOVED_FROM), (2, IN_MOVED_TO), (1, IN_DELETE)]
        );
        assert_eq!(records[2].name, b"other");
    }
}
