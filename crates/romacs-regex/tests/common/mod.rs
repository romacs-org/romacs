//! Stress inputs shared by the work and allocation checks.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Case {
    Square(usize),
    Empty,
    Rollback,
    Captures,
    Stars,
    Slots,
    /// The part that bursts counted, or written out.
    Burst(bool),
    Groups,
    Anchored,
    Sparse,
    Longest,
    Branches(bool),
    Refbib(bool),
}

pub const BRANCHES: &str = r"\(a\|b\|ab\)*c";
pub const REFBIB: &str = "\\`\\(\\(.\\|\n\\)+\\)[ \t\n]+\\([^ \t\n]\\)+\\'";
pub const SPARSE: &str = r"\(?:a\|a\)*\(?:a\|a\)*[;,]";

impl Case {
    pub fn input(self) -> (String, String) {
        let nine = || format!(r"\(?:{}\)", r"\(\)".repeat(9));
        match self {
            Self::Square(n) => (format!(r"\(?:\(?:a?\)\{{{n}\}}\)\{{{n}\}}b"), "b".into()),
            Self::Empty => (r"\(?:\(\)\{65535\}\)\{100\}".into(), "a".into()),
            Self::Rollback => (nine() + r"\{50000\}ab\|a", "a".into()),
            Self::Captures => (nine() + r"\{60000\}\|a", "a".into()),
            Self::Stars => (r"\(?:".repeat(63) + "a*" + &r"\)*".repeat(63) + "[bc]", "a".repeat(1024)),
            Self::Slots => ("a*".to_owned() + &"a".repeat(1500) + "x" + &r"\(?:b?\)*".repeat(4000), "a".repeat(2000)),
            Self::Burst(counted) => {
                let burst = if counted { r"\(?:a\|aa\)\{60000\}".to_owned() } else { "a?".repeat(2000) };
                (burst + r"[bd]\|c.*[;,]", "a".repeat(128) + "c" + &"x".repeat(65_536))
            }
            Self::Groups => (r"\(a?\)".repeat(250) + &"a?".repeat(8000) + "[;,]", "a".repeat(64)),
            Self::Anchored => (r"\(?:^\|a\)*[;,]".into(), "a".repeat(1_100_000)),
            Self::Sparse => (SPARSE.into(), "x".repeat(1 << 20) + &"a".repeat(4096)),
            Self::Longest => (r"\(a\)\|\(\(?:a\|aa\)*[bd]\)\|\(a+\)".into(), "a".repeat(8192)),
            Self::Branches(hit) => (BRANCHES.into(), "ab".repeat(1 << 19) + if hit { "c" } else { "" }),
            Self::Refbib(hit) => (REFBIB.into(), "a\nbb".repeat(1 << 18) + if hit { "\txy" } else { "\txy " }),
        }
    }

    pub fn bounds(self, len: usize) -> (usize, usize) {
        if self == Self::Sparse { (len, 0) } else { (0, len) }
    }
}
