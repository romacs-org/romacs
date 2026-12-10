//! Owned native transport payloads, independent of evaluator values.

pub use independent::*;

mod independent {
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum FrontendKey {
        Character(char),
        Keysym(u32),
    }
}
