//! Owned native transport payloads, independent of evaluator values.

pub use independent::*;

mod independent {
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum FrontendKey {
        Character(char),
        Keysym(u32),
    }

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub(crate) struct GuiFrameGeometryHints {
        pub base_width: u32,
        pub base_height: u32,
        pub min_width: u32,
        pub min_height: u32,
        pub width_inc: u32,
        pub height_inc: u32,
    }
}
