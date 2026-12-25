//! The merge redisplay paints with ([`LiveView`]): inheritance, remapping,
//! aliases, `reset` and stepwise heights. Its faces are defined as romacs-vm
//! reads them from the live lface vectors: one attribute at a time, `default`
//! reset last, and the names a remapping mentions known before it binds.

mod common;

use common::*;
use romacs_face::remap::parse_face_ref;
use romacs_face::{
    Attribute as A, Attrs, Base, BoundedDatum, Datum, FaceDef, FaceError, LiveView, Remap, Slot,
};

/// Every attribute absolute, over a default of HEIGHT. The underline is on,
/// so a default face that fails to reset it shows.
fn base(height: i64) -> Base {
    let mut def = FaceDef::default();
    set_all(
        &mut def,
        "base",
        &format!(
            r#"(:family "Mono" :foundry "x" :width normal :height {height} :weight normal
            :slant normal :underline t :overline nil :extend nil :strike-through nil :box nil
            :inverse-video nil :foreground "white" :background "black" :stipple nil)"#
        ),
    );
    Base::new(def.attrs().clone()).expect("absolute base")
}

fn set_all(def: &mut FaceDef, face: &str, plist: &str) {
    for pair in d(plist).as_list().unwrap().chunks(2) {
        def.set(
            face,
            symbol(&pair[0]),
            &BoundedDatum::new(&pair[1]).unwrap(),
        )
        .unwrap();
    }
}

/// An unremapped view over a default of HEIGHT, showing FACES: each a name
/// and its attribute plist.
fn live(height: i64, faces: &[(&str, &str)]) -> LiveView {
    let mut view = LiveView::new(&base(height));
    for (name, plist) in [("default", "nil")].iter().chain(faces) {
        let mut def = FaceDef::default();
        set_all(&mut def, name, plist);
        if *name == "default" {
            def.reset_default();
        }
        view.define((*name).into(), Some(def));
    }
    view.bind(&Remap::empty()).unwrap();
    view
}

fn remap(view: &mut LiveView, alist: &str) -> Result<(), FaceError> {
    view.bind(&Remap::from_alist(&d(alist)).unwrap())
}

/// What the reference REFERENCE sets, with nothing under it.
fn effective(view: &LiveView, reference: &str) -> Attrs {
    view.effective_ref(&parse_face_ref(&d(reference)).unwrap())
}

fn specified(attrs: &Attrs) -> Vec<(A, Datum)> {
    A::ALL
        .into_iter()
        .filter(|a| !matches!(attrs.get(*a), Slot::Unspecified))
        .map(|a| (a, attrs_get(attrs, a)))
        .collect()
}

fn expected(plist: &str) -> Vec<(A, Datum)> {
    let plist = d(plist);
    let mut pairs: Vec<_> = plist
        .as_list()
        .unwrap()
        .chunks(2)
        .map(|kv| (A::from_keyword(symbol(&kv[0])).unwrap(), kv[1].clone()))
        .collect();
    pairs.sort_by_key(|(a, _)| *a);
    pairs
}

struct Case {
    name: &'static str,
    faces: &'static [(&'static str, &'static str)],
    remap: &'static str,
    reference: &'static str,
    sets: &'static str,
}

/// xfaces.c `merge_face_ref`'s answers, but for the last case: an anonymous
/// face's own attributes win wherever its `:inherit` stands.
const MERGES: &[Case] = &[
    Case {
        name: "a text scale reaches a face inheriting a remapped one",
        faces: &[
            ("a", "(:inherit b :height 1.2)"),
            ("b", r#"(:foreground "red" :height 1.5)"#),
        ],
        remap: r#"((default :height 2.0 default) (b (:foreground "blue") b))"#,
        reference: "a",
        sets: r#"(:height 1.7999999999999998 :foreground "blue")"#,
    },
    Case {
        name: "a remapped parent replaces what the child inherits",
        faces: &[
            ("p", r#"(:weight bold :foreground "black")"#),
            ("child", "(:inherit p :slant italic)"),
        ],
        remap: r#"((p :foreground "green" p))"#,
        reference: "child",
        sets: r#"(:slant italic :foreground "green")"#,
    },
    Case {
        name: "the first face of a remapping wins",
        faces: &[
            ("x", r#"(:foreground "x")"#),
            ("p", r#"(:foreground "p" :background "pb")"#),
            ("q", r#"(:foreground "q" :background "qb" :underline t)"#),
        ],
        remap: "((x p q))",
        reference: "x",
        sets: r#"(:underline t :foreground "p" :background "pb")"#,
    },
    Case {
        name: "a remapping without its own face replaces it",
        faces: &[
            ("x", r#"(:foreground "x" :weight bold)"#),
            ("q", r#"(:background "qb")"#),
        ],
        remap: "((x . q))",
        reference: "x",
        sets: r#"(:background "qb")"#,
    },
    Case {
        name: "an anonymous face inherits a list, its first face winning",
        faces: &[
            ("p", r#"(:foreground "p")"#),
            ("q", r#"(:foreground "q" :slant italic)"#),
        ],
        remap: "nil",
        reference: "(:height 1.25 :inherit (p q))",
        sets: r#"(:height 1.25 :slant italic :foreground "p")"#,
    },
    Case {
        name: "a list of references, an old-style colour last",
        faces: &[("p", r#"(:foreground "p")"#), ("q", r#"(:background "q")"#)],
        remap: "nil",
        reference: r#"((:foreground "anon") p q (foreground-color . "old"))"#,
        sets: r#"(:foreground "anon" :background "q")"#,
    },
    Case {
        name: "both old-style colours",
        faces: &[],
        remap: "nil",
        reference: r#"((foreground-color . "ink") (background-color . "paper"))"#,
        sets: r#"(:foreground "ink" :background "paper")"#,
    },
    Case {
        name: "a filter no window has chosen adds nothing",
        faces: &[("p", r#"(:foreground "p")"#)],
        remap: r#"((p (:filtered (:window param t) (:foreground "filtered")) p))"#,
        reference: "p",
        sets: r#"(:foreground "p")"#,
    },
    Case {
        name: "a remapping back to the inheriting face stops there",
        faces: &[
            ("a", "(:inherit b :weight bold)"),
            ("b", r#"(:foreground "red")"#),
        ],
        remap: "((b a))",
        reference: "a",
        sets: "(:weight bold)",
    },
    Case {
        name: "an attribute before :inherit still wins",
        faces: &[("blue", r#"(:foreground "blue")"#)],
        remap: "nil",
        reference: r#"(:foreground "red" :inherit blue)"#,
        sets: r#"(:foreground "red")"#,
    },
];

#[test]
fn references_merge_through_inheritance_and_remapping() {
    for case in MERGES {
        let mut view = live(100, case.faces);
        remap(&mut view, case.remap).unwrap();
        assert_eq!(
            specified(&effective(&view, case.reference)),
            expected(case.sets),
            "{}",
            case.name
        );
    }
}

/// Parents merge before a face's own height and each step over an absolute
/// height truncates, as GNU's C does. Multiplying the scales first gives 236
/// for `kid` and 254 for `chain` over 113.
#[test]
fn heights_truncate_at_each_step_over_the_default() {
    let faces = [
        ("absolute", "(:height 105)"),
        ("relative", "(:height 1.5)"),
        ("kid", "(:height 1.5 :inherit (relative absolute))"),
        ("chain", "(:height 1.5 :inherit relative)"),
        ("fraction", "(:height 1.15 :inherit chain)"),
    ];
    for (default, realized) in [
        (100, [150, 235, 225, 258]),
        (113, [169, 235, 253, 290]),
        (97, [145, 235, 217, 249]),
        (120, [180, 235, 270, 310]),
    ] {
        let view = live(default, &faces);
        for ((face, alone), height) in [
            ("relative", Datum::Float(1.5)),
            ("kid", Datum::Int(235)),
            ("chain", Datum::Float(2.25)),
            ("fraction", Datum::Float(2.5875)),
        ]
        .into_iter()
        .zip(realized)
        {
            let reference = parse_face_ref(&d(face)).unwrap();
            let height = Datum::Int(height);
            assert_eq!(attrs_get(&view.effective_ref(&reference), A::Height), alone);
            assert_eq!(
                attrs_get(&view.realize_ref(&reference), A::Height),
                height,
                "a reference to {face} over {default}"
            );
            assert_eq!(
                attrs_get(&view.realize(face), A::Height),
                height,
                "{face} over {default}"
            );
        }
    }
}

/// A `:filtered` remapping is its face where the window's parameter is the
/// filter's value and nothing elsewhere (xfaces.c `filter_face_ref`,
/// `evaluate_face_filter`), and names the parameter it tests.
#[test]
fn a_filtered_remapping_follows_the_window() {
    let remap = Remap::from_alist(&d(
        "((default (:filtered (:window wide t) (:height 2.0)) default))",
    ))
    .unwrap();
    let parameters = remap.filter_parameters();
    assert_eq!(
        parameters.iter().map(|p| &**p).collect::<Vec<_>>(),
        ["wide"]
    );
    let height = |matches: &dyn Fn(&str, &Datum) -> bool| {
        let mut view = live(100, &[]);
        view.bind(&remap.for_window(matches)).unwrap();
        attrs_get(&view.realize("default"), A::Height)
    };
    assert_eq!(
        height(&|name, value| name == "wide" && *value == Datum::T),
        Datum::Int(200)
    );
    assert_eq!(height(&|_, _| false), Datum::Int(100));
}

/// `default` and `mode-line` remapped onto faces that inherit them, as
/// solaire-mode does: the inheritance leads back to the remapped face, which
/// is no loop.
#[test]
fn a_face_can_be_remapped_onto_one_inheriting_it() {
    let mut view = live(
        113,
        &[
            ("default", r#"(:height 120 :foreground "white")"#),
            ("solaire", r##"(:inherit default :background "#111111")"##),
            ("mode-line", "(:weight bold)"),
            ("mode-line-inactive", "(:inherit mode-line :slant italic)"),
        ],
    );
    remap(
        &mut view,
        "((default solaire) (mode-line . mode-line-inactive))",
    )
    .unwrap();
    let default = view.realize("default");
    assert_eq!(attrs_get(&default, A::Background), d(r##""#111111""##));
    let mode_line = view.realize("mode-line");
    assert_eq!(attrs_get(&mode_line, A::Weight), d("bold"));
    assert_eq!(attrs_get(&mode_line, A::Slant), d("italic"));
}

/// An alias and its face are one remapping key, the first entry winning, and
/// entries that remap onto each other are refused with the view as it was.
#[test]
fn a_rejected_remapping_leaves_the_view_as_it_was() {
    let mut view = live(113, &[("a", "(:height 123)"), ("b", "(:inherit a)")]);
    view.alias("old".into(), "a".into());
    remap(&mut view, "((old (:weight bold) b) (a (:weight light)))").unwrap();
    let shown = view.realize("a");
    assert_eq!(attrs_get(&shown, A::Weight), d("bold"));
    assert_eq!(attrs_get(&shown, A::Height), d("123"));
    assert_eq!(view.realize("old"), shown);

    let cycle = ["a", "b", "a"].map(str::to_owned).to_vec();
    assert_eq!(
        remap(&mut view, "((a b) (b old))"),
        Err(FaceError::InheritanceCycle { cycle })
    );
    assert_eq!(view.realize("a"), shown);
}

#[test]
fn aliases_resolve_in_inheritance_lookup_and_remapping() {
    let mut view = live(
        113,
        &[
            ("real", r#"(:foreground "green")"#),
            ("kid", "(:inherit old)"),
        ],
    );
    view.alias("old".into(), "older".into());
    view.alias("older".into(), "real".into());
    let kid = view.realize("kid");
    assert_eq!(attrs_get(&kid, A::Foreground), d(r#""green""#));
    assert!(view.contains("old"), "an alias of a face is a face");
    remap(&mut view, "((old (:weight bold) old))").unwrap();
    assert_eq!(attrs_get(&view.realize("real"), A::Weight), d("bold"));
    assert_eq!(attrs_get(&effective(&view, "old"), A::Weight), d("bold"));
}

#[test]
fn an_undefined_parent_is_skipped() {
    let view = live(
        113,
        &[
            ("blue", r#"(:foreground "blue")"#),
            ("kid", "(:inherit (missing blue) :weight bold)"),
        ],
    );
    let kid = view.realize("kid");
    assert_eq!(attrs_get(&kid, A::Weight), d("bold"));
    assert_eq!(attrs_get(&kid, A::Foreground), d(r#""blue""#));
}

/// `elisp-shadowed-variable` as bundled: its parent takes the default face's
/// foreground back from what that parent inherits, and keeps the weight.
#[test]
fn a_reset_attribute_is_the_default_face_s() {
    let view = live(
        113,
        &[
            ("default", r##"(:foreground "#2E3436")"##),
            ("use", r##"(:foreground "#0084C8" :weight bold)"##),
            ("bound", "(:slant italic :foreground reset :inherit use)"),
            ("shadowed", "(:inherit bound :underline t)"),
        ],
    );
    let shadowed = view.realize("shadowed");
    assert_eq!(attrs_get(&shadowed, A::Foreground), d(r##""#2E3436""##));
    assert_eq!(attrs_get(&shadowed, A::Weight), d("bold"));
    assert_eq!(attrs_get(&shadowed, A::Slant), d("italic"));
}

#[test]
fn the_default_face_turns_the_base_s_underline_off() {
    let default = live(113, &[]).realize("default");
    assert_eq!(attrs_get(&default, A::Underline), Datum::Nil);
}

/// A chain of 20,000 faces resolves without recursion.
#[test]
fn a_long_inheritance_chain_fits_a_small_stack() {
    let foreground = on_small_stack(|| {
        let mut view = live(113, &[("f0", r#"(:foreground "red")"#)]);
        for i in 1..20_000 {
            let mut def = FaceDef::default();
            set_all(&mut def, "f", &format!("(:inherit f{})", i - 1));
            view.define(format!("f{i}").into(), Some(def));
        }
        attrs_get(&view.realize("f19999"), A::Foreground)
    });
    assert_eq!(foreground, d(r#""red""#));
}

/// What a face vector can hold and a face cannot: a `:height` function is
/// refused, `:font` is ignored, and a dashed family is one name.
#[test]
fn values_a_face_does_not_take_are_refused_or_ignored() {
    let mut def = FaceDef::default();
    let function = d("(lambda (h) (* h 2))");
    let error = def.set("f", ":height", &function).unwrap_err().to_string();
    assert!(error.contains("function heights are not data"), "{error}");
    set_all(&mut def, "f", r#"(:font "ignored-20" :family "Foo-Bar")"#);
    assert_eq!(
        specified(def.attrs()),
        [(A::Family, Datum::string("Foo-Bar"))]
    );
}

/// Faces can come to inherit each other behind `set-face-attribute`'s check
/// (a later `face-alias`, a face vector written directly). Each is merged
/// once.
#[test]
fn faces_inheriting_each_other_are_merged_once() {
    let view = live(
        113,
        &[
            ("a", "(:inherit b :weight bold)"),
            ("b", r#"(:inherit a :foreground "red")"#),
        ],
    );
    let a = view.realize("a");
    assert_eq!(attrs_get(&a, A::Weight), d("bold"));
    assert_eq!(attrs_get(&a, A::Foreground), d(r#""red""#));
}

#[test]
fn an_alias_loop_names_no_face() {
    let mut view = live(113, &[]);
    view.alias("x".into(), "y".into());
    view.alias("y".into(), "x".into());
    assert!(!view.contains("x"));
    assert_eq!(view.realize("x"), view.realize("default"));
}

/// A remapping's heights combine before they meet what is under the face:
/// 105 * 1.69 is 177, where a step at a time gives 136, then 176.
#[test]
fn a_remapping_is_merged_apart_from_what_is_under_it() {
    let mut view = live(105, &[("big", "nil")]);
    remap(&mut view, "((big (:height 1.3) (:height 1.3)))").unwrap();
    assert_eq!(attrs_get(&view.realize("big"), A::Height), d("177"));
}
