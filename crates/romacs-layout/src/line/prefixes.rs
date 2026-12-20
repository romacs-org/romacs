//! Map the snapshot's prefix faces to the line's own slots. Like the
//! buffer runs these participate in the cache key and font selection.
use super::{Faces, Fonts, LineView, Range, Shows, Table};
use romacs_layout_input::{Prefix, StretchWidth};

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Decoration {
    Text(Box<[(char, u16)]>),
    Space(StretchWidth),
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) struct PrefixRun {
    pub(crate) range: Range<usize>,
    pub(crate) line: Option<Decoration>,
    pub(crate) wrap: Option<Decoration>,
}

impl PrefixRun {
    pub(super) fn bytes(&self) -> usize {
        size_of_val(self) + [&self.line, &self.wrap].into_iter().map(|p| match p {
            Some(Decoration::Text(chars)) => size_of_val(&**chars),
            _ => 0,
        }).sum::<usize>()
    }

    pub(super) fn show(&self, shows: &mut [Shows]) {
        for p in [&self.line, &self.wrap].into_iter().flatten() {
            match p {
                Decoration::Space(_) => shows[0].add_char(' '),
                Decoration::Text(chars) => for &(ch, slot) in chars {
                    let target = &mut shows[usize::from(slot)];
                    if ch.is_control() { super::escape(target, ch, false); } else { target.add_char(ch); }
                },
            }
        }
    }
}

impl LineView {
    pub(super) fn read_prefixes(&mut self, runs: &[romacs_layout_input::PrefixRun], table: &mut Table,
                                faces: &mut Faces, fonts: &mut Fonts<'_>) -> Result<(), String> {
        let first = runs.partition_point(|p| p.bytes.end <= self.start);
        for (i, run) in runs[first..].iter().enumerate() {
            if run.bytes.start > self.end { break; }
            crate::poll(i)?;
            let range = run.bytes.start.saturating_sub(self.start)..run.bytes.end.min(self.end + 1) - self.start;
            let mut convert = |prefix: &Prefix| -> Result<Decoration, String> {
                match prefix {
                    Prefix::Space(width) => Ok(Decoration::Space(*width)),
                    Prefix::Text(chars) => {
                        let mut glyphs = Vec::with_capacity(chars.len());
                        for &(ch, face) in chars {
                            glyphs.push((ch, self.slot(face.0, table, faces, fonts)?));
                        }
                        Ok(Decoration::Text(glyphs.into()))
                    }
                }
            };
            let line = run.line.as_deref().map(&mut convert).transpose()?;
            let wrap = run.wrap.as_deref().map(convert).transpose()?;
            self.prefixes.push(PrefixRun { range, line, wrap });
        }
        Ok(())
    }
}
