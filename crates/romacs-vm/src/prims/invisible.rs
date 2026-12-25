//! GNU xdisp.c `invisible_prop` and `Finvisible_p`.
use super::Value;

defsubr! { name = "invisible-p", gnu = "xdisp.c:30344", effect = Reads,
fn invisible_p(cx, pos: Value) {
    let property = cx.invisible_property(pos)?;
    Ok(match cx.invisible_kind(property)? {
        0 => Value::NIL,
        1 => Value::TRUE,
        _ => Value::integer(2).unwrap(),
    })
}}

#[cfg(test)]
mod tests {
    #[test]
    fn invisible_marker_uses_its_validated_numeric_position() {
        let mut vm = crate::Vm::new();
        let value = vm.eval_source_raw("(with-temp-buffer (insert \"a\") (put-text-property 1 2 'invisible 'hide) (let ((buffer-invisibility-spec t)) (list (invisible-p 1) (condition-case e (invisible-p (copy-marker 1)) (error e)))))").unwrap();
        assert_eq!(vm.display(value).unwrap(), "(t t)");
    }

}
