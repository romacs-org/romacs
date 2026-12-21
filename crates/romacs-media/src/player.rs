//! Single-owner libmpv client. Once rendering starts only asynchronous
//! commands, property observations and nonblocking events may share its thread.
use libloading::Library;
use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::ptr::{null, null_mut};

type Handle = *mut c_void;
type Text = *const c_char;
type Callback = extern "C" fn(Handle);
type Wake = Box<dyn Fn() + Send + Sync>;

// ABI from mpv/client.h and mpv/render.h, major 2. Only read the
// documented prefixes of the event payloads.
#[repr(C)]
struct Event {
    id: c_int,
    error: c_int,
    token: u64,
    data: Handle,
}

#[repr(C)]
struct EndFile {
    reason: c_int,
    error: c_int,
}

#[repr(C)]
struct Property {
    name: Text,
    format: c_int,
    data: Handle,
}

#[repr(C)]
struct Param(c_int, Handle);

const END: Param = Param(0, null_mut());

fn library_name() -> &'static str {
    if cfg!(target_os = "macos") {
        ["/opt/homebrew/lib/libmpv.2.dylib", "/usr/local/lib/libmpv.2.dylib"]
            .into_iter()
            .find(|path| std::path::Path::new(path).is_file())
            .unwrap_or("libmpv.2.dylib")
    } else {
        "libmpv.so.2"
    }
}

macro_rules! bindings {
    ($($name:ident ($($arg:ty),*) $(-> $ret:ty)?;)+) => {
        struct Api {
            // SAFETY: UNSAFE(no libmpv bindings). C ABI types as declared by major 2.
            $($name: unsafe extern "C" fn($($arg),*) $(-> $ret)?,)+
            _library: Library,
        }

        impl Api {
            fn load() -> Result<Self, String> {
                let name = library_name();
                // SAFETY: UNSAFE(no safe optional mpv bindings in workspace). Trust installed
                // libmpv major 2. Signatures below match its ABI and Api owns the library.
                unsafe {
                    let library = Library::new(name).map_err(|e| format!("Install libmpv ({name}): {e}"))?;
                    Ok(Self {
                        $($name: *library.get(stringify!($name).as_bytes()).map_err(|e| e.to_string())?,)+
                        _library: library,
                    })
                }
            }
        }
    };
}

bindings! {
    mpv_create() -> Handle;
    mpv_initialize(Handle) -> c_int;
    mpv_set_option_string(Handle, Text, Text) -> c_int;
    mpv_set_wakeup_callback(Handle, Callback, Handle);
    mpv_observe_property(Handle, u64, Text, c_int) -> c_int;
    mpv_command_async(Handle, u64, *const Text) -> c_int;
    mpv_error_string(c_int) -> Text;
    mpv_wait_event(Handle, f64) -> *const Event;
    mpv_render_context_create(*mut Handle, Handle, *mut Param) -> c_int;
    mpv_render_context_set_update_callback(Handle, Callback, Handle);
    mpv_render_context_update(Handle) -> u64;
    mpv_render_context_render(Handle, *mut Param) -> c_int;
    mpv_render_context_free(Handle);
    mpv_terminate_destroy(Handle);
}

impl Api {
    fn check(&self, code: c_int) -> Result<(), String> {
        if code >= 0 {
            return Ok(());
        }
        // SAFETY: UNSAFE(no safe binding for mpv error lookup). The returned string is static and nul-terminated.
        let message = unsafe { CStr::from_ptr((self.mpv_error_string)(code)) };
        Err(format!("libmpv: {}", message.to_string_lossy()))
    }
}

pub(crate) enum Notice {
    Reply(u64, Result<(), String>),
    TrackError(String),
}

const KEYS: &[&str] = &[
    "time-pos",
    "duration",
    "pause",
    "volume",
    "speed",
    "eof-reached",
    "playlist-pos",
    "media-title",
    "dwidth",
    "dheight",
    "vid",
    "aid",
    "sid",
    "current-tracks/audio/lang",
    "current-tracks/sub/lang",
];

#[derive(PartialEq)]
enum Replay {
    Seeking(u64),
    Resuming(u64),
}

pub(crate) struct Player {
    api: Api,
    handle: Handle,
    renderer: Handle,
    wake: Box<Wake>,
    values: [Option<String>; KEYS.len()],
    replay: Option<Replay>,
}

extern "C" fn notify(data: Handle) {
    // SAFETY: UNSAFE(no safe binding for mpv C callback). Both registrations borrow the same stable,
    // Sync closure through teardown. Only shared access from foreign threads.
    let wake = unsafe { &*data.cast::<Wake>() };
    wake();
}

impl Player {
    /// Wake must be nonblocking and must never call back into mpv.
    pub(crate) fn new(wake: impl Fn() + Send + Sync + 'static) -> Result<Self, String> {
        let api = Api::load()?;
        // SAFETY: UNSAFE(no safe binding for mpv constructor). No arguments, successful creation transfers ownership.
        let handle = unsafe { (api.mpv_create)() };
        if handle.is_null() {
            return Err("libmpv: could not create player".into());
        }
        let mut player = Self {
            api,
            handle,
            renderer: null_mut(),
            wake: Box::new(Box::new(wake)),
            values: Default::default(),
            replay: None,
        };
        player.initialize()?;
        Ok(player)
    }

    fn initialize(&mut self) -> Result<(), String> {
        let api = &self.api;
        let wake = std::ptr::from_ref(&*self.wake).cast_mut().cast();
        let mut params = [Param(1, c"sw".as_ptr().cast_mut().cast()), END];
        // SAFETY: UNSAFE(no safe binding for mpv initialization). Unique fresh handle, static C strings,
        // terminated params and stable boxed callback live through their last uses.
        unsafe {
            for (name, value) in [
                (c"config", c"no"),
                (c"load-scripts", c"no"),
                (c"osc", c"no"),
                (c"idle", c"yes"),
                (c"keep-open", c"yes"),
                (c"vo", c"libmpv"),
            ] {
                api.check((api.mpv_set_option_string)(self.handle, name.as_ptr(), value.as_ptr()))?;
            }
            // Fast swscale substantially reduces CPU work for software RGBA.
            // Older builds may lack either option. Keep their default scaler.
            let option = api.mpv_set_option_string;
            if option(self.handle, c"sws-fast".as_ptr(), c"yes".as_ptr()) >= 0 {
                option(self.handle, c"sws-allow-zimg".as_ptr(), c"no".as_ptr());
            }
            api.check((api.mpv_initialize)(self.handle))?;
            (api.mpv_set_wakeup_callback)(self.handle, notify, wake);
            for (index, key) in KEYS.iter().enumerate() {
                let key = CString::new(*key).map_err(|e| e.to_string())?;
                api.check((api.mpv_observe_property)(self.handle, index as u64, key.as_ptr(), 1))?;
            }
            let mut context = null_mut();
            api.check((api.mpv_render_context_create)(
                &raw mut context,
                self.handle,
                params.as_mut_ptr(),
            ))?;
            self.renderer = context;
            (api.mpv_render_context_set_update_callback)(context, notify, wake);
        }
        Ok(())
    }

    pub(crate) fn replaying(&self) -> bool {
        self.replay.is_some()
    }

    pub(crate) fn command(&mut self, id: u64, args: &[&str]) -> Result<(), String> {
        if args == ["cycle", "pause"]
            && self.property("eof-reached").as_deref() == Some("yes")
            && self.property("pause").as_deref() == Some("yes")
        {
            self.submit(id, &["seek", "0", "absolute"])?;
            self.replay = Some(Replay::Seeking(id));
            return Ok(());
        }
        self.submit(id, args)
    }

    fn complete(&mut self, id: u64, result: Result<(), String>) -> Option<Result<(), String>> {
        if self.replay == Some(Replay::Seeking(id)) && result.is_ok() {
            if let Err(error) = self.submit(id, &["set", "pause", "no"]) {
                self.replay = None;
                return Some(Err(error));
            }
            self.replay = Some(Replay::Resuming(id));
            return None;
        }
        if matches!(self.replay, Some(Replay::Seeking(n) | Replay::Resuming(n)) if n == id) {
            self.replay = None;
        }
        Some(result)
    }

    fn submit(&mut self, id: u64, args: &[&str]) -> Result<(), String> {
        if args.is_empty() {
            return Err("missing mpv command".into());
        }
        let args = args
            .iter()
            .map(|s| CString::new(*s))
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())?;
        let pointers: Vec<_> = args.iter().map(|s| s.as_ptr()).chain([null()]).collect();
        // SAFETY: UNSAFE(no safe binding for mpv async command). mpv copies the null-terminated array
        // and its C strings before returning. The handle is live and initialized.
        let result = unsafe { (self.api.mpv_command_async)(self.handle, id, pointers.as_ptr()) };
        self.api.check(result)
    }

    pub(crate) fn property(&self, key: &str) -> Option<String> {
        self.values[KEYS.iter().position(|k| *k == key)?].clone()
    }

    /// Drain all events before sleeping again. Each true result needs render or skip.
    pub(crate) fn poll(&mut self, mut notify: impl FnMut(Notice) -> Result<(), String>) -> Result<bool, String> {
        // SAFETY: UNSAFE(no safe binding for mpv event queue). Sole consumer, zero timeout. Copy each
        // event before waiting again. Payload type follows its tag, format 1
        // gives char**; mpv owns all fields until the next wait.
        unsafe {
            loop {
                let event = &*(self.api.mpv_wait_event)(self.handle, 0.);
                match event.id {
                    0 => break,
                    1 => return Err("libmpv shut down".into()),
                    5 => {
                        let id = event.token;
                        if let Some(result) = self.complete(id, self.api.check(event.error)) {
                            notify(Notice::Reply(id, result))?;
                        }
                    }
                    7 => {
                        let end = &*event.data.cast::<EndFile>();
                        if end.reason == 4 && let Err(reason) = self.api.check(end.error) {
                            notify(Notice::TrackError(reason))?;
                        }
                    }
                    22 => {
                        let prop = &*event.data.cast::<Property>();
                        let index = usize::try_from(event.token).map_err(|e| e.to_string())?;
                        self.values[index] = (prop.format == 1)
                            .then(|| CStr::from_ptr(*prop.data.cast::<Text>()).to_string_lossy().into_owned());
                    }
                    24 => return Err("libmpv event queue overflow".into()),
                    _ => {}
                }
            }
            Ok((self.api.mpv_render_context_update)(self.renderer) & 1 != 0)
        }
    }

    pub(crate) fn skip(&mut self) -> Result<(), String> {
        let mut skip: c_int = 1;
        let mut params = [Param(13, (&raw mut skip).cast()), END];
        // SAFETY: UNSAFE(no safe binding for mpv frame skip). Live context, terminated parameters with
        // SKIP_RENDERING set, hence no output surface required.
        let result = unsafe { (self.api.mpv_render_context_render)(self.renderer, params.as_mut_ptr()) };
        self.api.check(result)
    }

    pub(crate) fn render(&mut self, width: u32, height: u32, mut stride: usize, rgba: &mut [u8]) -> Result<(), String> {
        let len = frame_bytes(width, height, stride, rgba)?;
        let mut size = [width, height];
        let mut params = [
            Param(17, size.as_mut_ptr().cast()),
            Param(18, c"rgb0".as_ptr().cast_mut().cast()),
            Param(19, (&raw mut stride).cast()),
            Param(20, rgba.as_mut_ptr().cast()),
            END,
        ];
        // SAFETY: UNSAFE(no safe binding for mpv software render). Positive int dimensions and a
        // checked writable aligned target, including final row padding. mpv
        // consumes all parameters synchronously on the sole render thread.
        let result = unsafe { (self.api.mpv_render_context_render)(self.renderer, params.as_mut_ptr()) };
        self.api.check(result)?;
        // rgb0 has unspecified padding. Romacs consumes premultiplied RGBA.
        for pixel in rgba[..len].chunks_exact_mut(4) {
            pixel[3] = 255;
        }
        Ok(())
    }
}

fn frame_bytes(width: u32, height: u32, stride: usize, rgba: &[u8]) -> Result<usize, String> {
    let len = stride.checked_mul(height as usize);
    if width == 0
        || height == 0
        || c_int::try_from(height).is_err()
        || c_int::try_from(stride).is_err()
        || stride / 4 < width as usize
        || !stride.is_multiple_of(4)
        || !rgba.as_ptr().addr().is_multiple_of(4)
    {
        return Err("invalid mpv frame geometry or alignment".into());
    }
    len.filter(|&n| n <= rgba.len())
        .ok_or_else(|| "short mpv frame buffer".into())
}

impl Drop for Player {
    fn drop(&mut self) {
        // SAFETY: UNSAFE(no safe binding for mpv teardown). Unique owner. Free renderer first and
        // synchronously join the core before dropping the callback and library.
        unsafe {
            if !self.renderer.is_null() {
                (self.api.mpv_render_context_free)(self.renderer);
            }
            (self.api.mpv_terminate_destroy)(self.handle);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::frame_bytes;

    #[test]
    fn sw_requires_aligned_pixels_and_even_the_final_rows_padding() {
        #[repr(align(64))]
        struct Frame([u8; 128]);
        let frame = Frame([0; 128]);
        let data = &frame.0;
        assert_eq!(frame_bytes(15, 2, 64, data), Ok(128));
        assert!(frame_bytes(15, 2, 64, &data[..124]).is_err());
        assert!(frame_bytes(15, 1, 64, &data[1..]).is_err());
        assert!(frame_bytes(15, 2, 61, data).is_err());
        assert!(frame_bytes(17, 2, 64, data).is_err());
        assert!(frame_bytes(0, 2, 64, data).is_err());
        assert!(frame_bytes(1, u32::MAX, usize::MAX, data).is_err());
    }
}
