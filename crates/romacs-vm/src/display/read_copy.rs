//! Copies of the lists and vectors a window's conversion read, which Lisp
//! can write in place: a window is reused while each reads as its copy.
use super::{Value, Vm, faces::Graph};
use crate::data::Object;
use romacs_face::BoundedDatum;
use romacs_face::datum::MAX_CONSES;

/// What a list or a vector held as it was read.
#[derive(Debug, PartialEq, romacs_snapshot::Snapshot)]
pub(in crate::display) struct ReadCopy {
    /// Each cons of a list and each value in one, from its first: which
    /// objects it holds, since some are told apart by that alone (a
    /// `romacs-block` with no id). They are compared, never followed.
    words: Vec<Value>,
    /// As data, when it holds more than symbols and numbers: the text of
    /// its strings and its vectors' items, which are written in place too.
    datum: Option<BoundedDatum>,
}

impl Vm {
    /// VALUE, a list or a vector of glyphs, copied: none where it is too
    /// large or holds what no copy compares.
    pub(super) fn read_copy(&self, value: Value) -> Option<ReadCopy> {
        let (mut words, mut plain) = (vec![], true);
        self.each_word(value, |word, fixed| { words.push(word); plain &= fixed; words.len() <= MAX_CONSES }).then_some(())?;
        let datum = if plain { None } else { Some(self.read_datum(value)?) };
        Some(ReadCopy { words, datum })
    }

    /// Whether VALUE reads as COPY, one made of it, has it.
    pub(super) fn reads_as(&self, value: Value, copy: &ReadCopy) -> bool {
        let mut left = copy.words.iter();
        self.each_word(value, |word, _| left.next() == Some(&word)) && left.next().is_none()
            && copy.datum.as_ref().is_none_or(|datum| self.read_datum(value).as_ref() == Some(datum))
    }

    fn read_datum(&self, value: Value) -> Option<BoundedDatum> {
        match self.object_if(value) {
            Some(Object::Vector(items)) => {
                let items = items.iter().map(|item| BoundedDatum::from_graph(&Graph(self), item.0).ok().map(|d| (*d).clone())).collect::<Option<Vec<_>>>()?;
                BoundedDatum::new(&romacs_face::Datum::List(items)).ok()
            }
            _ => BoundedDatum::from_graph(&Graph(self), value.0).ok(),
        }
    }

    /// Give EACH the words of VALUE (`ReadCopy::words`), and whether
    /// nothing writes one in place but a cons's parts, themselves words;
    /// until it refuses one. Whether it took them all.
    fn each_word(&self, value: Value, mut each: impl FnMut(Value, bool) -> bool) -> bool {
        let mut left = vec![value];
        while let Some(value) = left.pop() {
            let pair = self.cons_pair_if(value);
            if let Some((car, cdr)) = pair { left.extend([cdr, car]); }
            let fixed = pair.is_some() || value == Value::NIL || value == Value::TRUE || value.integer_value().is_some() || value.index_if(7).is_some()
                || matches!(self.object_if(value), Some(Object::Float(_)));
            if !each(value, fixed) { return false; }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::Vm;

    /// Whether the value of FORM reads as its copy after CHANGE, which
    /// calls it V; and whether the copy needed no data.
    fn kept(form: &str, change: &str) -> (bool, bool) {
        let mut vm = Vm::new();
        let value = vm.eval_source_raw(&format!("(setq v {form})")).unwrap();
        let copy = vm.read_copy(value).unwrap();
        vm.eval_source_raw(change).unwrap();
        (vm.reads_as(value, &copy), copy.datum.is_none())
    }

    #[test]
    fn a_list_reads_as_its_copy_until_it_is_written() {
        let list = "(list 'a :b 1.5 (cons 14 6) nil t)";
        assert_eq!(kept(list, "nil"), (true, true));
        assert_eq!(kept(list, "(setcar (nthcdr 3 v) (cons 14 6))"), (false, true), "an equal pair, another object");
        for change in ["(setcar v 'b)", "(setcdr (nth 3 v) 7)", "(setcdr (nthcdr 5 v) (list nil))", "(setcdr (nthcdr 4 v) nil)", "(setcar (nthcdr 4 v) (list nil))"] {
            assert_eq!(kept(list, change), (false, true), "{change}");
        }
    }

    #[test]
    fn a_string_or_a_vector_is_copied_as_data() {
        assert_eq!(kept("(list :foreground (copy-sequence \"red\"))", "nil"), (true, false));
        assert_eq!(kept("(list :foreground (copy-sequence \"red\"))", "(aset (nth 1 v) 0 ?b)"), (false, false));
        assert_eq!(kept("(list (list 'a \"id\"))", "(setcar v (copy-sequence (car v)))"), (false, false), "another list beside a string");
        assert_eq!(kept("(vector 1 2)", "(aset v 0 3)"), (false, false));
    }

    #[test]
    fn a_circular_list_has_no_copy() {
        let mut vm = Vm::new();
        let value = vm.eval_source_raw("(let ((v (list 1 2))) (nconc v v))").unwrap();
        assert!(vm.read_copy(value).is_none());
    }
}
