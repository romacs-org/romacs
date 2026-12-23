//! Copies of the lists and vectors a window's conversion read, which Lisp
//! can write in place: a window is reused while each reads as its copy.
use super::{Value, Vm, faces::Graph};
use crate::data::Object;
use romacs_face::BoundedDatum;

/// The most words a list is copied in; a longer one is copied as data,
/// which has bounds of its own.
const WORDS: usize = 256;

/// What a list or a vector held as it was read.
#[derive(Debug, PartialEq, romacs_snapshot::Snapshot)]
pub(in crate::display) enum ReadCopy {
    /// The leaves of a list of symbols and numbers from its first, unbound
    /// for each cons on the way: none of these is written in place.
    Words(Vec<Value>),
    /// As data, for the text of its strings and its vectors' items.
    Datum(BoundedDatum),
}

impl Vm {
    /// VALUE, a list or a vector of glyphs, copied: none where it is too
    /// large or holds what no copy compares.
    pub(super) fn read_copy(&self, value: Value) -> Option<ReadCopy> {
        let mut words = vec![];
        if self.each_word(value, |word| { words.push(word); true }) { return Some(ReadCopy::Words(words)); }
        self.read_datum(value).map(ReadCopy::Datum)
    }

    /// Whether VALUE reads as COPY, one made of it, has it.
    pub(super) fn reads_as(&self, value: Value, copy: &ReadCopy) -> bool {
        match copy {
            ReadCopy::Words(words) => {
                let mut left = words.iter();
                self.each_word(value, |word| left.next() == Some(&word)) && left.next().is_none()
            }
            ReadCopy::Datum(datum) => self.read_datum(value).as_ref() == Some(datum),
        }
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

    /// Give EACH the words of VALUE (`ReadCopy::Words`) until it refuses
    /// one: whether it took them all, and VALUE has only such words.
    fn each_word(&self, value: Value, mut each: impl FnMut(Value) -> bool) -> bool {
        let mut left = vec![value];
        let mut count = 0;
        while let Some(value) = left.pop() {
            count += 1;
            let word = if let Some((car, cdr)) = self.cons_pair_if(value) {
                left.extend([cdr, car]);
                Value::UNBOUND
            } else if value == Value::NIL || value == Value::TRUE || value.integer_value().is_some() || value.index_if(7).is_some()
                || matches!(self.object_if(value), Some(Object::Float(_))) { value } else { return false };
            if count > WORDS || !each(word) { return false; }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::{ReadCopy, Vm};

    /// Whether the value of FORM reads as its copy after CHANGE, which
    /// calls it `v'; and whether the copy is of words.
    fn kept(form: &str, change: &str) -> (bool, bool) {
        let mut vm = Vm::new();
        let value = vm.eval_source_raw(&format!("(setq v {form})")).unwrap();
        let copy = vm.read_copy(value).unwrap();
        vm.eval_source_raw(change).unwrap();
        (vm.reads_as(value, &copy), matches!(copy, ReadCopy::Words(_)))
    }

    #[test]
    fn a_list_reads_as_its_copy_until_it_is_written() {
        let list = "(list 'a :b 1.5 (cons 14 6) nil t)";
        assert_eq!(kept(list, "nil"), (true, true));
        assert_eq!(kept(list, "(setcar (nthcdr 3 v) (cons 14 6))"), (true, true), "an equal pair");
        for change in ["(setcar v 'b)", "(setcdr (nth 3 v) 7)", "(setcdr (nthcdr 5 v) (list nil))", "(setcdr (nthcdr 4 v) nil)", "(setcar (nthcdr 4 v) (list nil))"] {
            assert_eq!(kept(list, change), (false, true), "{change}");
        }
    }

    #[test]
    fn a_string_or_a_vector_is_copied_as_data() {
        assert_eq!(kept("(list :foreground (copy-sequence \"red\"))", "nil"), (true, false));
        assert_eq!(kept("(list :foreground (copy-sequence \"red\"))", "(aset (nth 1 v) 0 ?b)"), (false, false));
        assert_eq!(kept("(vector 1 2)", "(aset v 0 3)"), (false, false));
    }

    #[test]
    fn a_circular_list_has_no_copy() {
        let mut vm = Vm::new();
        let value = vm.eval_source_raw("(let ((v (list 1 2))) (nconc v v))").unwrap();
        assert!(vm.read_copy(value).is_none());
    }
}
