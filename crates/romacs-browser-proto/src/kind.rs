/// page u64, url str, viewport, hidden u8, load u32.
pub const OPEN: u16 = 1;
/// page u64, url str, load u32.
pub const NAVIGATE: u16 = 2;
/// page u64, go u8, load u32.
pub const GO: u16 = 3;
/// page u64, viewport.
pub const RESIZE: u16 = 4;
/// page u64, hidden u8.
pub const HIDDEN: u16 = 5;
/// page u64, focused u8.
pub const FOCUS: u16 = 6;
/// page u64, request u64, method str, params str (JSON).
pub const CALL: u16 = 7;
/// page u64.
pub const CLOSE: u16 = 8;
/// No body.
pub const SHUTDOWN: u16 = 9;
/// render node u64, count u32, then count × (fourcc u32, modifier u64).
pub const DISPLAY: u16 = 10;
/// page u64, key u16, mods u8, text str, count u8, then count × str.
pub const KEY: u16 = 11;
/// page u64, text str.
pub const TEXT: u16 = 12;
/// page u64, action (tag u8: 0 move, 1 down and 2 up with button u8
/// and clicks u8, 3 wheel with dx u32 and dy u32, 4 leave), x u32,
/// y u32 (both two's complement), mods u8.
pub const MOUSE: u16 = 13;
/// prompt u64, ok u8, count u16, then count × str.
pub const PROMPT_REPLY: u16 = 14;
/// download u32, action u8 (0 cancel, 1 pause, 2 resume).
pub const DOWNLOAD: u16 = 15;
/// base u64.
pub const POPUP_IDS: u16 = 16;
/// Control v7 software presentation (`Request::SoftwareDisplay`): no body.
pub const SOFTWARE_DISPLAY: u16 = 17;
/// page u64, watched u8.
pub const WATCHED: u16 = 18;
/// Control v9 private page, same body as [`OPEN`].
pub const OPEN_PRIVATE: u16 = 19;

/// Helper: cef version str, chromium version str, api version u32.
/// Sent once, after libcef initialised.
pub const READY: u16 = 20;
/// Helper: page u64, then [`super::PageState`].
pub const STATE: u16 = 21;
/// Helper: page u64, event u8, status i64, load u32.
pub const EVENT: u16 = 22;
/// Helper: request u64, ok u8, result str (JSON, or an error message).
pub const REPLY: u16 = 23;
/// Helper: page u64, itself u8 (it closed itself). The page is gone; its id is free.
pub const CLOSED: u16 = 24;
/// Helper: page u64, prompt u64, then [`super::Ask`] (tag u8 and its fields).
pub const PROMPT: u16 = 25;
/// Helper: page u64, prompt u64. The page no longer waits on it.
pub const PROMPT_GONE: u16 = 26;
/// Helper: page u64, then [`super::Download`].
pub const DOWNLOAD_STATE: u16 = 27;
/// Helper: opener u64, page u64, url str, disposition u8 (0 popup,
/// 1 foreground tab, 2 background tab, 3 new window).
pub const POPUP_OPENED: u16 = 28;
pub const MAILTO: u16 = 29; // Helper: page u64, url str.
/// Control v9 private popup, same body as [`POPUP_OPENED`].
pub const PRIVATE_POPUP_OPENED: u16 = 30;
pub const CONTEXT_MENU: u16 = 31; // Helper: page u64, then ContextMenu.
/// Helper: page u64, navigations u64, error present u8, then failed URL str and code i64 if present.
pub const NAVIGATION: u16 = 32;
pub const DOCUMENT: u16 = 33; // Helper: page u64, document u64.
