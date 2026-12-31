//! One transmission: chunks in, a whole encoded image out.

use std::time::{Duration, Instant};

use super::decode::{self, Encoding, Image};
use super::geometry;
use super::kitty::{self, Action, Address, Command, INVALID, LIMIT, Placement, Result};

const LIFETIME: Duration = Duration::from_secs(30);
const MAX_CHUNKS: usize = 131_072;
/// Bytes of RGBA.
const MAX_PROBED: u64 = 4_000_000;
/// How every PNG file starts, in base64.
const PNG_START: &[u8] = b"iVBORw0KGgo";

/// Which screen it is and since which reset: a draft does not outlive either.
pub(super) type Epoch = (u64, u64);

#[derive(Debug)]
pub(super) struct Draft {
    pub address: Address,
    pub place: Option<Placement>,
    pub epoch: Epoch,
    pub expires: Instant,
    encoding: Encoding,
    chunks: usize,
    /// Its last group was partial, so only empty chunks may follow.
    ended: bool,
    limit: usize,
    bytes: Vec<u8>,
}

impl Draft {
    pub(super) fn open(
        address: Address,
        encoding: Encoding,
        place: Option<Placement>,
        epoch: Epoch,
        now: Instant,
    ) -> Result<Self> {
        let limit = encoding.limit()?;
        let mut bytes = Vec::new();
        if let Encoding::Raw { width, height, zlib, .. } = encoding {
            if place.is_none() {
                geometry::stored_bytes(width, height)?;
            }
            if !zlib {
                // One allocation, with the space to expand RGB in place.
                bytes.try_reserve_exact(4 * width as usize * height as usize).map_err(|_| LIMIT)?;
            }
        }
        let expires = now + LIFETIME;
        Ok(Self { address, place, epoch, expires, encoding, chunks: 0, ended: false, limit, bytes })
    }

    /// Whether COMMAND is a chunk of this upload. Some programs repeat the keys
    /// with every chunk of a file. After an upload that was cut off the same
    /// keys begin a new one. A file shows that it does, raw pixels do not, and
    /// nobody is known to repeat the keys of those.
    pub(super) fn goes_on(&self, command: &Command<'_>) -> bool {
        match &command.action {
            Ok(Action::Continue) => true,
            Ok(Action::Transmit { encoding, place }) => {
                let Address { id, placement, .. } = command.address;
                let same = (id, placement) == (self.address.id, self.address.placement)
                    && (encoding, place) == (&self.encoding, &self.place);
                same && *encoding == Encoding::Png && !command.payload.starts_with(PNG_START)
            }
            _ => false,
        }
    }

    /// Take a chunk. Return whether the image is whole.
    pub(super) fn append(&mut self, command: &Command<'_>, now: Instant) -> Result<bool> {
        let &Command { payload, more, .. } = command;
        self.chunks += 1;
        if self.chunks > MAX_CHUNKS || (self.ended && !payload.is_empty()) {
            return Err(INVALID);
        }
        if !payload.is_empty() {
            self.expires = now + LIFETIME;
        }
        self.ended |= !kitty::whole_groups(payload);
        let bytes = kitty::decode(payload)?;
        if bytes.len() > self.limit - self.bytes.len() {
            return Err(INVALID);
        }
        self.bytes.extend(bytes);
        Ok(!more || self.is_unclosed())
    }

    /// viu announces more after the only chunk of a small image and sends none.
    fn is_unclosed(&self) -> bool {
        let raw = matches!(self.encoding, Encoding::Raw { zlib: false, .. });
        let anonymous = self.address.id == 0 && self.place.is_some();
        raw && anonymous && self.chunks == 1 && self.bytes.len() == self.limit
    }

    pub(super) fn decode(self) -> Result<Image> {
        decode::decode(&self.encoding, self.bytes, decode::MAX_RGBA)
    }
}

/// Whether an image sent like this would be drawn. Programs ask with a few
/// pixels, and there may be a draft in memory already.
pub(super) fn probe(encoding: &Encoding, payload: &[u8]) -> Result<()> {
    decode::decode(encoding, kitty::decode(payload)?, MAX_PROBED).map(drop)
}
