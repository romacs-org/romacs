#[path = "support/gnu_batch.rs"]
mod gnu_batch;
use romacs_vm::Vm;
include!("support/eval.rs");

#[test]
fn ert_and_json_numeric_formats_are_supported() {
    let mut vm = Vm::new();
    for (source, expected) in [
        (r#"(format "%9s %2d %f" "passed" 1 0.00125)"#, "\"   passed  1 0.001250\""),
        (r#"(format "u%04x" 955)"#, "\"u03bb\""),
        (r#"(format "%d" (+ 1 (* 1099511627776 1099511627776)))"#, "\"1208925819614629174706177\""),
        (r#"(format "%.0f %.0f" 2.5 3.5)"#, "\"2 4\""),
        (r#"(format "%f" -0.0)"#, "\"-0.000000\""),
    ] {
        assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), expected, "{source}");
    }
}
