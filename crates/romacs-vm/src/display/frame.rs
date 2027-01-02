//! Frame and child-frame snapshots, pane chrome, cursor/style
//! extraction, font selection/alternative/fontset state, and diagnostics.
#[cfg(test)]
use super::{BUSY_COLOR_RESOLUTIONS, FONT_ALTERNATIVE_READS};
use crate::{Result, Value, Vm, data::Object, prim};
use romacs_display_protocol::px;
use romacs_layout_input::{Face, FaceHandle, Style};


impl crate::frame::Frame {
    fn parameter(&self, key: Value) -> Option<Value> {
        self.parameters.iter().find_map(|&(k, v)| (k == key).then_some(v))
    }
}

/// A family name as interned, including the two immediate symbols.
fn alternative_name(names: &[String], symbol: Value) -> Option<&str> {
    match symbol {
        Value::NIL => Some("nil"),
        Value::TRUE => Some("t"),
        _ => names.get(symbol.index_if(7)?.checked_sub(1)?).map(String::as_str),
    }
}

impl Vm {
    /// The selected top-level frame at the start of a host redisplay.
    pub(crate) fn freeze_host_frame(&mut self) -> (std::time::Instant, Result<romacs_layout_input::FrameSnapshot>) {
        // REENTRY(show_peers, clean): no Lisp values are held across peer callbacks
        let native = self.ensure_windows().and_then(|()| self.show_peers()).and_then(|()| self.top_geometry(self.selected_top_frame()));
        let started = crate::host::monotonic();
        let (width, height) = match native {
            Ok(native) => native.host,
            Err(error) => return (started, Err(error)),
        };
        self.redisplay_begin();
        // REENTRY(frame_snapshot, clean): the dimensions and snapshot are plain data.
        (started, self.frame_snapshot(width, height))
    }
    /// `frame_snapshot_once`, and the surviving frame's if a tab caption
    /// deleted that one, as it can even on the first paint: a few times,
    /// for each survivor's captions can do so.
    ///
    /// # Errors
    /// Returns an error if redisplay or conversion of the selected frame
    /// fails, or none survived.
    pub fn frame_snapshot(&mut self, width: u32, height: u32) -> Result<romacs_layout_input::FrameSnapshot> {
        const DELETIONS: u32 = 3;
        self.ensure_windows()?;
        let mut frame = self.selected_root_id();
        // REENTRY(frame_snapshot_once, clean): only a native id and dimensions survive the callbacks
        let mut result = self.frame_snapshot_once(width, height, false);
        for _ in 0..DELETIONS {
            if self.root_size(frame).is_some() { break; }
            let survivor = self.frame(self.selected_top_frame())?;
            let (width, height) = survivor.native.host;
            frame = survivor.id;
            // REENTRY(frame_snapshot_once, clean): only a native id and dimensions survive the callbacks
            result = self.frame_snapshot_once(width, height, false);
        }
        result
    }
    /// Freeze every live leaf and the inactive minibuffer of the selected
    /// frame's top-level frame, its native window WIDTH by HEIGHT; no heap
    /// handles escape. Only the matching `prepare_redisplay_turn` can
    /// mark the hooks prepared. Standalone reads and retries start fresh.
    ///
    /// # Errors
    /// Returns an error if redisplay or conversion of the frame fails, or its
    /// Lisp deletes it.
    pub fn frame_snapshot_once(&mut self, width: u32, height: u32, hooks_prepared: bool) -> Result<romacs_layout_input::FrameSnapshot> {
        self.ensure_windows()?;
        let frame = self.selected_root_id();
        let before = self.top_geometry(self.selected_top_frame())?;
        self.publish_input_wishes()?;
        if !hooks_prepared { self.prepare_redisplay()?; }
        // A setter or native event in a hook supersedes the caller's size.
        let now = self.top_geometry(self.frame_of_id(frame)?)?;
        let (width, height) = if (before.host, before.asked) == (now.host, now.asked) {
            (width, height)
        } else { now.host };
        // REENTRY(frame_snapshot_of, clean): only a native id and dimensions survive the callbacks
        self.frame_snapshot_of(frame, width, height)
    }
    /// Freeze every live leaf and the inactive minibuffer of the top-level
    /// frame whose id is FRAME, its native window WIDTH by HEIGHT. The
    /// snapshot has the size its windows took. The frame is named by its
    /// id, and found again after each step that runs Lisp. It paints in
    /// FRAME's own faces (`painting_frame`), whichever frame is selected.
    ///
    /// # Errors
    /// Returns an error if the frame disappears or its display data cannot be built.
    pub fn frame_snapshot_of(&mut self, frame: u64, width: u32, height: u32) -> Result<romacs_layout_input::FrameSnapshot> {
        self.painting_frame(frame, |vm| vm.frame_snapshot_in(frame, width, height))
    }
    /// `frame_snapshot_of`'s work, with FRAME the painted frame.
    fn frame_snapshot_in(&mut self, frame: u64, width: u32, height: u32) -> Result<romacs_layout_input::FrameSnapshot> {
        let font_alternatives = self.font_alternative_state()?;
        let mut windows = self.frame_window_snapshots(frame, width, height)?;
        // The windows are laid out once more when the pane headers' row
        // took another height than the last.
        let mut pane_headers = self.pane_headers_snapshot(frame, &windows, false)?;
        if self.refit_pane_headers(self.frame_of_id(frame)?, pane_headers.as_ref())? {
            // The first pass ran mode lines and headers, which can resize.
            let (width, height) = self.host_size(frame).ok_or("the frame is gone")?;
            windows = self.frame_window_snapshots(frame, width, height)?;
            pane_headers = self.pane_headers_snapshot(frame, &windows, true)?;
        }
        let mut echo_plate = None;
        let children = self.child_frame_snapshots(frame, &mut echo_plate);
        let (width, height) = self.root_size(frame).ok_or("the frame is gone")?;
        // Child windows measured with their own sizes; the frame's stand.
        self.display_state.width = width;
        self.display_state.height = height;
        let background_alpha = self.frame_background_alpha(self.frame_of_id(frame)?)?;
        let tab_bar = self.tab_bar_snapshot(frame)?;
        let mut chrome = self.pane_chrome(self.frame_of_id(frame)?)?;
        let [caption, glass] = self.busy_badge_colors()?;
        chrome.busy_caption = Some(caption);
        chrome.busy_plate = echo_plate.or(Some((glass, chrome.style.layer_radius)));
        let no_font = self.no_font_display();
        Ok(romacs_layout_input::FrameSnapshot { id: frame, font_selection: self.display_state.font_selection_order, font_alternatives, fontsets: self.fontset_state(), width, height, windows, background_alpha, children: children?, tab_bar, chrome, pane_headers, no_font })
    }
    /// Whether `inhibit-redisplay` holds every redisplay off.
    pub(crate) fn redisplay_inhibited(&mut self) -> Result<bool> {
        let slot = self.known_slot(crate::known::Known::InhibitRedisplay);
        Ok(self.variable_value(slot)? != crate::Value::NIL)
    }
    /// The Lisp a redisplay runs before it reads the windows, in
    /// `redisplay_internal`'s order: `prepare_menu_bars`, then the window
    /// change functions. Each runs only when it has something to do.
    pub(crate) fn prepare_redisplay(&mut self) -> Result<()> {
        if self.redisplay_inhibited()? { return Ok(()); }
        self.run_undeferred_pre_redisplay()?;
        self.run_window_change_functions()
    }
    /// `run_pre_redisplay`, telling the hooks what changed so far, unless
    /// this frame shows an edit before its parse (`defer_parse`). They find
    /// the frame in its default face's cell.
    pub(crate) fn run_undeferred_pre_redisplay(&mut self) -> Result<()> {
        self.follow_default_face()?;
        if self.display_state.parses.deferred() { return Ok(()); }
        self.run_pre_redisplay()?;
        self.display_state.hooked = None;
        Ok(())
    }
    /// Top-level frame FRAME's pane chrome, from its `romacs-pane-radius`,
    /// `romacs-pane-dim` and `romacs-pane-chrome` parameters
    /// (lisp/ui/romacs-chrome.el) and the `romacs-pane-focus` and
    /// `romacs-pane-border` faces' foregrounds: the window with the focus edge
    /// is the active pane's (`active_pane_window`), whether or not the frame
    /// shows pane headers (VM2-PANE-CHROME), while the frame's panes or a
    /// layer anchored to one hold the input focus; otherwise none has it (0,
    /// no window's id), and the focus colour stays for the headers and the
    /// logo. A pane may be lit still (`layer_pane`).
    pub(crate) fn pane_chrome(&mut self, frame: Value) -> Result<romacs_layout_input::FrameChrome> {
        let radius = self.frame_parameter_of(frame, "romacs-pane-radius")?
            .and_then(Value::integer_value).and_then(|r| u32::try_from(r).ok()).unwrap_or(0);
        let dim = self.frame_parameter_of(frame, "romacs-pane-dim")?
            .and_then(|v| self.style_number(v)).unwrap_or(0.0).clamp(0.0, 1.0);
        // The edge and hairline are faces, so they follow every theme and
        // face change; only a frame that asks for pane chrome draws them.
        let drawn = self.frame_parameter_of(frame, "romacs-pane-chrome")?.is_some_and(|v| v != Value::NIL);
        let (focus, border) = if drawn {
            (Some(self.display_face("romacs-pane-focus")?.foreground), Some(self.display_face("romacs-pane-border")?.foreground))
        } else { (None, None) };
        let cursor = self.frame_colour_parameter(frame, "cursor-color")?;
        let style = self.frame_style(frame)?;
        let (owner, focused) = self.active_pane_window(frame)?;
        let selected = if focused { self.window(owner)?.id } else { 0 };
        let lit = if focused { selected } else { self.layer_pane(frame)? };
        let minibuffer = self.window(self.frame(frame)?.minibuffer)?.id;
        Ok(romacs_layout_input::FrameChrome { internal_border: self.host_border(frame), radius, dim, focus, border, cursor, selected, lit, minibuffer, style, ..Default::default() })
    }
    /// FRAME's parameter NAME, if it has one.
    pub(crate) fn frame_parameter_of(&mut self, frame: Value, name: &str) -> Result<Option<Value>> {
        let key = self.intern(name);
        Ok(self.frame(frame)?.parameter(key))
    }
    /// `frame_parameter_of` the parameter K.
    pub(crate) fn frame_parameter_known(&mut self, frame: Value, k: crate::known::Known) -> Result<Option<Value>> {
        let key = self.known_symbol(k);
        Ok(self.frame(frame)?.parameter(key))
    }
    /// WINDOW's cursor in BUFFER, selected and not (xdisp.c
    /// `get_window_cursor_type`): the buffer's `cursor-type`, `t` meaning
    /// the frame's `cursor-type` parameter (a box without one), and for an
    /// unselected window `cursor-in-non-selected-windows`, `t` meaning the
    /// selected kind modified.  A nil `cursor-type` shows none either way.
    pub(super) fn window_cursor_kinds(&mut self, window: Value, buffer: Value) -> Result<romacs_layout_input::CursorKinds> {
        use romacs_layout_input::{CursorKind, CursorKinds};
        let own = self.buffer_variable(buffer, "cursor-type")?;
        if own == Value::NIL {
            return Ok(CursorKinds { selected: CursorKind::None, unselected: CursorKind::None });
        }
        let selected = if own == Value::TRUE {
            if let Some(binding) = self.terminal_binding_for_buffer(buffer)
                && binding.revision.is_some()
                && !binding.away.contains(&window)
            {
                binding.cursor_shape.to_layout_kind()
            } else {
                let frame = self.window(window)?.frame;
                match self.frame_parameter_of(frame, "cursor-type")? {
                    Some(value) => self.specified_cursor(value),
                    None => CursorKind::Box,
                }
            }
        } else {
            self.specified_cursor(own)
        };
        let other = self.buffer_variable(buffer, "cursor-in-non-selected-windows")?;
        Ok(if other == Value::TRUE {
            CursorKinds::modified(selected)
        } else {
            CursorKinds { selected, unselected: self.specified_cursor(other) }
        })
    }
    /// The cursor kind VALUE, a `cursor-type` setting, names.
    fn specified_cursor(&mut self, value: Value) -> romacs_layout_input::CursorKind {
        use romacs_layout_input::CursorKind;
        let (symbol, size) = match self.cons_pair_if(value) {
            Some((symbol, cdr)) => {
                let Some(size) = cdr.integer_value().and_then(|n| u32::try_from(n).ok()) else { return CursorKind::Hollow };
                (symbol, Some(size))
            }
            None => (value, None),
        };
        let name = ["nil", "box", "hollow", "bar", "hbar"].into_iter().find(|name| self.intern(name) == symbol);
        CursorKind::specified(name, size)
    }
    fn style_number(&self, v: Value) -> Option<f32> {
        match self.object_if(v) {
            Some(Object::Float(f)) => Some(px::narrow(*f)),
            _ => v.integer_value().map(px::signed),
        }
    }

    /// FRAME's material (`romacs-style`), a vector of its numbers
    /// (`romacs-style--wire`) and the word of what its selections leave,
    /// which one from before that word has not; else the `flat` style.
    pub(super) fn frame_style(&mut self, frame: Value) -> Result<Style> {
        let value = self.frame_parameter_of(frame, "romacs-style")?;
        let Some(Object::Vector(slots)) = value.and_then(|v| self.object_if(v)) else { return Ok(Style::default()) };
        let Some((values, words)) = slots.split_first_chunk::<7>().filter(|(_, words)| words.len() <= 1) else { return Ok(Style::default()) };
        let numbers = values.map(|v| self.style_number(v));
        let afterglow = words.first().map_or(Style::default().afterglow, |&word| self.symbol_name_of(word).as_deref() == Some("glow"));
        let [Some(layer_radius), Some(band_radius), Some(reach), Some(drop), Some(opacity), Some(glow_reach), Some(glow_opacity)] = numbers
        else { return Ok(Style::default()) };
        Ok(Style { layer_radius, band_radius, shadow: [reach, drop, opacity], glow: [glow_reach, glow_opacity], afterglow })
    }
    /// Cursor colours accept X11 names. The child background override
    /// only applies to an explicit `#RRGGBB` colour.
    fn frame_colour_parameter(&mut self, frame: Value, name: &str) -> Result<Option<[u8; 3]>> {
        let value = self.frame_parameter_of(frame, name)?;
        let Some(text) = value.and_then(|v| self.source_string_if(v)) else { return Ok(None) };
        if name == "background-color" && (!text.starts_with('#') || text.len() != 7) { return Ok(None); }
        Ok(romacs_display_protocol::x11_color_value(text).map(Into::into))
    }
    /// Every shown descendant of the top-level frame whose id is TOP,
    /// lowest first: a visible frame whose ancestors are visible, placed in
    /// TOP. Frames are named by their ids: a window's redisplay runs Lisp,
    /// which may collect and move them, or delete one.
    fn child_frame_snapshots(&mut self, top: u64, echo_plate: &mut Option<([u8; 3], f32)>) -> Result<Vec<romacs_layout_input::ChildFrameSnapshot>> {
        let root = self.frame_of_id(top)?;
        let style = self.frame_style(root)?;
        let ids: Vec<u64> = self.child_frames_bottom_up(root).into_iter().filter_map(|f| self.frame(f).ok().map(|f| f.id)).collect();
        let mut children = vec![];
        for id in ids {
            if let Some(child) = self.child_frame_snapshot(id, &style, echo_plate)? {
                children.push(child);
            }
        }
        Ok(children)
    }
    /// Background and glow colours for child frame FRAME with corner RADIUS.
    /// A glass layer (RADIUS > 0) takes its colours from faces; an unrounded
    /// child frame falls back to its `background-color` parameter or default.
    fn child_frame_layer_colors(&mut self, frame: Value, radius: u32, default_bg: [u8; 3]) -> Result<([u8; 3], Option<[u8; 3]>)> {
        if radius == 0 {
            return Ok((self.frame_colour_parameter(frame, "background-color")?.unwrap_or(default_bg), None));
        }
        let mut named = |parameter: &str, default: &str| -> Result<String> {
            Ok(self.frame_parameter_of(frame, parameter)?.and_then(|v| self.symbol_name_of(v))
                .filter(|name| name != "nil").unwrap_or_else(|| default.into()))
        };
        let face = named("romacs-layer-face", "romacs-layer-glass")?;
        let glow = named("romacs-layer-glow-face", "romacs-layer-glow")?;
        Ok((self.display_face(&face)?.background, Some(self.display_face(&glow)?.foreground)))
    }
    /// What a layer hides of the page round it, VALUE being BELOW or
    /// (BELOW LEFT RIGHT) in pixels: those three.
    fn layer_ground(&self, value: Value) -> Option<[u32; 3]> {
        let pixels = |value: Value| value.integer_value().and_then(|n| u32::try_from(n).ok());
        let Some((below, sides)) = self.cons_pair_if(value) else { return Some([pixels(value)?, 0, 0]) };
        let (left, rest) = self.cons_pair_if(sides)?;
        Some([pixels(below)?, pixels(left)?, pixels(self.cons_pair_if(rest)?.0)?])
    }
    /// Freeze one shown child frame by ID under its top-level STYLE.
    fn child_frame_snapshot(
        &mut self,
        id: u64,
        style: &romacs_layout_input::Style,
        echo_plate: &mut Option<([u8; 3], f32)>,
    ) -> Result<Option<romacs_layout_input::ChildFrameSnapshot>> {
        let Ok(frame) = self.frame_of_id(id) else { return Ok(None) };
        if !self.frame_shown(frame) { return Ok(None); }
        let (x, y) = self.frame_origin(frame)?;
        let f = self.frame(frame)?;
        let (width, height, border, root, hosts, background_alpha) =
            (f.width, f.height, f.border, f.root, f.input.hosted, f.alpha_background);
        let default = self.display_face("default")?;
        let edge = self.display_face("child-frame-border")?;
        // An unspecified border face draws in the default foreground.
        let border_color = if edge.background == default.background { default.foreground } else { edge.background };
        // A number is the layer's own; `t' is the style's, whichever is in force now.
        let radius = match self.frame_parameter_of(frame, "romacs-layer-radius")? {
            Some(Value::TRUE) => px::extent(style.layer_radius),
            value => value.and_then(Value::integer_value).and_then(|r| u32::try_from(r).ok()).unwrap_or(0),
        };
        let (background, glow) = self.child_frame_layer_colors(frame, radius, default.background)?;
        // All FRAME's reads come before its windows' redisplay, which runs
        // Lisp that may collect and move it.
        let selection = self.frame_parameter_of(frame, "romacs-layer-selection")?
            .and_then(Value::integer_value).and_then(|row| u32::try_from(row).ok());
        let shadow = self.frame_parameter_of(frame, "romacs-layer-shadow")?.is_some_and(|v| v != Value::NIL);
        let ground = self.frame_parameter_of(frame, "romacs-layer-ground")?.and_then(|value| self.layer_ground(value));
        let pointer_passthrough = self.frame_parameter_of(frame, "romacs-layer-pointer-passthrough")? == Some(Value::TRUE);
        let anchor = self.frame_parameter_of(frame, "romacs-layer-anchor")?.and_then(|window| self.window(window).ok()).map(|window| window.id);
        let outline = match self.frame_parameter_of(frame, "romacs-layer-outline-face")?.and_then(|v| self.symbol_name_of(v)) {
            Some(face) if face != "nil" => Some(self.display_face(&face)?.foreground),
            _ => None,
        };
        let cursor_color = self.frame_colour_parameter(frame, "cursor-color")?;
        // A peer may own this prompt even while another root is selected.
        // Save its window id before formatting the child can run Lisp.
        let mini = if hosts { Some(self.window(self.frame(self.top_frame(frame))?.minibuffer)?.id) } else { None };
        let mut windows = self.snapshot_leaves(self.leaf_ids(root)?)?;
        if let Some(mini) = mini {
            *echo_plate = Some((background, px::of(radius)));
            let local = |n: u32, origin: i32| u32::try_from(i64::from(n) - i64::from(origin)).unwrap_or(0);
            windows.extend(self.snapshot_leaves(vec![mini])?.into_iter().map(|placed|
                romacs_layout_input::PlacedWindowSnapshot { x: local(placed.x, x), y: local(placed.y, y), ..placed }));
        }
        // The frame's `background-color' is its default face's background
        // (frame.c gui_set_background_color): text whose faces leave the
        // background unspecified shows it.
        if background != default.background {
            for window in &mut windows {
                window.snapshot = self.display_state.over_background(&window.snapshot, (default.background, background));
            }
        }
        Ok(Some(romacs_layout_input::ChildFrameSnapshot {
            id, x, y, width, height, border, border_color,
            background, background_alpha, windows,
            selection, radius, glow, shadow, ground, pointer_passthrough, anchor, outline, cursor_color,
        }))
    }
    /// The exact list returned by the family setter, held in a lazy traced slot.
    pub fn font_alternative_family_root(&self) -> crate::handle::Local<'_> {
        crate::handle::Local::new(self, self.font_alternative_family_value())
    }
    fn font_alternative_family_value(&self) -> Value {
        self.names.get(prim::FONT_ALTERNATIVE_FAMILIES)
            .map(|&slot| self.var(slot))
            .filter(|&value| value != Value::UNBOUND)
            .unwrap_or(Value::NIL)
    }
    /// `char-script-table''s `symbol' ranges.
    fn symbol_script_ranges(&mut self) -> Vec<(u32, u32)> {
        let (table, symbol) = (self.slot("char-script-table"), self.slot("symbol"));
        let symbol = Value::reference(symbol + 1, 7);
        let Ok(table) = self.variable_value(table) else { return Vec::new() };
        self.char_table_runs(table).map_or_else(|_| Vec::new(), |runs| runs.into_iter().filter(|&(_, _, value)| value == symbol).map(|(from, to, _)| (from, to)).collect())
    }
    /// The fontsets painting reads; a change goes to the display host too,
    /// so its own answers retire before a query asks for one.
    pub fn fontset_state(&mut self) -> std::sync::Arc<romacs_layout_input::FontsetState> {
        self.ensure_charsets();
        let option = self.known_slot(crate::known::Known::UseDefaultFontForSymbols);
        let wanted = !matches!(self.variable_value(option), Ok(Value::NIL | Value::UNBOUND) | Err(_));
        if wanted == self.display_state.fontsets.symbols_empty() {
            let symbols = if wanted { self.symbol_script_ranges() } else { Vec::new() };
            // A table without the script stays empty, and costs this walk.
            if !symbols.is_empty() || !wanted { self.display_state.fontsets.set_symbols(symbols); }
        }
        let (tick, charsets) = (self.charsets.ordered_tick, &self.charsets);
        let (state, changed) = self.display_state.fontsets.state(tick, || {
            // The fontset protocol only names 32-bit charset ids.
            let rank: std::collections::HashMap<_, _> = charsets.ordered.iter()
                .take_while(|&&id| Some(id) != charsets.non_preferred_head)
                .filter_map(|&id| u32::try_from(id).ok()).zip(0_u32..).collect();
            let preferred = u32::try_from(rank.len()).unwrap_or(u32::MAX);
            (rank, preferred)
        });
        if changed { self.ui.with_window_system(|host| host.set_fontsets(std::sync::Arc::clone(&state))); }
        state
    }
    /// The current alternative font families, including in-place Lisp edits.
    /// Their names are read again only once the list differs from what was
    /// published (`font_alternatives_moved`).
    ///
    /// # Errors
    /// Rejects circular or improper lists and non-symbol family names.
    pub fn font_alternative_state(&mut self) -> Result<romacs_layout_input::FontAlternativeState> {
        fn spine(vm: &Vm, original: Value) -> Result<Vec<Value>> {
            let mut seen = std::collections::HashSet::new();
            let mut tail = original;
            let mut values = Vec::new();
            while tail != Value::NIL {
                if !seen.insert(tail.0) {
                    return Err("circular-list in alternative font family state".into());
                }
                let (car, cdr) = vm.cons_pair(tail)
                    .map_err(|_| "listp required in alternative font family state")?;
                values.push(car);
                tail = cdr;
            }
            Ok(values)
        }
        if !self.font_alternatives_moved() { return Ok(self.display_state.font_alternatives.clone()); }
        #[cfg(test)]
        FONT_ALTERNATIVE_READS.with(|count| count.set(count.get() + 1));
        let mut rows = Vec::new();
        for row in spine(self, self.font_alternative_family_value())? {
            let mut names = Vec::new();
            for symbol in spine(self, row)? {
                let name = alternative_name(&self.symbol_names, symbol).ok_or("symbolp required in alternative font family state")?;
                names.push(name.to_owned());
            }
            rows.push(names);
        }
        // Direct setcar/setcdr bypasses the setter. Invalidate when its
        // changed effective state is first observed, before publication.
        self.display_state.set_font_alternative_families(rows);
        Ok(self.display_state.font_alternatives.clone())
    }
    /// A snapshot remembers the conses whose names it already checked.
    /// A collection can move those cells without changing any family.
    /// Recheck names only when the saved bits differ. Never dereference
    /// the saved bits, only the live list rooted in the variable.
    fn font_alternatives_moved(&mut self) -> bool {
        let root = self.font_alternative_family_value();
        if let Some((seen, cells)) = &self.display_state.alternative_cells && *seen == root.0 {
            let mut kept = cells.iter();
            if self.family_cells_match(root, |bits, _| kept.next() == Some(&bits)) && kept.next().is_none() {
                return false;
            }
        }
        let mut cells = Vec::new();
        let same = self.family_cells_match(root, |bits, member| {
            cells.push(bits);
            member.is_none_or(|(symbol, name)| alternative_name(&self.symbol_names, symbol) == Some(name))
        });
        self.display_state.alternative_cells = same.then_some((root.0, cells));
        !same
    }

    /// The published rows bound the walk even for a newly circular
    /// list. Visit each outer cons, then each symbol with its expected
    /// name. A bad tail forces the full validation in `font_alternative_state`.
    fn family_cells_match(&self, mut rows: Value, mut visit: impl FnMut(super::CellBits, Option<(Value, &str)>) -> bool) -> bool {
        for names in self.display_state.font_alternatives.family_alist() {
            let Some((mut row, rest)) = self.cons_pair_if(rows) else { return false };
            if !visit((rows.0, row.0, rest.0), None) { return false; }
            for name in names {
                let Some((symbol, next)) = self.cons_pair_if(row) else { return false };
                if !visit((row.0, symbol.0, next.0), Some((symbol, name))) { return false; }
                row = next;
            }
            if row != Value::NIL { return false; }
            rows = rest;
        }
        rows == Value::NIL
    }
    pub fn font_selection_order(&self) -> [romacs_layout_input::FontSelectionAttribute; 4] {
        self.display_state.font_selection_order.order()
    }
    pub fn font_selection_state(&self) -> romacs_layout_input::FontSelectionState {
        self.display_state.font_selection_order
    }
    /// The default face as realized for the painted frame.
    ///
    /// # Errors
    /// Returns an error if the frame has no usable default face.
    pub fn display_default_face(&self) -> Result<Face> {
        self.snapshot_face("default")
    }
    /// The terminal's sixteen base colours: the `ansi-color-*` faces'
    /// foregrounds, Alacritty's where the theme holds no such face.
    /// Cached per `face_revision` and painted frame on `DisplayState`.
    pub(super) fn terminal_ansi(&self) -> [[u8; 3]; 16] {
        const NAMES: [&str; 8] = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"];
        let frame = self.painted_frame_id();
        if let Some(&(_, cached)) = self.display_state.terminal_ansi_colors.iter().find(|(own, _)| *own == frame) {
            return cached;
        }
        std::array::from_fn(|i| {
            let name = format!("ansi-color-{}{}", if i < 8 { "" } else { "bright-" }, NAMES[i % 8]);
            self.snapshot_face(&name).map_or(crate::terminal::DEFAULT_ANSI[i], |face| face.foreground)
        })
    }

    pub(super) fn warm_terminal_ansi(&mut self) {
        let frame = self.painted_frame_id();
        if !self.display_state.terminal_ansi_colors.iter().any(|(own, _)| *own == frame) {
            let colors = self.terminal_ansi();
            self.display_state.terminal_ansi_colors.push((frame, colors));
        }
    }
    /// The face NAME as painting realizes it: one that is no face paints
    /// in the default face (`painted_face`).
    pub(crate) fn display_face(&self, name: &str) -> Result<Face> {
        self.with_painted_table(|table| table.face(self.named(table, name).unwrap_or(FaceHandle(0))))
    }
    /// Once per face change and painted frame, realize the badge's colours
    /// apart from the window face table, so text snapshots need not carry its faces.
    fn busy_badge_colors(&mut self) -> Result<[[u8; 3]; 2]> {
        let frame = self.painted_frame_id();
        if let Some(&(_, colors)) = self.display_state.busy_badge_colors.iter().find(|(own, _)| *own == frame) { return Ok(colors); }
        #[cfg(test)]
        BUSY_COLOR_RESOLUTIONS.with(|count| count.set(count.get() + 1));
        let table = self.face_table_for(0, frame, &romacs_face::Remap::empty(), false)?;
        let face = |name| table.face(self.named(&table, name).unwrap_or(FaceHandle(0)));
        let colors = [face("font-lock-comment-face").foreground, face("romacs-layer-glass").background];
        self.display_state.busy_badge_colors.push((frame, colors));
        Ok(colors)
    }
    /// Record a display diagnostic the host reports after the paint.
    pub(crate) fn display_diagnostic(&mut self, text: String) {
        self.display_state.diagnostics.get_mut().push(text);
    }
    pub fn take_display_diagnostics(&mut self) -> Vec<String> {
        std::mem::take(self.display_state.diagnostics.get_mut())
    }
    /// How a window-system frame shows a character no font has a glyph for:
    /// `glyphless-char-display`'s `no-font` extra slot, as
    /// `lookup_glyphless_char_display` reads it for C -1, the graphical half
    /// of a cons, nil or any other method being `empty-box`.
    pub(crate) fn no_font_display(&mut self) -> romacs_layout_input::NoFont {
        use romacs_layout_input::NoFont;
        let slot = self.known_slot(crate::known::Known::GlyphlessCharDisplay);
        let table = self.variable_value(slot).unwrap_or(Value::NIL);
        let method = match self.object_if(table) { Some(Object::CharTable(t)) => t.extras().first().copied().unwrap_or(Value::NIL), _ => Value::NIL };
        let method = self.cons_pair_if(method).map_or(method, |(graphical, _)| graphical);
        if method == self.known_symbol(crate::known::Known::HexCode) { NoFont::HexCode }
        else if method == self.known_symbol(crate::known::Known::ThinSpace) { NoFont::ThinSpace }
        else if self.str_view(method).is_some() {
            self.note_string(method);
            self.str_view(method).and_then(|view| view.as_str()).map_or(NoFont::EmptyBox, |text| NoFont::Acronym(text.to_owned()))
        } else { NoFont::EmptyBox }
    }
}

#[cfg(test)]
mod tests {
    use super::Vm;

    #[test]
    fn alternative_families_follow_name_changes_and_reject_new_cycles() {
        let mut vm = Vm::new();
        vm.eval_source(r#"(setq families (internal-set-alternative-font-family-alist '(("A" "B") nil)))"#).unwrap();
        assert!(!vm.font_alternatives_moved());
        vm.eval_source("(setcdr (car families) (list 'B))").unwrap();
        vm.collect_garbage();
        assert!(!vm.font_alternatives_moved());
        vm.eval_source("(setcar (car families) 'Changed)").unwrap();
        assert!(vm.font_alternatives_moved());
        assert_eq!(vm.font_alternative_state().unwrap().family_alist()[0], ["Changed", "B"]);
        assert!(!vm.font_alternatives_moved());
        vm.eval_source("(progn (setcdr families families) nil)").unwrap();
        assert!(vm.font_alternatives_moved());
        assert!(vm.font_alternative_state().is_err());
    }

    /// Reading an unchanged list again makes no list of its names.
    #[test]
    fn unchanged_alternative_families_are_read_once() {
        let mut vm = Vm::new();
        vm.eval_source(r#"(setq families (internal-set-alternative-font-family-alist '(("A" "B") nil)))"#).unwrap();
        let reads = |vm: &mut Vm| {
            let before = super::FONT_ALTERNATIVE_READS.get();
            for _ in 0..3 { vm.font_alternative_state().unwrap(); }
            super::FONT_ALTERNATIVE_READS.get() - before
        };
        assert_eq!(reads(&mut vm), 0, "the setter published its own names");
        vm.collect_garbage();
        assert_eq!(reads(&mut vm), 0, "a collection moves no name");
        vm.eval_source("(setcar (car families) 'Changed)").unwrap();
        assert_eq!(reads(&mut vm), 1);
    }
}
