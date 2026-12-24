//! What a test counts in place of time: the work between two looks for
//! `C-g`. Every loop whose length the pattern, the text or a stack decides
//! says what it does, whether it charges the search for it or not, so a loop
//! that forgets to look shows. Outside tests this is nothing.

#[cfg(test)]
thread_local! {
    /// The work since the last look, and the most there has been.
    static GAP: std::cell::Cell<(usize, usize)> = const { std::cell::Cell::new((0, 0)) };
    /// The looks left until one says to stop, or 0 for no deadline.
    static LOOKS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// WORK steps, each about a character tested or an instruction run.
#[cfg(not(test))]
#[inline]
pub(super) fn step(_: usize) {}

#[cfg(test)]
pub(super) fn step(work: usize) {
    GAP.with(|gap| {
        let (since, most) = gap.get();
        gap.set((since + work, most.max(since + work)));
        assert!(LOOKS.get() == 0 || since < 1 << 22, "a search forgot to look for C-g");
    });
}

/// A quit probe that counts its calls as looks, with a deadline.
#[cfg(test)]
pub(crate) fn look() -> bool {
    GAP.with(|gap| gap.set((0, gap.get().1)));
    LOOKS.with(|looks| {
        if looks.get() > 1 { looks.set(looks.get() - 1); }
        looks.get() == 1
    })
}

/// The longest gap while RUN runs, which is told to stop at so many LOOKS.
#[cfg(test)]
pub(crate) fn longest(looks: usize, run: impl FnOnce()) -> usize {
    GAP.set((0, 0));
    LOOKS.set(looks);
    run();
    LOOKS.set(0);
    GAP.get().1
}
