//! Which functions a lookup runs in place, and in how much room. One in too
//! much room, or left to Lisp, still answers right, at several times the cost.
use super::in_place::{Room, Way};

#[test]
fn compiled_reads_run_in_place_and_the_rest_in_lisp() {
    let mut vm = crate::Vm::new();
    let mut room = |body: &str| {
        let made = vm.eval_source_raw(&format!("(defun outside (a) a) (defun same (a b) {body}) (let ((key '(1 2))) (same key key)) #'same"));
        match vm.way(made.unwrap(), 2) {
            Way::InPlace(room, _) => Some(room),
            _ => None,
        }
    };
    for (body, expected) in [
        ("(equal (cdr a) (cdr b))", Some(Room::R16)),
        ("(if (cdr a) (equal (cdr a) (cdr b)) (equal (car a) (car b)))", Some(Room::R32)),
        ("(if (consp a) (and (consp b) (equal (car a) (car b)) (equal (cdr a) (cdr b))) (equal a b))", Some(Room::R64)),
        ("(equal (outside a) (outside b))", None),
        ("(equal (list a) (list b))", None),
        ("(while (not (eq a b)) (equal a b))", None),
    ] {
        assert_eq!(room(body), expected, "{body}");
    }
}
