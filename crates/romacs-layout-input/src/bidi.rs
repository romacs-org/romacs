//! Buffer policy and resolved paragraph bases in logical display bytes.
use crate::TextView;
use std::ops::Range;

/// A snapshot carries changes of base direction and display objects. Direct queries use
/// their borrowed text view for automatic direction, even outside the viewport.
#[derive(Clone, Debug, Default, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct BidiPolicy {
    disabled: bool,
    inhibit_bpa: bool,
    initial: Option<bool>,
    flips: Vec<usize>,
    objects: Vec<Range<usize>>,
}

impl BidiPolicy {
    /// Force a paragraph base. Embedded text can still run the other way.
    #[must_use]
    pub fn fixed(rtl: bool) -> Self {
        Self { initial: Some(rtl), ..Self::default() }
    }

    /// Keep logical order, including for embedded RTL text.
    #[must_use]
    pub fn disabled() -> Self {
        Self { disabled: true, ..Self::default() }
    }

    /// Set the buffer's bracket-pairing override.
    #[must_use]
    pub fn with_inhibit_bpa(mut self, inhibit: bool) -> Self {
        self.inhibit_bpa = inhibit;
        self
    }

    /// Isolate the ordered, disjoint display-byte ranges occupied by
    /// strings and other objects in a materialized view.
    #[must_use]
    pub fn with_objects(mut self, objects: impl Iterator<Item = Range<usize>>) -> Self {
        self.objects = objects.collect();
        self
    }

    #[must_use]
    pub fn objects(&self) -> &[Range<usize>] { &self.objects }

    /// Record successive (line start, RTL) pairs in display order.
    #[must_use]
    pub fn for_lines(lines: impl IntoIterator<Item = (usize, bool)>) -> Self {
        let mut policy = Self::default();
        let mut previous = None;
        for (byte, rtl) in lines {
            if previous.is_none() {
                policy.initial = Some(rtl);
            } else if previous != Some(rtl) {
                policy.flips.push(byte);
            }
            previous = Some(rtl);
        }
        policy
    }

    #[must_use]
    pub fn enabled(&self) -> bool { !self.disabled }

    #[must_use]
    pub fn inhibit_bpa(&self) -> bool { self.inhibit_bpa }

    /// The resolved or forced paragraph base, or None for automatic text.
    #[must_use]
    pub fn at(&self, byte: usize) -> Option<bool> {
        self.initial.map(|rtl| rtl ^ (self.flips.partition_point(|&at| at <= byte) % 2 != 0))
    }

    /// Include the paragraph surrounding a direct query's hard line.
    #[must_use]
    pub fn base(&self, view: &dyn TextView, byte: usize) -> Option<bool> {
        if self.disabled { return None; }
        self.at(byte).or_else(|| view.paragraph_rtl(byte))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bases_change_at_display_bytes_including_the_final_empty_line() {
        let bases = BidiPolicy::for_lines([(0, true), (9, true), (14, false), (18, true)]);
        assert_eq!([0, 9, 13, 14, 17, 18].map(|i| bases.at(i)),
            [true, true, true, false, false, true].map(Some));
        assert_eq!(BidiPolicy::default().at(0), None);
        assert!(BidiPolicy::fixed(false).enabled());
        assert!(!BidiPolicy::disabled().enabled());
    }
}
