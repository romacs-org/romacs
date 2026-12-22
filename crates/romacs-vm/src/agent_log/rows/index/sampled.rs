//! Where a directory can only be watched through a descriptor of its own,
//! no store is watched: each session's files are compared instead.
use std::io;
use std::path::Path;

pub(super) enum Watched {
    None,
}

pub(crate) enum Feed {}

impl Feed {
    pub(super) fn open(_root: &Path) -> io::Result<Self> { Err(io::ErrorKind::Unsupported.into()) }
    pub(super) fn place(&self, _id: &str, _appends: bool) -> io::Result<Watched> { match *self {} }
    pub(super) fn keep(&mut self, _id: &str, _watched: &Watched) -> bool { match *self {} }
    pub(super) fn forget(&mut self, _id: &str) { match *self {} }
    pub(super) fn drain(&mut self, _note: impl FnMut(&str)) -> io::Result<()> { match *self {} }
}
