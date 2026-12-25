//! Map the snapshot's prefix faces to the line's own slots. Like the
//! buffer runs these participate in the cache key and font selection.
mod script;
pub(crate) use script::Script;
use std::{hash::{Hash, Hasher}, rc::Rc};
use super::{Faces, Fonts, LineText, LineView, Range, Shows, Table};
use crate::wrap::Shift;
use romacs_layout_input::{Prefix, StretchWidth};

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Decoration {
    Text(Rc<PrefixText>),
    Space(StretchWidth),
}

/// The shaped output derives from the logical characters and the
/// resolved slots already in the line key.
#[derive(Clone, Debug)]
pub(crate) struct PrefixText {
    pub(crate) chars: Box<[(char, u16)]>,
    pub(crate) script: Option<Rc<Script>>,
}

impl PartialEq for PrefixText {
    fn eq(&self, other: &Self) -> bool { self.chars == other.chars }
}
impl Eq for PrefixText {}
impl Hash for PrefixText {
    fn hash<H: Hasher>(&self, state: &mut H) { self.chars.hash(state); }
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
            Some(Decoration::Text(text)) => size_of_val(&*text.chars) + text.script.as_deref().map_or(0, Script::bytes),
            _ => 0,
        }).sum::<usize>()
    }

    pub(super) fn show(&self, shows: &mut [Shows]) {
        for p in [&self.line, &self.wrap].into_iter().flatten() {
            match p {
                Decoration::Space(_) => shows[0].add_char(' '),
                Decoration::Text(text) => for &(ch, slot) in &text.chars {
                    let target = &mut shows[usize::from(slot)];
                    if ch.is_control() { super::escape(target, ch, false); } else { target.add_char(ch); }
                },
            }
        }
    }

    /// Whether it draws in a slot of SAME or above.
    fn reaches(&self, same: usize) -> bool {
        [&self.line, &self.wrap].into_iter().flatten().any(|p| matches!(p, Decoration::Text(text) if text.chars.iter().any(|c| usize::from(c.1) >= same)))
    }

    /// Itself with other bytes. A row reads only the run at its first byte.
    fn over(&self, range: Range<usize>) -> Self { Self { range, ..self.clone() } }
}

/// The first byte where a row that starts there has another prefix in A
/// than in B, whose faces agree below slot SAME.
pub(crate) fn first_difference(a: &LineText, b: &LineText, same: usize) -> usize {
    let (a, b) = (&a.prefixes, &b.prefixes);
    let alike = a.iter().zip(b).take_while(|(a, b)| a == b && !a.reaches(same)).count();
    match (a.get(alike), b.get(alike)) {
        (Some(a), Some(b)) if a.range.start == b.range.start && (&a.line, &a.wrap) == (&b.line, &b.wrap) && !a.reaches(same) => a.range.end.min(b.range.end),
        (a, b) => a.into_iter().chain(b).map(|run| run.range.start).min().unwrap_or(usize::MAX),
    }
}

/// Whether rows of NEW from byte START on have the prefixes of OLD's,
/// moved by SHIFT.
pub(crate) fn same_end(old: &LineText, new: &LineText, shift: Shift, start: usize) -> bool {
    fn past(line: &LineText, from: usize) -> impl Iterator<Item = &PrefixRun> { line.prefixes[line.prefixes.partition_point(|run| run.range.end <= from)..].iter() }
    let from = shift.back(start);
    past(old, from).map(|run| run.over(shift.at(run.range.start.max(from))..shift.at(run.range.end)))
        .eq(past(new, start).map(|run| run.over(run.range.start.max(start)..run.range.end)))
}

impl LineView {
    pub(super) fn read_prefixes(&mut self, runs: &[romacs_layout_input::PrefixRun], table: &mut Table,
                                faces: &mut Faces, fonts: &mut Fonts<'_>) -> Result<(), String> {
        let first = runs.partition_point(|p| p.bytes.end <= self.start);
        for (i, run) in runs[first..].iter().enumerate() {
            let end = self.end.max(self.start + 1);
            if run.bytes.start >= end { break; }
            crate::poll(i)?;
            let range = run.bytes.start.saturating_sub(self.start)..run.bytes.end.min(end) - self.start;
            let mut convert = |prefix: &Prefix| -> Result<Decoration, String> {
                match prefix {
                    Prefix::Space(width) => Ok(Decoration::Space(*width)),
                    Prefix::Text(chars) => {
                        let mut glyphs = Vec::with_capacity(chars.len());
                        for &(ch, face) in chars {
                            glyphs.push((ch, self.slot(face.0, table, faces, fonts)?));
                        }
                        let script = Script::new(chars, self.direction != super::Direction::Disabled, table, faces, fonts)?;
                        Ok(Decoration::Text(Rc::new(PrefixText { chars: glyphs.into(), script })))
                    }
                }
            };
            let line = run.line.as_deref().map(&mut convert).transpose()?;
            let wrap = if run.line.as_ref().zip(run.wrap.as_ref()).is_some_and(|(a, b)| std::sync::Arc::ptr_eq(a, b)) {
                line.clone()
            } else { run.wrap.as_deref().map(convert).transpose()? };
            self.prefixes.push(PrefixRun { range, line, wrap });
        }
        Ok(())
    }
}
