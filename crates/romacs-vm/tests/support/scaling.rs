//! Assert how work grows with the size of what it works on: one body run at
//! N and at K*N, its work compared as an exponent or as a slope. The rules
//! are the live harness's (`crates/romacs-vm-gui/harness/scaling_live.py`),
//! for a test that needs no session.
//!
//! The arithmetic and `assess`, which decides how often to measure, take any
//! counter. `assert_scales` panics on their verdict. Only
//! `measure_instructions` and `assert_lisp_scales` read the thread's counter,
//! which Linux alone has.
use std::fmt;

/// Less work than this at N measures the body's overhead, not its growth.
pub const MIN_WORK: u64 = 1_000_000;
/// The largest exponent of work that should be linear: room for n log n.
pub const DEFAULT_BUDGET: f64 = 1.25;
/// Conses kept live before a setup, one measurement each: where the heap
/// puts a body's objects moves its count a little, and the median settles it.
pub const HEAP_OFFSETS: [usize; 3] = [0, 1000, 5000];

/// An exponent this far under its budget needs no second measurement.
const EXPONENT_MARGIN: f64 = 0.05;
/// Nor does a slope under this share of its budget.
const SLOPE_MARGIN: f64 = 0.7;

/// How fast work may grow.
#[derive(Clone, Copy, Debug)]
pub enum Budget {
    /// The largest log(work(K*N) / work(N)) / log(K).
    Exponent(f64),
    /// The most work each further unit of N may add to each of STEPS equal
    /// steps of the body: for work N should not change, where an exponent
    /// moves whenever a fixed cost does.
    Slope { max_per_unit: f64, steps: usize },
}

/// One body's sizes and budget.
#[derive(Clone, Copy, Debug)]
pub struct Spec {
    pub name: &'static str,
    pub n: usize,
    pub k: usize,
    pub budget: Budget,
    pub min_work: u64,
}

impl Spec {
    /// NAME at N and 4N, within `DEFAULT_BUDGET`.
    pub const fn new(name: &'static str, n: usize) -> Self {
        Self { name, n, k: 4, budget: Budget::Exponent(DEFAULT_BUDGET), min_work: MIN_WORK }
    }

    pub const fn budget(self, budget: Budget) -> Self {
        Self { budget, ..self }
    }
}

/// What a spec's measurements say.
#[derive(Clone, Debug, PartialEq)]
pub enum Verdict {
    Pass(Growth),
    /// Measured, and over budget.
    OverBudget(Growth),
    /// Too little work to judge.
    Refused { work: [u64; 2] },
}

/// Work at N and at K*N, and the figure a budget bounds.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Growth {
    pub work: [u64; 2],
    /// The exponent or the slope, whichever the budget names.
    pub figure: f64,
}

#[expect(clippy::cast_precision_loss, reason = "a test's sizes and instruction counts are far below 2^52")]
fn float(n: u64) -> f64 {
    n as f64
}

fn size(n: usize) -> f64 {
    float(n.try_into().expect("a size fits u64"))
}

/// FIGURE to PLACES decimals, as the live harness rounds before it compares.
fn rounded(figure: f64, places: usize) -> f64 {
    format!("{figure:.places$}").parse().expect("formatted finite f64 parses")
}

/// The empirical exponent of SMALL work at N growing to LARGE at K*N.
pub fn exponent(small: u64, large: u64, k: usize) -> f64 {
    (float(large) / float(small)).ln() / size(k).ln()
}

/// What each further unit of N adds to each of STEPS steps, from SMALL work at
/// N to LARGE at K*N.
pub fn slope(small: u64, large: u64, n: usize, k: usize, steps: usize) -> f64 {
    (float(large) - float(small)) / (size(k - 1) * size(n) * size(steps))
}

pub fn median_u64(mut counts: [u64; 3]) -> u64 {
    counts.sort_unstable();
    counts[1]
}

/// Judge WORK, done at N and at K*N, by SPEC.
pub fn evaluate(spec: &Spec, work: [u64; 2]) -> Verdict {
    let [small, large] = work;
    if small < spec.min_work || large == 0 {
        return Verdict::Refused { work };
    }
    let (figure, most) = match spec.budget {
        Budget::Exponent(most) => (rounded(exponent(small, large, spec.k), 3), most),
        Budget::Slope { max_per_unit, steps } => (rounded(slope(small, large, spec.n, spec.k, steps), 2), max_per_unit),
    };
    let growth = Growth { work, figure };
    if figure <= most { Verdict::Pass(growth) } else { Verdict::OverBudget(growth) }
}

/// One measurement settles VERDICT: it is a refusal, or far within BUDGET.
fn settled(budget: Budget, verdict: &Verdict) -> bool {
    match (verdict, budget) {
        (Verdict::Refused { .. }, _) => true,
        (Verdict::Pass(growth), Budget::Exponent(most)) => growth.figure <= most - EXPONENT_MARGIN,
        (Verdict::Pass(growth), Budget::Slope { max_per_unit, .. }) => growth.figure <= max_per_unit * SLOPE_MARGIN,
        (Verdict::OverBudget(_), _) => false,
    }
}

/// Judge SPEC by `measure_at`, the work at a size and a heap offset. One
/// offset settles a clear pass and a refusal. Anything else is judged by the
/// median of all of `HEAP_OFFSETS` at each size.
pub fn assess(spec: &Spec, mut measure_at: impl FnMut(usize, usize) -> u64) -> Verdict {
    let sizes = [spec.n, spec.n * spec.k];
    let [first, second, third] = HEAP_OFFSETS;
    let once = sizes.map(|n| measure_at(n, first));
    let verdict = evaluate(spec, once);
    if settled(spec.budget, &verdict) {
        return verdict;
    }
    let again = [second, third].map(|offset| sizes.map(|n| measure_at(n, offset)));
    evaluate(spec, [0, 1].map(|at| median_u64([once[at], again[0][at], again[1][at]])))
}

/// Panic unless SPEC's work, by `measure_at` as in `assess`, is within budget.
#[track_caller]
pub fn assert_scales(spec: &Spec, measure_at: impl FnMut(usize, usize) -> u64) {
    let verdict = assess(spec, measure_at);
    let line = Line { spec, verdict: &verdict }.to_string();
    assert!(matches!(verdict, Verdict::Pass(_)), "{line}");
    println!("{line}");
}

/// A verdict in words.
struct Line<'a> {
    spec: &'a Spec,
    verdict: &'a Verdict,
}

impl fmt::Display for Line<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let Spec { name, n, k, budget, min_work } = self.spec;
        let kn = n * k;
        let (growth, relation) = match self.verdict {
            Verdict::Refused { work: [small, large] } => {
                return write!(f, "{name}: too little work to judge: work_n={small} at {n}, work_kn={large} at {kn}, least {min_work}");
            }
            Verdict::Pass(growth) => (growth, "within"),
            Verdict::OverBudget(growth) => (growth, "OVER"),
        };
        let Growth { work: [small, large], figure } = growth;
        write!(f, "{name}: work_n={small} at {n}, work_kn={large} at {kn}, ")?;
        match budget {
            Budget::Exponent(most) => write!(f, "exponent {figure} {relation} budget {most}"),
            Budget::Slope { max_per_unit, steps } => {
                write!(f, "slope {figure} {relation} budget {max_per_unit} per unit of N in each of {steps} steps")
            }
        }
    }
}

/// What F returns, and the instructions this thread ran in it. Panics where
/// the thread has no counter: an unmeasured body never passes.
#[cfg(target_os = "linux")]
#[track_caller]
pub fn measure_instructions<T>(f: impl FnOnce() -> T) -> (T, u64) {
    let count = || romacs_vm::host::instruction_count().expect("no instruction counter on this thread");
    let before = count();
    let result = f();
    (result, count() - before)
}

/// Assert how BODY scales in Lisp worlds of its own: each measurement makes a
/// VM, runs SETUP at the size uncounted, collects, then counts BODY with
/// automatic collection held off. A collection BODY asks for marks on this
/// thread, so its instructions count.
#[cfg(target_os = "linux")]
#[track_caller]
pub fn assert_lisp_scales(
    spec: &Spec,
    setup: impl Fn(&mut romacs_vm::Vm, usize),
    body: impl Fn(&mut romacs_vm::Vm, usize),
) {
    assert_scales(spec, |n, offset| {
        let mut vm = lisp_world(offset);
        setup(&mut vm, n);
        run(&mut vm, "(progn (garbage-collect) (setq gc-cons-threshold most-positive-fixnum gc-cons-percentage 1.0))");
        measure_instructions(|| body(&mut vm, n)).1
    });
}

/// A VM with the Lisp prelude and OFFSET conses live.
#[cfg(target_os = "linux")]
fn lisp_world(offset: usize) -> romacs_vm::Vm {
    let mut vm = romacs_vm::Vm::new();
    vm.install_lisp_prelude().expect("the prelude loads");
    vm.set_gc_stress(0);
    vm.set_gc_minor(true);
    vm.set_gc_verify(false);
    vm.set_gc_threads(1);
    run(&mut vm, &format!("(setq scaling--offset (make-list {offset} nil))"));
    vm
}

/// Evaluate SOURCE for its effect.
#[cfg(target_os = "linux")]
#[track_caller]
pub fn run(vm: &mut romacs_vm::Vm, source: &str) {
    if let Err(error) = vm.eval_source(source).map(drop) {
        panic!("{source}: {error}");
    }
}
