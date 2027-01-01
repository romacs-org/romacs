//! Element face resolution and host measurement adapters.
use super::region::{Faced, laid_out_as};
use super::{FaceTable, Graph, OverlayCursor, WindowFaces, face_of_attrs};
use crate::{Result, Value, Vm, coordinates::{ByteOffset, CharOffset, text_count}, data::Object, prim::FaceKey, properties::Key};
use romacs_face::{Attribute, BoundedDatum, Slot as FaceSlot, Value as FaceValue};
use romacs_display_protocol::px;
use romacs_layout_input::{Face, FaceHandle, FaceRun, Faces, MeasureInput, TextSlice};
use std::collections::HashMap;

/// The faces over a stretch of text, the first taking precedence, and how
/// many of them rank above the region where it can lie among them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Layers {
    pub(super) faces: Vec<Value>,
    above: Option<usize>,
}

impl std::hash::Hash for Layers {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        for face in &self.faces { face.0.hash(state); }
        self.above.hash(state);
    }
}

impl Layers {
    /// What MERGE makes of them, and of them with the region's face LIT there.
    fn faced<T: Copy>(&self, lit: Option<Value>, mut merge: impl FnMut(&[Value]) -> T) -> Faced<T> {
        let own = merge(&self.faces);
        let selected = lit.zip(self.above).map(|(lit, above)| merge(&[&self.faces[..above], &[lit], &self.faces[above..]].concat()));
        Faced { own, lit: selected.unwrap_or(own) }
    }
}

/// A window's face sources and the layers and realized face of its
/// current buffer run, from byte RUN.0 to RUN.1.
pub(super) struct ElementFaces {
    buffer: Value,
    face: Value,
    overlays: OverlayCursor,
    /// The text whose property runs bound RUN.
    end: usize,
    /// The misspelled words over the span (`crate::spell_frames`).
    spell: Option<crate::spell_frames::SpellPaint>,
    /// The face of a region laid over the text (`Highlight::Laid`).
    pub(super) lit: Option<Value>,
    pub(super) run: (usize, usize, Faced, Layers),
    /// The text's `romacs-film` over RUN, and what was shown under one.
    film: Value,
    pub(super) marks: super::films::Marks,
    /// No `char-property-alias-alist' entry or `default-text-properties'
    /// can give text a face.
    plain: bool,
    pub(super) merged: HashMap<u64, FaceHandle>,
    pub(super) layered: HashMap<Layers, Faced>,
    /// The end-of-line faces of layer lists (`Vm::extend_faces`).
    extended: HashMap<Layers, Faced<Option<FaceHandle>>>,
}

impl ElementFaces {
    /// Note that the buffer's text at byte AT, in RUN, shows as itself at
    /// display bytes DISPLAY.
    pub(super) fn shows(&mut self, display: std::ops::Range<usize>, at: usize) {
        self.marks.note(self.film, display, at);
    }

    pub(super) fn add_region(&mut self, range: std::ops::Range<usize>, face: Value) {
        self.overlays.add_region(range, face);
        self.run.1 = 0;
    }

    /// For WINDOW's BUFFER over the bytes SPAN.
    pub(super) fn new(vm: &mut Vm, window: Value, buffer: Value, span: std::ops::Range<usize>) -> Result<Self> {
        let face = vm.known_symbol(crate::known::Known::Face);
        let end = span.end;
        let overlays = vm.face_overlays(window, buffer, span.clone())?;
        let aliases = vm.list_values(vm.annotation_variable("char-property-alias-alist"))?;
        let plain = vm.annotation_variable("default-text-properties") == Value::NIL
            && !aliases.into_iter().any(|entry| vm.cons_pair(entry).is_ok_and(|(key, _)| key == face));
        let spell = vm.spell_paint(buffer, span);
        Ok(ElementFaces { buffer, face, overlays: OverlayCursor::new(overlays), end, spell,
            lit: None, run: (0, 0, Faced::default(), Layers::default()), film: Value::NIL, marks: super::films::Marks::default(), plain, merged: HashMap::new(), layered: HashMap::new(), extended: HashMap::new() })
    }
}

impl Vm {
    /// The overlays over BUFFER's bytes SPAN that WINDOW shows, each with its non-nil face.
    pub(super) fn face_overlays(&self, window: Value, buffer: Value, span: std::ops::Range<usize>) -> Result<Vec<super::faces::FaceOverlay>> {
        if span.start >= span.end { return Ok(vec![]); }
        let mask = self.keys_overlay_mask(buffer, &[Key::FACE]);
        if mask == 0 { return Ok(vec![]); }
        let face = Key::FACE.symbol();
        let mut overlays = vec![];
        let mut err = None;
        self.visit_overlays_in_masked(buffer, ByteOffset(span.start)..ByteOffset(span.end), mask, |overlay, range| {
            if err.is_some() || range.start >= range.end { return; }
            match self.overlay_get(overlay, face) {
                Ok(Value::NIL) => {}
                Ok(value) if self.overlay_applies_to(overlay, window) => {
                    match self.overlay_item_in(overlay, range.start.0, range.end.0) {
                        Ok(item) => overlays.push((item, value)),
                        Err(e) => err = Some(e),
                    }
                }
                Ok(_) => {}
                Err(e) => err = Some(e),
            }
        })?;
        if let Some(e) = err { return Err(e); }
        Ok(overlays)
    }
    /// A host measurement with the same font choices as displayed text.
    pub(super) fn measure_input(&mut self, faces: Faces, utf8: String, face_runs: Vec<FaceRun>) -> Result<MeasureInput> {
        self.text_measure_input(faces, TextSlice { extends: vec![], utf8, face_runs, raw: vec![] })
    }

    pub(super) fn text_measure_input(&mut self, faces: Faces, text: TextSlice) -> Result<MeasureInput> {
        Ok(MeasureInput {
            font_selection: self.display_state.font_selection_order,
            font_alternatives: self.font_alternative_state()?,
            fontsets: self.fontset_state(),
            no_font: self.no_font_display(),
            faces,
            text,
        })
    }

    /// The host advance of part of a glyphless character's box. Its text
    /// shares a single buffer position and face, except for control escapes.
    pub(crate) fn host_glyphless_width(&mut self, window: Value, charpos: i64, key: FaceKey, text: &str) -> Result<i64> {
        let table = self.current_faces(Some(window))?;
        let buffer = self.buffer_cell();
        let Ok(b) = self.shown_text(buffer) else { return Err("Unicode display buffer required".into()) };
        let offset = CharOffset::from_position(charpos.max(1)).ok_or("index out of range")?;
        let at = b.byte_of_char(offset)?.0;
        let end = b.accessible().end.0;
        let to = b.byte_of_char(CharOffset(offset.0 + 1)).map_or(end, |byte| byte.0.min(end));
        let mut sources = ElementFaces::new(self, window, buffer, at..to)?;
        let ft = self.face_table(&table);
        let faces = WindowFaces::new(ft);
        let escape = self.named(ft, "escape-glyph");
        let base = self.element_face(ft, &mut sources, key, at)?.own;
        let mut runs: Vec<FaceRun> = vec![];
        for (start, c) in text.char_indices() {
            let face = if c.is_control() && c != '\n' && c != '\t' { escape.unwrap_or(base) } else { base };
            let end = start + c.len_utf8();
            match runs.last_mut() {
                Some(last) if last.face == face => last.bytes.end = end,
                _ => runs.push(FaceRun { bytes: start..end, face }),
            }
        }
        let input = self.measure_input(faces.published(ft), text.to_owned(), runs)?;
        Ok(self.host_layout(&input)?.glyphs.iter().map(|&(width, _)| i64::from(width)).sum())
    }
    /// The face a display element with KEY shows at buffer byte AT
    /// (GNU `face_at_buffer_position`: the text's `face` under
    /// the faces of the overlays there, the higher priority first; and
    /// `face_at_string_position`: a string's `face` over that, or for an
    /// overlay's string over the text's alone, `face_for_overlay_string`),
    /// and the one it shows selected.
    pub(super) fn element_face(&self, table: &FaceTable, sources: &mut ElementFaces,
                               key: FaceKey, at: usize) -> Result<Faced> {
        let (string, glyph) = match key {
            FaceKey::Buffer => (None, Value::NIL),
            FaceKey::String { string, strpos, overlay, glyph } => (Some((string, strpos, overlay)), glyph),
            FaceKey::Glyph(face) => (None, face),
        };
        if !(sources.run.0..sources.run.1).contains(&at) {
            // face_at_buffer_position sorts the overlays covering AT.
            let (mut layers, mut next) = sources.overlays.layers_at(at, sources.end);
            let above = sources.lit.map(|_| sources.overlays.above_region());
            let (text_face, film, text_next) = self.text_face_at(sources, at, next)?;
            (sources.film, next) = (film, text_next);
            // A misspelling shows over its text's face, under the overlays.
            if let Some(spell) = &sources.spell {
                let (shown, edge) = spell.at(at, &self.face_symbols(text_face));
                next = next.min(edge);
                layers.extend(shown);
            }
            layers.push(text_face);
            let layers = Layers { faces: layers, above };
            sources.run = (at, next, self.layered_faces(table, sources, &layers), layers);
        }
        let (string, overlay) = match string {
            Some((string, strpos, overlay)) => (self.property_textget(string, text_count(strpos), sources.face).map_err(crate::forwarded::fault_text)?, overlay),
            None => (Value::NIL, false),
        };
        if string == Value::NIL && !overlay && glyph == Value::NIL { return Ok(sources.run.2); }
        // A string's glyph shows in its own face over the string's.
        let Layers { faces, above } = &sources.run.3;
        // The region is an overlay: it shows over no overlay's string.
        let (base, above) = if overlay { (&faces[faces.len() - 1..], None) } else { (&faces[..], above.map(|above| above + 2)) };
        let layers = Layers { faces: [&[glyph, string][..], base].concat(), above };
        Ok(self.layered_faces(table, sources, &layers))
    }
    /// The attributes the face reference VALUE sets itself, through its
    /// inheritance, never the default face's; none for no face reference.
    pub(super) fn set_attributes(&self, table: &FaceTable, value: Value) -> Option<romacs_face::Attrs> {
        let datum = BoundedDatum::from_graph(&Graph(self), value.0).ok()?;
        self.attributes_of(table, &datum)
    }
    fn attributes_of(&self, table: &FaceTable, datum: &romacs_face::Datum) -> Option<romacs_face::Attrs> {
        let face_ref = romacs_face::remap::parse_face_ref(&BoundedDatum::new(datum).ok()?).ok()?;
        let mut view = table.view.borrow_mut();
        self.define_faces(&mut view, table.frame, face_ref.names());
        Some(view.effective_ref(&face_ref))
    }
    /// The text's `face` and `romacs-film` at byte AT of the shown buffer,
    /// with the byte its run ends at, no later than NEXT; nil past the text's
    /// end. Only keys consulted here can end its run.
    fn text_face_at(&self, sources: &ElementFaces, at: usize, next: usize) -> Result<(Value, Value, usize)> {
        use crate::properties::Plist;
        use crate::store_val::StoreRunAt;
        if at >= sources.end { return Ok((Value::NIL, Value::NIL, next)); }
        let b = self.shown_text(sources.buffer)?;
        let raw = StoreRunAt::new(b.store(), &self.store_pool, at, next);
        let face = if sources.plain && raw.property(Key::CATEGORY).is_none() {
            raw.property(Key::FACE).unwrap_or(Value::NIL)
        } else { self.annotation_resolve(&raw, sources.face)? };
        let mut next = raw.end();
        // The unibyte buffer owns its property runs in its original byte coordinates.
        if matches!(self.object_if(sources.buffer), Some(Object::ByteBuffer(_))) {
            next = self.next_property_boundary(sources.buffer, ByteOffset(at), ByteOffset(next))?.0.max(at + 1);
        }
        Ok((face, raw.property(Key::ROMACS_FILM).unwrap_or(Value::NIL), next))
    }
    /// The face LAYERS make, selected or not.
    fn layered_faces(&self, table: &FaceTable, sources: &mut ElementFaces, layers: &Layers) -> Faced {
        if let Some(&face) = sources.layered.get(layers) { return face; }
        let mut face = layers.faced(sources.lit, |layers| {
            let layers: Vec<Value> = layers.iter().copied().filter(|&v| v != Value::NIL).collect();
            match layers.as_slice() {
                [] => FaceHandle(0),
                [one] => self.face_handle(table, &mut sources.merged, *one),
                _ => self.layers_face(table, &layers),
            }
        });
        if face.lit != face.own {
            let (own, lit) = (table.face(face.own), table.face(face.lit));
            if !lit.lays_out_as(&own) { face.lit = table.add(laid_out_as(&lit, &own)); }
        }
        sources.layered.insert(layers.clone(), face);
        face
    }
    /// `extend_face` of the run of text SOURCES is at, selected or not.
    pub(super) fn extend_faces(&self, table: &FaceTable, sources: &mut ElementFaces) -> Faced<Option<FaceHandle>> {
        let layers = &sources.run.3;
        if let Some(&face) = sources.extended.get(layers) { return face; }
        let face = layers.faced(sources.lit, |layers| self.extend_face(table, layers));
        sources.extended.insert(layers.clone(), face);
        face
    }
    /// xdisp.c `extend_face_to_end_of_line`'s face for a row that ends at a
    /// newline shown in LAYERS (overlay faces first, the text's last), its
    /// face not the default: `face_at_pos` with the `:extend` filter, the
    /// merge of only those faces whose own realised `:extend` is non-nil
    /// (a list of faces filtered face by face), or none.
    fn extend_face(&self, table: &FaceTable, layers: &[Value]) -> Option<FaceHandle> {
        let graph = Graph(self);
        // The face's own `:extend' (merge_face_ref's attribute filter).
        let extends = |datum: &romacs_face::Datum| self.attributes_of(table, datum)
            .is_some_and(|attrs| matches!(attrs.get(Attribute::Extend), FaceSlot::Set(FaceValue::Bool(true))));
        let mut kept = vec![];
        for layer in layers.iter().filter(|&&v| v != Value::NIL) {
            let Ok(datum) = BoundedDatum::from_graph(&graph, layer.0) else { continue };
            // A list of faces, not one face's plist, is filtered face by face.
            match &*datum {
                romacs_face::Datum::List(items) if !matches!(items.first(), Some(romacs_face::Datum::Symbol(s)) if s.starts_with(':')) =>
                    kept.extend(items.iter().filter(|item| extends(item)).cloned()),
                one => if extends(one) { kept.push(one.clone()) },
            }
        }
        (!kept.is_empty()).then(|| romacs_face::Datum::List(kept))
            .and_then(|list| BoundedDatum::new(&list).ok())
            .and_then(|datum| romacs_face::remap::parse_face_ref(&datum).ok())
            .and_then(|face_ref| face_of_attrs(&self.realized_ref(table, &face_ref), "extended face").ok())
            .map(|face| table.add(face))
    }
    /// The host advance of C in the default face, and that face's row height.
    pub(crate) fn host_default_advance(&mut self, c: char) -> Result<(u32, u32)> {
        self.host_face_advance_in(None, "default", c)
    }
    /// The host advance of C in the face NAME as the current buffer shows it
    /// in WINDOW (else the selected window), remapped, and its row height.
    pub(crate) fn host_face_advance_in(&mut self, window: Option<Value>, name: &str, c: char) -> Result<(u32, u32)> {
        let table = self.current_faces(window)?;
        let ft = self.face_table(&table);
        let face = self.named(ft, name).map(|h| ft.face(h)).ok_or("unknown face")?;
        let input = self.measure_input(vec![face].into(), c.to_string(), vec![])?;
        let measured = self.host_layout(&input)?;
        Ok((measured.glyphs[0].0, measured.face_heights[0]))
    }
    /// The advance of each character of TEXT, in FACES on FACE's
    /// background, as the host paints a band of it (`host_band_advances`:
    /// each character on its own, as the painter's `band_chars`); with no
    /// host, as many columns as each character's width. What a click on a
    /// band places by. The placement step accounts for boxes.
    pub(super) fn band_advances(&mut self, faces: &[Face], face: FaceHandle, text: &TextSlice) -> Result<Vec<f32>> {
        if !(self.display_state.hosted && self.ui.has_layout()) {
            let (rule, column) = (self.width_rule()?, px::of(self.window_state.column.max(1)));
            return Ok(text.utf8.chars().map(|c| px::count(rule.width(u32::from(c))) * column).collect());
        }
        let (palette, runs) = band_palette(faces, face, text)?;
        let input = self.measure_input(palette, text.utf8.clone(), runs)?;
        self.host_band_advances(&input)
    }

    /// The height the host gives WINDOW's mode line, or with HEADER its
    /// header line: GNU's `CURRENT_MODE_LINE_HEIGHT` and
    /// `CURRENT_HEADER_LINE_HEIGHT` (dispextern.h), the last displayed band's,
    /// else an estimate from the band's face.
    pub(crate) fn host_band_height(&mut self, window: Value, header: bool) -> Result<u32> {
        let id = self.window(window)?.id;
        let shown = self.display_state.previous.get(&id).and_then(|snapshot| {
            let (band, face) = if header { (&snapshot.header_line, snapshot.header_line_face) } else { (&snapshot.mode_line, snapshot.mode_line_face) };
            band.as_ref().map(|band| (snapshot, band, face))
        });
        let (faces, runs, rule) = if let Some((snapshot, band, face)) = shown {
            let runs = std::iter::once(face).chain(band.face_runs.iter().map(|run| run.face)).collect();
            (snapshot.faces.clone(), runs, header && snapshot.header_line_rule.is_some())
        } else {
            let table = self.window_faces(window)?;
            let band = if header { self.header_line_face_name(window)? } else { self.mode_line_face_name(window)? };
            let rule = header && self.header_line_has_rule(window, true)?;
            let ft = self.face_table(&table);
            let face = self.named(ft, &band).ok_or("band face required")?;
            (WindowFaces::new(ft).published(ft), vec![face], rule)
        };
        Ok(self.face_row_height(faces, runs)? + u32::from(rule))
    }
    /// The height of a row in FACES whose characters are in the faces RUNS
    /// index: a space in each face asks the host for that face's row height.
    pub(super) fn face_row_height(&mut self, faces: Faces, mut runs: Vec<FaceHandle>) -> Result<u32> {
        runs.sort_unstable_by_key(|face| face.0);
        runs.dedup();
        let face_runs = runs.iter().enumerate().map(|(at, &face)| FaceRun { bytes: at..at + 1, face }).collect();
        let input = self.measure_input(faces, " ".repeat(runs.len()), face_runs)?;
        let heights = self.host_layout(&input)?.face_heights;
        Ok(runs.into_iter().map(|face| heights[face.0 as usize]).max().unwrap_or(0))
    }
}

/// Measure just the band's faces. Face zero supplies font defaults and
/// covers gaps in a pane header. In a window band the gaps use BASE.
/// The placement step adds box edges separately.
fn band_palette(faces: &[Face], base: FaceHandle, text: &TextSlice) -> Result<(Faces, Vec<FaceRun>)> {
    let background = faces.get(base.0 as usize).ok_or("invalid band face")?.background;
    let mut palette = vec![];
    let mut handles = HashMap::new();
    let mut resolve = |handle: FaceHandle| -> Result<FaceHandle> {
        if let Some(&known) = handles.get(&handle.0) { return Ok(known); }
        let mut face = faces.get(handle.0 as usize).ok_or("invalid band face")?.clone();
        face.background = background;
        face.decor.boxed = None;
        let local = FaceHandle(u32::try_from(palette.len()).map_err(|_| "too many band faces")?);
        handles.insert(handle.0, local);
        palette.push(face);
        Ok(local)
    };
    resolve(FaceHandle(0))?;
    let face = resolve(base)?;
    let mut runs = Vec::with_capacity(text.face_runs.len() + 1);
    let mut start = 0;
    for run in &text.face_runs {
        if face.0 != 0 && start < run.bytes.start { runs.push(FaceRun { bytes: start..run.bytes.start, face }); }
        runs.push(FaceRun { bytes: run.bytes.clone(), face: resolve(run.face)? });
        start = run.bytes.end;
    }
    if face.0 != 0 && start < text.utf8.len() { runs.push(FaceRun { bytes: start..text.utf8.len(), face }); }
    Ok((palette.into(), runs))
}
