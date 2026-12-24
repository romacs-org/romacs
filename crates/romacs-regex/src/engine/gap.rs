//! What a test counts in place of time: the work between two looks for
//! `C-g`. Every loop whose length the pattern, the text or a stack decides
//! says what it does, whether it charges the search for it or not, so a loop
//! that forgets to look shows. Outside tests this is nothing.

/// The steps since the last look, and the most there have been.
#[cfg(test)]
#[derive(Clone, Copy)]
struct Gap {
    since: usize,
    most: usize,
}

#[cfg(test)]
const NONE: [Gap; 2] = [Gap { since: 0, most: 0 }; 2];

#[cfg(test)]
impl Gap {
    fn add(&mut self, work: usize) {
        self.since += work;
        self.most = self.most.max(self.since);
    }
}

#[cfg(test)]
thread_local! {
    /// With and without what filters pass over.
    static GAPS: std::cell::Cell<[Gap; 2]> = const { std::cell::Cell::new(NONE) };
    /// The work the last search has not looked after. The next goes on with
    /// its storage, so many in a row look as one does.
    static OPEN: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    /// The looks left until one says to stop, or 0 for no deadline.
    static LOOKS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// WORK steps, each about a character tested or an instruction run.
#[cfg(not(test))]
#[inline]
pub(super) fn step(_: usize) {}

/// A filter passes over so many cheap BYTES, or pieces of them.
#[cfg(not(test))]
#[inline]
pub(super) fn pass(_: usize) {}

#[cfg(test)]
pub(super) fn step(work: usize) {
    add(work, work);
}

#[cfg(test)]
pub(super) fn pass(bytes: usize) {
    add(bytes, 0);
}

#[cfg(test)]
fn add(all: usize, work: usize) {
    GAPS.with(|gaps| {
        let [mut one, mut other] = gaps.get();
        assert!(LOOKS.get() == 0 || one.since < 1 << 22, "a search forgot to look for C-g");
        one.add(all);
        other.add(work);
        gaps.set([one, other]);
    });
}

/// Somebody has looked.
#[cfg(test)]
pub(crate) fn heard() {
    GAPS.set(GAPS.get().map(|gap| Gap { since: 0, ..gap }));
}

/// What a search, RUN, returns, and the longest gaps until its end: its own,
/// and of the work since the look before it.
#[cfg(test)]
pub(crate) fn during<R>(run: impl FnOnce() -> R) -> (R, [usize; 2]) {
    let before = GAPS.replace([NONE[0], Gap { since: OPEN.get(), most: 0 }]);
    let result = run();
    let gaps = GAPS.get();
    OPEN.set(gaps[1].since);
    // Whoever watches all of it sees the longest.
    GAPS.set([0, 1].map(|i| Gap { most: before[i].most.max(gaps[i].most), ..gaps[i] }));
    (result, gaps.map(|gap| gap.most))
}

/// A quit probe that counts its calls as looks, with a deadline.
#[cfg(test)]
pub(crate) fn look() -> bool {
    heard();
    LOOKS.with(|looks| {
        if looks.get() > 1 { looks.set(looks.get() - 1); }
        looks.get() == 1
    })
}

/// The longest gap while RUN runs, which is told to stop at so many LOOKS.
#[cfg(test)]
pub(crate) fn longest(looks: usize, run: impl FnOnce()) -> usize {
    GAPS.set(NONE);
    OPEN.set(0);
    LOOKS.set(looks);
    run();
    LOOKS.set(0);
    GAPS.get().map(|gap| gap.most).into_iter().max().unwrap_or(0)
}
