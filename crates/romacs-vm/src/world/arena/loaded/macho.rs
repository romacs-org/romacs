//! Native 64-bit Mach-O load commands, independent of dyld and the ASLR slide.
use std::ops::Range;

const LC_SEGMENT_64: u32 = 0x19;
const LC_UUID: u32 = 0x1b;
const SG_READ_ONLY: u32 = 0x10;
const READ: u32 = 1;
const WRITE: u32 = 2;

fn word(bytes: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_ne_bytes(bytes.get(at..at + 4)?.try_into().ok()?))
}

#[derive(Clone, Copy, Debug)]
pub(super) struct Image<'a> {
    pub executable: bool,
    pub uuid: Option<&'a [u8]>,
    commands: &'a [u8],
    text: usize,
}

pub(super) struct Segment {
    pub offset: u64,
    pub bytes: Range<usize>,
    end: usize,
    protection: u32,
    flags: u32,
}

impl Segment {
    fn parse(cmd: &[u8]) -> Option<Self> {
        let wide = |at: usize| Some(u64::from_ne_bytes(cmd.get(at..at + 8)?.try_into().ok()?));
        let start = usize::try_from(wide(24)?).ok()?;
        let size = usize::try_from(wide(32)?).ok()?;
        let offset = wide(40)?;
        let len = wide(48)?;
        offset.checked_add(len)?;
        if len > size as u64 || cmd.len() != 72 + 80 * word(cmd, 64)? as usize {
            return None;
        }
        Some(Self {
            offset,
            bytes: start..start.checked_add(usize::try_from(len).ok()?)?,
            end: start.checked_add(size)?,
            protection: word(cmd, 60)?,
            flags: word(cmd, 68)?,
        })
    }
}

pub(super) fn command_size(header: &[u8]) -> Option<usize> {
    (word(header, 0)? == 0xfeed_facf).then_some(word(header, 20)? as usize)
}

impl<'a> Image<'a> {
    pub fn parse(header: &[u8], commands: &'a [u8]) -> Option<Self> {
        if commands.len() != command_size(header)? {
            return None;
        }
        let mut rest = commands;
        let mut text = None;
        let mut uuid = None;
        for _ in 0..word(header, 16)? {
            let size = word(rest, 4)? as usize;
            if size < 8 || !size.is_multiple_of(8) {
                return None;
            }
            let cmd;
            (cmd, rest) = rest.split_at_checked(size)?;
            match word(cmd, 0)? {
                LC_SEGMENT_64 => {
                    let seg = Segment::parse(cmd)?;
                    if cmd[8..24].starts_with(b"__TEXT\0") {
                        if text.is_some()
                            || seg.bytes.len() < 32 + commands.len()
                            || seg.protection & (READ | WRITE) != READ
                        {
                            return None;
                        }
                        text = Some(seg.bytes.start);
                    }
                }
                LC_UUID if size == 24 && uuid.is_none() => uuid = Some(&cmd[8..]),
                LC_UUID => return None,
                _ => {}
            }
        }
        if !rest.is_empty() {
            return None;
        }
        Some(Self {
            executable: word(header, 12)? == 2,
            uuid,
            commands,
            text: text?,
        })
    }

    fn segments(self) -> impl Iterator<Item = (&'a [u8], Segment)> {
        let mut rest = self.commands;
        std::iter::from_fn(move || {
            let size = word(rest, 4)? as usize;
            let (cmd, tail) = rest.split_at_checked(size)?;
            rest = tail;
            Some(cmd)
        })
        .filter_map(|cmd| {
            (word(cmd, 0)? == LC_SEGMENT_64).then_some(())?;
            Some((&cmd[8..24], Segment::parse(cmd)?))
        })
    }

    // __LINKEDIT can cover the entire dyld shared cache's link metadata.
    // __DATA_CONST and __AUTH_CONST are writable during rebasing.
    pub fn constants(self, base: usize) -> Option<Vec<Segment>> {
        let mut out = Vec::new();
        for (name, mut seg) in self.segments() {
            if seg.bytes.is_empty()
                || seg.protection & WRITE != 0
                || seg.flags & SG_READ_ONLY != 0
                || name.starts_with(b"__LINKEDIT\0")
            {
                continue;
            }
            if seg.protection & READ == 0 || seg.bytes.len() > isize::MAX as usize {
                return None;
            }
            let start = base.checked_add(seg.bytes.start.checked_sub(self.text)?)?;
            seg.bytes = start..start.checked_add(seg.bytes.len())?;
            out.push(seg);
        }
        (!out.is_empty()).then_some(out)
    }

    pub fn span(self, page: usize) -> Option<Range<usize>> {
        let mut end = 0;
        for (name, seg) in self.segments() {
            if name.starts_with(b"__PAGEZERO\0") {
                continue;
            }
            seg.bytes.start.checked_sub(self.text)?;
            end = end.max(seg.end);
        }
        Some(0..end.checked_sub(self.text)?.checked_next_multiple_of(page)?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn segment(name: &[u8], start: u64, size: u64, offset: u64, len: u64, prot: u32) -> [u8; 72] {
        let mut cmd = [0; 72];
        cmd[..4].copy_from_slice(&LC_SEGMENT_64.to_ne_bytes());
        cmd[4..8].copy_from_slice(&72u32.to_ne_bytes());
        cmd[8..8 + name.len()].copy_from_slice(name);
        for (field, value) in cmd[24..56]
            .chunks_exact_mut(8)
            .zip([start, size, offset, len])
        {
            field.copy_from_slice(&value.to_ne_bytes());
        }
        cmd[60..64].copy_from_slice(&prot.to_ne_bytes());
        cmd
    }

    fn header(count: u32, size: u32) -> [u8; 32] {
        let mut out = [0; 32];
        out[..4].copy_from_slice(&0xfeed_facfu32.to_ne_bytes());
        out[12..16].copy_from_slice(&2u32.to_ne_bytes());
        out[16..20].copy_from_slice(&count.to_ne_bytes());
        out[20..24].copy_from_slice(&size.to_ne_bytes());
        out
    }

    #[test]
    fn slide_changes_addresses_but_not_identity_or_guard_span() {
        let mut cmds = [
            segment(b"__PAGEZERO", 0, 0x4000, 0, 0, 0),
            segment(b"__TEXT", 0x4000, 0x4000, 0, 0x3200, 5),
            segment(b"__DATA_CONST", 0x8000, 0x4000, 0x4000, 0x1000, 3),
            segment(b"__TEXT_EXEC", 0xc000, 0x4000, 0x5000, 0x2000, 5),
            segment(b"__LINKEDIT", 0x10000, 0x1234, 0x7000, 0x1234, 1),
        ]
        .concat();
        cmds.extend(LC_UUID.to_ne_bytes());
        cmds.extend(24u32.to_ne_bytes());
        cmds.extend([7; 16]);
        let image = Image::parse(&header(6, 384), &cmds).unwrap();
        assert!(image.executable);
        assert_eq!(image.uuid, Some(&[7; 16][..]));
        assert_eq!(image.span(0x4000), Some(0..0x10000));
        for base in [0x4000, 0x40000] {
            let parts = image.constants(base).unwrap();
            assert_eq!(parts.len(), 2);
            assert_eq!(parts[0].bytes, base..base + 0x3200);
            assert_eq!(parts[1].offset, 0x5000);
            assert_eq!(parts[1].bytes, base + 0x8000..base + 0xa000);
        }
        assert!(image.constants(usize::MAX - 1).is_none());
    }

    #[test]
    fn read_only_after_fixups_is_not_constant() {
        let text = segment(b"__TEXT", 0x1000, 4096, 0, 4096, 5);
        let mut data = segment(b"__DATA_CONST", 0x2000, 4096, 4096, 4096, READ);
        data[68..].copy_from_slice(&SG_READ_ONLY.to_ne_bytes());
        let cmds = [text, data].concat();
        let image = Image::parse(&header(2, 144), &cmds).unwrap();
        let parts = image.constants(0x8000).unwrap();
        assert_eq!(parts.len(), 1);
        assert_eq!(parts[0].bytes, 0x8000..0x9000);
    }

    #[test]
    fn invalid_commands_and_unmapped_file_bytes_fail_closed() {
        let h = header(1, 72);
        let mut cmd = segment(b"__TEXT", 0, 4096, 0, 4096, 5);
        assert!(Image::parse(&h, &cmd).unwrap().uuid.is_none());
        assert!(Image::parse(&h, &cmd[..71]).is_none());
        assert!(Image::parse(&header(2, 72), &cmd).is_none());
        for size in [0u32, 7, 64, 80] {
            cmd[4..8].copy_from_slice(&size.to_ne_bytes());
            assert!(Image::parse(&h, &cmd).is_none());
        }
        for bad in [
            segment(b"__TEXT", 0, 4096, 0, 4097, 5),
            segment(b"__TEXT", u64::MAX, 4096, 0, 4096, 5),
            segment(b"__TEXT", 0, 4096, 0, 4096, 4),
        ] {
            assert!(Image::parse(&h, &bad).is_none());
        }
    }
}
