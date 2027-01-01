//! Pipe tables as Lisp strings: aligned, and drawn within a width
//! (`crate::markdown::{align, grid}`).
use super::super::{Fault, Leaf};
use super::{Positions, R};
use crate::Value;
use crate::buffer::PropertyEdit;
use crate::markdown::{self, Grid, Kind};
use std::collections::HashMap;

impl Leaf<'_> {
    /// SOURCE, a pipe table, with its columns aligned, characters as wide
    /// as `string-width` counts them; nil when SOURCE holds no table, an
    /// error when a row has more cells than the header.
    pub(crate) fn markdown_table_align(&mut self, source: Value) -> R<Value> {
        let view = self.string_view(source).map_err(|_| Fault::Wrong("stringp", source))?;
        let text: String = view.chars().filter_map(char::from_u32).collect();
        let rule = self.vm.width_rule().map_err(Fault::Error)?;
        match markdown::align(&text, &|c| rule.width(u32::from(c))) {
            Ok(aligned) => Ok(self.make_string(aligned.into_bytes(), true)),
            Err(markdown::Unaligned::NoTable) => Ok(Value::NIL),
            Err(markdown::Unaligned::ExtraCells { row }) => Err(Fault::Error(format!("Table row {row} has more cells than its header"))),
        }
    }

    /// SOURCE, a pipe table, drawn at most WIDTH columns wide, characters as
    /// wide as `string-width` counts them and kinds' faces from FACES, as
    /// (GRID NATURAL-WIDTH PIECES RULES STARTS); nil when SOURCE holds no table.
    /// Link syntax shows when LITERAL is non-nil. LABELS are defined outside
    /// SOURCE, and LINKS say where the links in it lead.
    pub(crate) fn markdown_table_grid(&mut self, [source, width, faces, literal, labels, links]: [Value; 6]) -> R<Value> {
        let view = self.string_view(source).map_err(|_| Fault::Wrong("stringp", source))?;
        // A character no `char` holds keeps its place: LINKS count it.
        let text: String = view.chars().map(|c| char::from_u32(c).unwrap_or(char::REPLACEMENT_CHARACTER)).collect();
        let width = width.integer_value().ok_or_else(|| Fault::Wrong("fixnump", width))?;
        let label_set = self.markdown_label_set(labels)?;
        let rule = self.vm.width_rule().map_err(Fault::Error)?;
        let columns = |c: char| rule.width(u32::from(c));
        let known = |label: &str| label_set.contains(label);
        let Some(grid) = markdown::grid(&text, usize::try_from(width).unwrap_or(0), literal == Value::NIL, &known, &columns) else {
            return Ok(Value::NIL);
        };
        let string = self.make_string(grid.text.clone().into_bytes(), true);
        let offsets = grid.runs.iter().flat_map(|r| [r.start, r.end])
            .chain(grid.rules.iter().chain(grid.links.iter().chain(&grid.pieces).chain(&grid.stops).map(|(r, _)| r)).flat_map(|r| [r.start, r.end]))
            .collect();
        let places = Positions::new(&grid.text, offsets, 0);
        self.table_faces(&grid, faces, string, &places)?;
        self.table_links(&grid, &text, links, string, &places)?;
        self.table_stops(&grid, string, &places)?;
        let mut rules = Value::NIL;
        for r in grid.rules.iter().rev() {
            let pair = self.cons(places.at(r.start)?, places.at(r.end)?);
            rules = self.cons(pair, rules);
        }
        let pieces = self.table_pieces(&grid, &text, &places)?;
        let natural = super::at(0, grid.natural_width)?;
        Ok([rules, pieces, natural, string].into_iter().fold(Value::NIL, |list, value| self.cons(value, list)))
    }

    /// GRID's pieces of SOURCE, as a vector of each one's offset in the
    /// grid, its offset in SOURCE and its length.
    fn table_pieces(&mut self, grid: &Grid, source: &str, places: &Positions) -> R<Value> {
        let starts = Positions::new(source, grid.pieces.iter().map(|&(_, start)| start).collect(), 0);
        let mut out = Vec::with_capacity(3 * grid.pieces.len());
        for (shown, start) in &grid.pieces {
            let length = grid.text[shown.clone()].chars().count();
            out.extend([places.at(shown.start)?, starts.at(*start)?, super::at(0, length)?]);
        }
        Ok(self.vector(&out))
    }

    /// Put on STRING, GRID's text, its runs' faces from FACES.
    fn table_faces(&mut self, grid: &Grid, faces: Value, string: Value, places: &Positions) -> R<()> {
        // The table's own walk follows a circular list for ever.
        self.list_elements(faces)?;
        let table = self.markdown_face_table(faces);
        let face = self.intern("face");
        let mut values: HashMap<&[Kind], Value> = HashMap::new();
        for run in &grid.runs {
            let value = *values.entry(&run.kinds).or_insert_with(|| self.markdown_face_value(&table, &run.kinds));
            if value != Value::NIL {
                self.vm.property_edit_now(&PropertyEdit::Put(face, value), places.at(run.start)?, places.at(run.end)?, string)?;
            }
        }
        Ok(())
    }

    /// Put `romacs-markdown-link-target` on STRING, GRID's text, where it
    /// shows one of LINKS of SOURCE, each (BEG END LABEL DEST): (LABEL .
    /// DEST), the same object throughout a link.
    fn table_links(&mut self, grid: &Grid, source: &str, links: Value, string: Value, places: &Positions) -> R<()> {
        let mut targets: HashMap<Option<i64>, Value> = HashMap::new();
        for link in self.list_elements(links)? {
            let [beg, _, label, dest] = self.table_link(link)?;
            if self.string_view(dest).is_ok_and(|dest| dest.chars().next().is_some()) {
                targets.insert(beg.integer_value(), self.cons(label, dest));
            }
        }
        if targets.is_empty() {
            return Ok(());
        }
        let property = self.intern("romacs-markdown-link-target");
        let starts = Positions::new(source, grid.links.iter().map(|&(_, start)| start).collect(), 0);
        for (shown, start) in &grid.links {
            if let Some(&target) = targets.get(&starts.at(*start)?.integer_value()) {
                self.vm.property_edit_now(&PropertyEdit::Put(property, target), places.at(shown.start)?, places.at(shown.end)?, string)?;
            }
        }
        Ok(())
    }

    /// Show GRID's stops on STRING, its text, as stretches to their columns,
    /// counted in the text's own font so they hold when it is scaled.
    fn table_stops(&mut self, grid: &Grid, string: Value, places: &Positions) -> R<()> {
        let [display, space, align_to, width] = ["display", "space", ":align-to", "width"].map(|name| self.intern(name));
        for (blanks, column) in &grid.stops {
            let target = self.cons(super::at(0, *column)?, width);
            let spec = [target, align_to, space].into_iter().fold(Value::NIL, |list, value| self.cons(value, list));
            self.vm.property_edit_now(&PropertyEdit::Put(display, spec), places.at(blanks.start)?, places.at(blanks.end)?, string)?;
        }
        Ok(())
    }

    /// The four elements of LINK, a list.
    fn table_link(&self, link: Value) -> R<[Value; 4]> {
        let mut tail = link;
        let mut out = [Value::NIL; 4];
        for slot in &mut out {
            (*slot, tail) = self.pair(tail).ok_or_else(|| Fault::Wrong("listp", link))?;
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use crate::Vm;

    #[test]
    fn a_circular_argument_signals() {
        let mut vm = Vm::new();
        for (list, value) in [("faces", "'(table . bold)"), ("labels", "\"label\""), ("links", "(list 0 1 \"a\" \"b\")")] {
            let arguments = ["faces", "nil", "labels", "links"].map(|name| if name == list { "round" } else { "nil" }).join(" ");
            let form = format!("(let ((round (list {value}))) (nconc round round)
                (condition-case e (romacs-markdown--table-grid \"| a |\\n|---|\\n| b |\\n\" 40 {arguments}) (error (car e))))");
            let signalled = vm.eval_source_raw(&form).unwrap();
            assert_eq!(vm.display(signalled).unwrap(), "circular-list", "{list}");
        }
    }
}
