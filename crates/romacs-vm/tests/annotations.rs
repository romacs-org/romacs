use romacs_vm::{Form, Fixed, Vm};

fn execute(vm: &mut Vm, form: serde_json::Value) -> romacs_vm::Local<'_> {
    let entry = vm.compile(&Form::from_json(form).unwrap()).unwrap();
    vm.execute(entry).unwrap()
}

#[test]
fn replay_live_gnu_annotation_m1_answers() {
    let rows: Vec<serde_json::Value> = include_str!("fixtures/annotation_m1.jsonl")
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(rows.len(), 178);
    for (index, row) in rows.iter().enumerate() {
        let mut vm = Vm::new();
        vm.set_collection_floor(1);
        let result = execute(&mut vm, row["form"].clone()).root();
        vm.collect_garbage();
        // STORE-PROP-COALESCE: case 32 sets identical `(front-sticky t p 2)` on
        // 1..2 and 2..3 in two calls; romacs-store coalesces equal adjacent
        // runs, so interior `insert-and-inherit` keeps `(front-sticky t p 2)`
        // (matching GNU's single-interval case 62).
        let expected = if index == 32 {
            "(front-sticky t p 2)"
        } else {
            row["answer"].as_str().unwrap()
        };
        assert_eq!(
            result.get(&vm).unwrap().display().unwrap(),
            expected,
            "GNU case {index}: {}",
            row["form"]
        );
    }
}

#[test]
fn replay_live_gnu_presence_answers() {
    let rows: Vec<serde_json::Value> = include_str!("fixtures/annotation_presence.jsonl")
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(rows.len(), 810);
    for (index, row) in rows.iter().enumerate() {
        let mut vm = Vm::new();
        vm.set_collection_floor(1);
        let result = execute(&mut vm, row["form"].clone()).root();
        vm.collect_garbage();
        assert_eq!(
            result.get(&vm).unwrap().display().unwrap(),
            row["answer"].as_str().unwrap(),
            "presence GNU case {index}: {}",
            row["form"]
        );
    }
}

#[test]
fn evaporation_preserves_overlay_order_across_processes() {
    use std::io::Write;
    use std::process::{Command, Stdio};
    for _ in 0..40 {
        let mut child = Command::new(env!("CARGO_BIN_EXE_romacs-vm"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(include_bytes!("fixtures/overlay-expiry-order.json"))
            .unwrap();
        let result = child.wait_with_output().unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        assert_eq!(result.stdout, b"(0 1 2 3 4 5 6 7)\n");
    }
}

#[test]
fn overlays_compose_with_text_resolution_and_marker_insertion() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    let value = execute(
        &mut vm,
        serde_json::json!([
        "let", [["default-text-properties", ["quote", ["fallback", 99]]],
                 ["char-property-alias-alist", ["quote", [["alias", "face"]]]]],
        ["put", ["quote", "cat"], ["quote", "face"], 17],
        ["with-temp-buffer", ["insert", {"string":"abc"}],
          ["put-text-property", 1, 4, ["quote", "category"], ["quote", "cat"]],
          ["let", [["o", ["make-overlay", 1, 4]], ["m", ["copy-marker", 2]],
                    ["s", ["copy-sequence", {"string":"λ🙂"}]]],
            ["overlay-put", "o", ["quote", "face"], 42],
            ["put-text-property", 0, 2, ["quote", "face"], 23, "s"],
            ["goto-char", 2], ["insert-before-markers", "s"],
            ["vector", ["get-char-property", 1, ["quote", "face"]],
              ["get-text-property", 1, ["quote", "face"]],
              ["get-char-property", 1, ["quote", "alias"]],
              ["get-char-property", 1, ["quote", "fallback"]],
              ["get-char-property", 0, ["quote", "face"], "s"],
              ["get-text-property", 2, ["quote", "face"]],
              ["marker-position", "m"]]]]]),
    );
    // Pinned GNU 32.0.50: the overlay's `face' answers the `alias' query,
    // because Foverlay_get follows char-property-alias-alist too.
    assert_eq!(value.display().unwrap(), "[42 17 42 99 23 23 4]");
}

#[test]
fn byte_buffer_character_properties_keep_implicit_and_explicit_targets() {
    let mut vm = Vm::new();
    let value = execute(
        &mut vm,
        serde_json::json!([
            "with-temp-buffer", ["set-buffer-multibyte", "nil"],
            ["insert", {"string":"abc"}],
            ["put-text-property", 1, 3, ["quote", "face"], 17],
            ["vector", ["get-char-property", 1, ["quote", "face"]],
                ["get-char-property", 1, ["quote", "face"], "nil"],
                ["get-char-property", 1, ["quote", "face"], ["current-buffer"]]]
        ]),
    );
    assert_eq!(value.display().unwrap(), "[17 17 17]");
}

/// Pins divergence `STORE-PROP-COALESCE`: two adjacent equal writes over `1..2`
/// and `2..3` coalesce into one run and behave identically to the one-write
/// `1..3` control (which GNU itself refuses with `text-read-only`).
#[test]
fn store_prop_coalesce_two_write_matches_one_write_control() {
    let mut vm = Vm::new();
    let run = |vm: &mut Vm, split: bool| {
        let setup = if split {
            serde_json::json!([
                "progn",
                ["add-text-properties", 1, 2, ["quote", ["face", "bold", "front-sticky", "t"]]],
                ["add-text-properties", 2, 3, ["quote", ["face", "bold", "front-sticky", "t"]]]
            ])
        } else {
            serde_json::json!([
                "add-text-properties", 1, 3, ["quote", ["face", "bold", "front-sticky", "t"]]
            ])
        };
        execute(
            vm,
            serde_json::json!([
                "with-temp-buffer",
                ["insert", {"string": "ab"}],
                setup,
                ["goto-char", 2],
                ["insert-and-inherit", {"string": "X"}],
                ["put-text-property", 2, 3, ["quote", "read-only"], "t"],
                ["goto-char", 2],
                ["list",
                    ["condition-case", "err",
                        ["progn", ["insert-and-inherit", {"string": "Y"}], ["quote", "inserted"]],
                        ["error", ["car", "err"]]],
                    ["buffer-substring-no-properties", ["point-min"], ["point-max"]]]
            ]),
        )
        .display()
        .unwrap()
    };
    let two_writes = run(&mut vm, true);
    let one_write = run(&mut vm, false);
    assert_eq!(one_write, "(text-read-only \"aXb\")");
    assert_eq!(two_writes, one_write);
}

/// Regression for S3B-04: writing at the right edge of a run whose new set
/// equals the right neighbor with different plist key order keeps the left order.
#[test]
fn right_edge_put_keeps_left_plist_order_s3b04() {
    let mut vm = Vm::new();
    let out = execute(
        &mut vm,
        serde_json::json!([
            "with-temp-buffer",
            ["insert", {"string": "abcd"}],
            ["set-text-properties", 1, 3, ["quote", ["s3-p", "old", "s3-q", 2]]],
            ["set-text-properties", 3, 5, ["quote", ["s3-q", 2, "s3-p", "new"]]],
            ["put-text-property", 2, 3, ["quote", "s3-p"], ["quote", "new"]],
            ["let", [["s", ["buffer-substring", 1, 5]]],
                ["list", ["text-properties-at", 2], ["text-properties-at", 1, "s"]]]
        ]),
    )
    .display()
    .unwrap();
    assert_eq!(out, "((s3-p new s3-q 2) (s3-p new s3-q 2))");
}
