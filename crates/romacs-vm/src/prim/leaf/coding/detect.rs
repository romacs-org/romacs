//! Detection policy. Read the enabled systems and their priorities, run the
//! byte scans, then select coding systems and their line-ending variants.
use super::{CHUNK, Fault, Kind, Leaf, Out, Pass, R, Value, coding_emit};
use super::category::{
    CATEGORIES, CATEGORY_BIG5, CATEGORY_CHARSET, CATEGORY_EMACS_MULE, CATEGORY_ISO_7, CATEGORY_ISO_7_ELSE,
    CATEGORY_ISO_7_TIGHT, CATEGORY_ISO_8_1, CATEGORY_ISO_8_2, CATEGORY_ISO_8_ELSE, CATEGORY_RAW_TEXT,
    CATEGORY_SJIS, CATEGORY_SYSTEMS, CATEGORY_UNDECIDED, CATEGORY_UTF_16_AUTO, CATEGORY_UTF_16_BE,
    CATEGORY_UTF_16_BE_NOSIG, CATEGORY_UTF_16_LE, CATEGORY_UTF_16_LE_NOSIG, CATEGORY_UTF_8_AUTO,
    CATEGORY_UTF_8_NOSIG, CATEGORY_UTF_8_SIG, PRIORITIES,
};

mod iso;
mod scan;

use iso::detect_iso_2022;
use scan::{
    EOL_SEEN_LF, detect_big5, detect_emacs_mule, detect_eol, detect_head_ascii, detect_head_scan, detect_sjis,
    detect_utf_16, detect_utf_8, eol_index,
};

const MASK_UTF_8: u32 = 1 << CATEGORY_UTF_8_AUTO | 1 << CATEGORY_UTF_8_NOSIG | 1 << CATEGORY_UTF_8_SIG;
const MASK_UTF_16: u32 = 0b11111 << CATEGORY_UTF_16_AUTO;
const MASK_ISO_7BIT: u32 = 1 << CATEGORY_ISO_7 | 1 << CATEGORY_ISO_7_TIGHT;
const MASK_ISO_8BIT: u32 = 1 << CATEGORY_ISO_8_1 | 1 << CATEGORY_ISO_8_2;
const MASK_ISO_7_ELSE: u32 = 1 << CATEGORY_ISO_7_ELSE;
const MASK_ISO_8_ELSE: u32 = 1 << CATEGORY_ISO_8_ELSE;
const MASK_ISO: u32 = MASK_ISO_7BIT | MASK_ISO_8BIT | MASK_ISO_7_ELSE | MASK_ISO_8_ELSE;
const MASK_ISO_ESCAPE: u32 = MASK_ISO_7BIT | MASK_ISO_7_ELSE | MASK_ISO_8_ELSE;
/// coding.c `CATEGORY_MASK_ANY`: every detecting category, raw-text and
/// undecided excluded.
const MASK_ANY: u32 = (1 << CATEGORY_RAW_TEXT) - 1;

/// What `detect_coding_iso_2022` reads of the ISO categories' coding
/// systems and the charset registry.
struct IsoContext {
    /// Per ISO category (iso-7 .. iso-8-else): its system's safe-charsets
    /// (`coding_attr_safe_charsets`, 255 for unsafe) and ISO flags; None
    /// when the category has no system.
    systems: [Option<(Vec<u8>, i64)>; 6],
    /// `iso_charset_table`: (DIMENSION, CHARS-96, FINAL) to charset id.
    iso: Vec<((i64, bool, i64), usize)>,
    /// `Vlatin_extra_code_table`'s non-nil entries, when it is a vector.
    latin_extra: Option<Vec<bool>>,
    inhibit_ied: bool,
}

/// Compact per-byte slot encoding for `detect_charset` (512 bytes on stack):
/// 0 = unknown, 1 = reject, 2 = 1-byte accept, `3 + i` = `spans[i]`.
const SLOT_UNKNOWN: u16 = 0;
const SLOT_REJECT: u16 = 1;
const SLOT_ACCEPT1: u16 = 2;
const SLOT_MULTI_BASE: u16 = 3;

struct CharsetDetectCache {
    slots: [u16; 256],
    spans: Vec<(usize, usize)>,
    entries: Vec<(usize, [u8; 8])>,
}

impl CharsetDetectCache {
    fn new() -> Self {
        Self { slots: [SLOT_UNKNOWN; 256], spans: Vec::new(), entries: Vec::new() }
    }
}

/// coding.c `coding_detection_info`.
#[derive(Default)]
struct DetectInfo { checked: u32, found: u32, rejected: u32, literal_controls: bool }

/// What `detect_scan` saw: the detectors' masks, whether a null byte or an
/// 8-bit byte occurred, the ASCII head, the EOL bits of the skip, and the
/// detecting categories in priority order with their systems.
struct DetectScan { info: DetectInfo, null_byte: bool, eight_bit: bool, head_ascii: usize, eol_seen: u8, order: Vec<(usize, Value)> }

impl DetectScan {
    fn plain_ascii(&self, len: usize) -> bool {
        !self.null_byte && !self.eight_bit && self.head_ascii >= len && self.info.found == 0
    }
}

impl Leaf<'_> {
    /// `decode_coding_gap`'s ASCII fast path (coding.c:7928-7970): for
    /// all-ASCII BYTES and an ASCII-compatible coding with undecided EOL,
    /// `check_ascii`'s EOL bits pick the subsidiary (an index into its EOL
    /// vector), which the string decoder does not do.
    pub(crate) fn coding_ascii_eol(&mut self, bytes: &[u8], attrs: Value) -> R<Option<usize>> {
        if !bytes.is_ascii() || self.vector_get(attrs, Value::expect_fixnum(5))? == Value::NIL
            || self.flag_variable("disable-ascii-optimization")? || self.flag_variable("inhibit-eol-conversion")? {
            return Ok(None);
        }
        let mut pass = Pass::new(crate::quit::NativeStop::never());
        Ok(super::coding_eol_bytes(bytes, &mut pass))
    }

    fn flag_variable(&mut self, name: &str) -> R<bool> {
        Ok(self.variable_or_nil(name)? != Value::NIL)
    }

    /// The null-byte and ISO escape overrides for both scan paths.
    pub(in crate::prim) fn coding_detection_inhibitors(&mut self, attrs: Value) -> R<(bool, bool)> {
        // inhibit_flag (encode_inhibit_flag (ATTR), VARIABLE).
        let mut inhibit = |index: i64, variable: &str| -> R<bool> {
            let flag = self.vector_get(attrs, Value::expect_fixnum(index))?;
            let encoded = if flag == Value::NIL { -1 } else { i32::from(flag == Value::TRUE) };
            Ok(0 < encoded + i32::from(self.flag_variable(variable)?))
        };
        Ok((inhibit(27, "inhibit-null-byte-detection")?, inhibit(28, "inhibit-iso-escape-detection")?))
    }

    pub(super) fn coding_detect_pass(&mut self, bytes: &[u8], attrs: Value, pass: &mut Pass) -> R<(Option<Value>, Option<usize>)> {
        let kind = self.vector_get(attrs, Value::expect_fixnum(3))?;
        let category = self.category_index(attrs, 14)?;
        if kind != self.intern("undecided") {
            return self.detect_auto_bom(category, bytes, attrs, pass);
        }
        let (scan, chosen) = self.detect_scan(bytes, attrs, true, pass)?;
        if pass.stopped { return Ok((None, None)) }
        if scan.plain_ascii(bytes.len()) {
            return Ok((None, eol_index(scan.eol_seen)));
        }
        let DetectScan { info, null_byte, eol_seen, order, .. } = scan;
        let found = if let Some((category, system)) = chosen {
            if category == CATEGORY_UTF_8_AUTO || category == CATEGORY_UTF_16_AUTO {
                let attrs = self.coding_required(system)?;
                let attrs = self.vector_get(attrs, Value::expect_fixnum(0))?;
                let systems = self.vector_get(attrs, Value::expect_fixnum(24))?;
                match self.pair(systems) {
                    Some((sig, nosig)) if category == CATEGORY_UTF_8_AUTO => if info.found & 1 << CATEGORY_UTF_8_SIG != 0 { sig } else { nosig },
                    // coding.c: little-endian is the car, big-endian the cdr.
                    Some((le, be)) => if info.found & 1 << CATEGORY_UTF_16_LE != 0 { le }
                        else if info.found & 1 << CATEGORY_UTF_16_BE != 0 { be }
                        else { return Ok((None, eol_index(eol_seen))) },
                    None => system,
                }
            } else {
                system
            }
        } else if null_byte {
            self.intern("no-conversion")
        } else if info.literal_controls || info.rejected & MASK_ANY == MASK_ANY {
            self.intern("raw-text")
        } else if info.rejected != 0 {
            match order.iter().find(|(category, _)| info.rejected & 1 << category == 0) {
                Some(&(_, system)) => system,
                None => return Ok((None, eol_index(eol_seen))),
            }
        } else {
            return Ok((None, eol_index(eol_seen)));
        };
        Ok((Some(found), eol_index(eol_seen)))
    }

    fn detect_auto_bom(&mut self, category: usize, bytes: &[u8], attrs: Value, pass: &mut Pass) -> R<(Option<Value>, Option<usize>)> {
        if category == CATEGORY_UTF_8_AUTO {
            let systems = self.vector_get(attrs, Value::expect_fixnum(24))?;
            let Some((sig, nosig)) = self.pair(systems) else { return Ok((None, None)) };
            let head_ascii = detect_head_ascii(bytes, pass);
            if pass.stopped { return Ok((None, None)) }
            if head_ascii == bytes.len() { return Ok((Some(nosig), None)) }
            let mut info = DetectInfo::default();
            if !detect_utf_8(bytes, head_ascii, &mut info, pass) || pass.stopped { return Ok((None, None)) }
            return Ok((Some(if info.found & 1 << CATEGORY_UTF_8_SIG != 0 { sig } else { nosig }), None));
        }
        if category == CATEGORY_UTF_16_AUTO {
            let systems = self.vector_get(attrs, Value::expect_fixnum(24))?;
            let Some((le, be)) = self.pair(systems) else { return Ok((None, None)) };
            let mut info = DetectInfo::default();
            if !detect_utf_16(bytes, &mut info, pass) || pass.stopped { return Ok((None, None)) }
            return Ok((if info.found & 1 << CATEGORY_UTF_16_LE != 0 { Some(le) }
                else if info.found & 1 << CATEGORY_UTF_16_BE != 0 { Some(be) } else { None }, None));
        }
        Ok((None, None))
    }

    /// The scan `detect_coding` and `detect_coding_system` share for the
    /// undecided system ATTRS over BYTES: the skip over ASCII (ISO-2022's
    /// escapes detected there), then each category's detector in priority
    /// order. With HIGHEST the first complete category found ends it, and
    /// is returned.
    fn detect_scan(&mut self, bytes: &[u8], attrs: Value, highest: bool, pass: &mut Pass) -> R<(DetectScan, Option<(usize, Value)>)> {
        let (inhibit_nbd, inhibit_ied) = self.coding_detection_inhibitors(attrs)?;
        let prefer_utf_8 = self.vector_get(attrs, Value::expect_fixnum(29))? != Value::NIL;
        let scan_eol = !self.flag_variable("disable-ascii-optimization")? && !self.flag_variable("inhibit-eol-conversion")?;
        let systems = self.coding_category_state(CATEGORY_SYSTEMS);
        let priorities = self.coding_category_state(PRIORITIES);
        let mut order = Vec::with_capacity(CATEGORY_RAW_TEXT);
        // NOPOLL: One entry per built-in coding category.
        for i in 0..CATEGORY_RAW_TEXT {
            let category = self.category_index(priorities, i)?;
            order.push((category, self.vector_get(systems, Value::expect_fixnum(category))?));
        }
        // detect_coding_iso_2022 reads the global variable itself; the
        // system's attribute only gates the initial escape scan.
        let iso_inhibit = self.flag_variable("inhibit-iso-escape-detection")?;
        let iso = self.iso_context(systems, iso_inhibit)?;
        let mut info = DetectInfo::default();
        let (head_ascii, null_byte, eight_bit, eol_seen) =
            detect_head_scan(bytes, inhibit_nbd, inhibit_ied, scan_eol, &iso, &mut info, pass);
        let mut scan = DetectScan { info, null_byte, eight_bit, head_ascii, eol_seen, order };
        if pass.stopped || scan.plain_ascii(bytes.len()) { return Ok((scan, None)); }
        let chosen = self.detect_candidates(bytes, &iso, prefer_utf_8, highest, &mut scan, pass)?;
        Ok((scan, chosen))
    }

    fn detect_candidates(
        &mut self, bytes: &[u8], iso: &IsoContext, prefer_utf_8: bool, highest: bool,
        scan: &mut DetectScan, pass: &mut Pass,
    ) -> R<Option<(usize, Value)>> {
        let head_ascii = scan.head_ascii;
        let info = &mut scan.info;
        if head_ascii >= bytes.len() {
            // All bytes 7-bit: only an ISO-2022 category can have been found.
            return Ok(scan.order.iter().copied().find(|&(category, _)| info.found & 1 << category != 0));
        }
        if scan.null_byte {
            info.checked |= !MASK_UTF_16;
            info.rejected |= !MASK_UTF_16;
        } else if prefer_utf_8 && detect_utf_8(bytes, head_ascii, info, pass) {
            info.checked |= !MASK_UTF_8;
            info.rejected |= !MASK_UTF_8;
        }
        // NOPOLL: The fixed category order from detect_scan. Each byte scan polls separately.
        for &(category, system) in &scan.order {
            if pass.stopped { break }
            let bit = 1u32 << category;
            if system == Value::NIL {
                info.rejected |= bit;
                continue;
            } else if category >= CATEGORY_RAW_TEXT {
                continue;
            } else if info.checked & bit != 0 {
                if highest && info.found & bit != 0 { return Ok(Some((category, system))) }
                continue;
            }
            let complete = match category {
                CATEGORY_ISO_7..=CATEGORY_ISO_8_ELSE => detect_iso_2022(bytes, head_ascii, iso, info, pass),
                CATEGORY_UTF_8_AUTO..=CATEGORY_UTF_8_SIG => detect_utf_8(bytes, head_ascii, info, pass),
                CATEGORY_UTF_16_AUTO..=CATEGORY_UTF_16_LE_NOSIG => detect_utf_16(bytes, info, pass),
                CATEGORY_CHARSET => self.detect_charset(system, bytes, head_ascii, info, pass)?,
                CATEGORY_SJIS => {
                    let spec = self.coding_required(system)?;
                    let attrs = self.vector_get(spec, Value::expect_fixnum(0))?;
                    let charsets = self.coding_items(self.vector_get(attrs, Value::expect_fixnum(4))?)?.len();
                    detect_sjis(bytes, head_ascii, if charsets <= 3 { 0xEF } else { 0xFC }, info, pass)
                }
                CATEGORY_BIG5 => detect_big5(bytes, head_ascii, info, pass),
                CATEGORY_EMACS_MULE => detect_emacs_mule(bytes, head_ascii, &self.emacs_mule_bytes(), info, pass),
                _ => return Err(Fault::Error(format!("Romacs VM coding detection of the {} category is unsupported", CATEGORIES[category]))),
            };
            if highest && complete && info.found & bit != 0 { return Ok(Some((category, system))) }
        }
        Ok(None)
    }

    /// coding.c `Fdetect_coding_string`.
    pub(crate) fn coding_detect_string(&mut self, string: Value, highest: Value) -> Out {
        let source = self.string_view(string)?;
        let bytes = if source.is_multibyte() {
            let mut bytes = Vec::with_capacity(source.bytes().len());
            let mut steps = crate::quit::Steps::default();
            for code in source.chars() {
                if steps.tick() { self.native_poll()?; }
                match super::CodingToken::source(code, true) {
                    super::CodingToken::Byte(byte) => bytes.push(byte),
                    super::CodingToken::Character(c) => coding_emit(c, &mut bytes),
                }
            }
            bytes
        } else { source.bytes().to_vec() };
        self.coding_detect_system(&bytes, highest != Value::NIL)
    }

    /// coding.c `detect_coding_system` for `undecided` over BYTES: the
    /// possible coding systems in priority order, each given the EOL type
    /// the text shows, or with HIGHEST the first of them (nil if none).
    fn coding_detect_system(&mut self, bytes: &[u8], highest: bool) -> Out {
        let mut pass = Pass::new(self.native_stop());
        loop {
            if let Some(found) = self.coding_detect_system_pass(bytes, highest, &mut pass)? { return Ok(found); }
            self.native_poll()?;
            pass = Pass::new(crate::quit::NativeStop::never());
        }
    }

    /// `coding_detect_system` in one PASS, None when that was stopped.
    fn coding_detect_system_pass(&mut self, bytes: &[u8], highest: bool, pass: &mut Pass) -> R<Option<Value>> {
        let undecided = self.intern("undecided");
        let spec = self.coding_required(undecided)?;
        let attrs = self.vector_get(spec, Value::expect_fixnum(0))?;
        let (scan, chosen) = self.detect_scan(bytes, attrs, highest, pass)?;
        if pass.stopped { return Ok(None); }
        let DetectScan { mut info, null_byte, order, .. } = scan;
        let systems = self.coding_category_state(CATEGORY_SYSTEMS);
        let mut val: Vec<Value> = Vec::new();
        if info.rejected & MASK_ANY == MASK_ANY || null_byte {
            info.found = 1 << CATEGORY_RAW_TEXT;
            val.push(self.intern("no-conversion"));
        } else if info.rejected == 0 && info.found == 0 {
            info.found = MASK_ANY;
            val.push(self.vector_get(systems, Value::expect_fixnum(CATEGORY_UNDECIDED))?);
        } else if highest {
            if info.found != 0 {
                // GNU keeps the loop's category, utf-16-auto's mask the
                // byte order it found, and its system.
                let (mut category, system) = chosen.or_else(|| order.last().copied()).unwrap_or((CATEGORY_RAW_TEXT, Value::NIL));
                if category == CATEGORY_UTF_16_AUTO {
                    category = if info.found & 1 << CATEGORY_UTF_16_LE != 0 { CATEGORY_UTF_16_LE } else { CATEGORY_UTF_16_BE };
                }
                info.found = 1 << category;
                val.push(system);
            } else if let Some(&(category, system)) = order.iter().find(|(category, _)| info.rejected & 1 << category == 0) {
                info.found = 1 << category;
                val.push(system);
            }
        } else {
            let mask = info.rejected | info.found;
            let mut extra = 0;
            for &(category, system) in order.iter().rev() {
                if mask & 1 << category == 0 {
                    extra |= 1 << category;
                    if system != Value::NIL { val = vec![system]; }
                }
            }
            let found: Vec<Value> = order.iter().filter(|(category, _)| info.found & 1 << category != 0).map(|&(_, system)| system).collect();
            val.splice(0..0, found);
            info.found |= extra;
        }
        self.choose_coding_eol(bytes, &mut val, info.found, null_byte, pass)?;
        if pass.stopped { return Ok(None); }
        Ok(Some(if highest { val.first().copied().unwrap_or(Value::NIL) } else { self.list(&val) }))
    }

    fn choose_coding_eol(&mut self, bytes: &[u8], val: &mut [Value], found: u32, null_byte: bool, pass: &mut Pass) -> R<()> {
        let normal = (found & !MASK_UTF_16 != 0).then(|| if null_byte { EOL_SEEN_LF } else { detect_eol(bytes, false, pass) });
        let be = found & (1 << CATEGORY_UTF_16_BE | 1 << CATEGORY_UTF_16_BE_NOSIG) != 0;
        let le = found & (1 << CATEGORY_UTF_16_LE | 1 << CATEGORY_UTF_16_LE_NOSIG) != 0;
        let utf16 = (be || le).then(|| detect_eol(bytes, true, pass));
        for name in val.iter_mut() {
            let spec = self.coding_required(*name)?;
            let attrs = self.vector_get(spec, Value::expect_fixnum(0))?;
            let eol = self.vector_get(spec, Value::expect_fixnum(2))?;
            if self.kind(eol) != Kind::Vector { continue }
            let category = self.category_index(attrs, 14)?;
            let seen = match category {
                CATEGORY_UTF_16_BE | CATEGORY_UTF_16_BE_NOSIG => utf16.filter(|_| be),
                CATEGORY_UTF_16_LE | CATEGORY_UTF_16_LE_NOSIG => utf16.filter(|_| le),
                _ => normal,
            };
            if let Some(index) = seen.and_then(eol_index) {
                *name = self.vector_get(eol, Value::expect_fixnum(index))?;
            }
        }
        Ok(())
    }

    /// `detect_coding`'s choice for decoding a process stream's BYTES with
    /// the system NAME (spec SPEC, attributes ATTRS): the system found, given
    /// NAME's own EOL type when NAME specifies one; None when NAME decodes
    /// itself. Runs in stream mode so partial chunks with an odd byte count
    /// are not rejected as UTF-16.
    pub(crate) fn coding_detected_system(&mut self, spec: Value, attrs: Value, bytes: &[u8]) -> R<Option<Value>> {
        let stream = Some(super::super::coding_safe::StreamPass {
            state: crate::subprocess::StreamDecodeState::default(),
            last: false,
            carryover: 0,
        });
        let mut pass = Pass { stream, ..Pass::new(crate::quit::NativeStop::never()) };
        self.coding_detected_system_pass(spec, attrs, bytes, &mut pass)
    }

    /// The system CODING's own detection decodes file BYTES with, CODING
    /// itself when it finds none.
    pub(in crate::prim) fn coding_detect_file(&mut self, bytes: &[u8], coding: Value) -> Out {
        let spec = self.coding_required(coding)?;
        let attrs = self.vector_get(spec, Value::expect_fixnum(0))?;
        let mut pass = Pass { origin: super::Origin::File, ..Pass::new(self.native_stop()) };
        loop {
            let found = self.coding_detected_system_pass(spec, attrs, bytes, &mut pass)?;
            if !pass.stopped { return Ok(found.unwrap_or(coding)); }
            self.native_poll()?;
            pass = Pass { origin: super::Origin::File, ..Pass::new(crate::quit::NativeStop::never()) };
        }
    }

    pub(super) fn coding_detected_system_pass(&mut self, spec: Value, attrs: Value, bytes: &[u8], pass: &mut Pass) -> R<Option<Value>> {
        let (found, eol_seen) = self.coding_detect_pass(bytes, attrs, pass)?;
        if pass.stopped { return Ok(None); }
        let eols = self.vector_get(spec, Value::expect_fixnum(2))?;
        let Some(mut found) = found else {
            // Nothing detected (ASCII): an undecided system still takes
            // the EOL the scan saw (adjust_coding_eol_type), so ASCII text
            // decodes as undecided-unix, as GNU reports it.
            if self.vector_get(attrs, Value::expect_fixnum(3))? == self.intern("undecided") && self.kind(eols) == Kind::Vector
                && let Some(index) = eol_seen {
                return Ok(Some(self.vector_get(eols, Value::expect_fixnum(index))?));
            }
            return Ok(None);
        };
        if self.kind(eols) != Kind::Vector {
            let found_spec = self.coding_required(found)?;
            let found_eols = self.vector_get(found_spec, Value::expect_fixnum(2))?;
            if self.kind(found_eols) == Kind::Vector {
                let index = ["unix", "dos", "mac"].iter().position(|e| eols == self.intern(e)).unwrap_or(0);
                found = self.vector_get(found_eols, Value::expect_fixnum(index))?;
            }
        }
        Ok(Some(found))
    }

    /// The ISO categories' systems, as `detect_coding_iso_2022` sets them
    /// up (`setup_iso_safe_charsets` for a full-support system), and the
    /// registry's ISO charset table.
    fn iso_context(&mut self, systems: Value, inhibit_ied: bool) -> R<IsoContext> {
        let mut found: [Option<(Vec<u8>, i64)>; 6] = Default::default();
        for (category, slot) in found.iter_mut().enumerate() {
            let system = self.vector_get(systems, Value::expect_fixnum(category))?;
            if system == Value::NIL { continue }
            let spec = self.coding_required(system)?;
            let attrs = self.vector_get(spec, Value::expect_fixnum(0))?;
            let flags = self.vector_get(attrs, Value::expect_fixnum(23))?.integer_value().unwrap_or(0);
            let safe = self.iso_safe_charsets(attrs, flags)?;
            *slot = Some((safe, flags));
        }
        let latin = self.intern("latin-extra-code-table");
        let latin_extra = match self.variable_value(latin)?.filter(|&table| self.kind(table) == Kind::Vector) {
            Some(table) => Some((0..256).map(|i| self.vector_get(table, Value::expect_fixnum(i)).map(|v| v != Value::NIL)).collect::<std::result::Result<Vec<_>, _>>()?),
            None => None,
        };
        Ok(IsoContext { systems: found, iso: self.vm.charsets.iso.clone(), latin_extra, inhibit_ied })
    }

    fn probe_detect_slot(
        &mut self,
        valids: Value,
        table: Option<Value>,
        check_latin_extra: bool,
        c: u8,
        cache: &mut CharsetDetectCache,
    ) -> R<u16> {
        let entry = self.vector_get(valids, Value::expect_fixnum(c))?;
        if entry == Value::NIL { return Ok(SLOT_REJECT); }
        if (0x80..0xA0).contains(&c) && check_latin_extra {
            let extra = match table { Some(t) => self.vector_get(t, Value::expect_fixnum(c))?, None => Value::NIL };
            if extra == Value::NIL { return Ok(SLOT_REJECT); }
        }
        let start = cache.entries.len();
        for id in self.coding_valid_charsets(entry)? {
            let codes = self.charset_record_of(id).codes;
            let dim = usize::from(codes.dimension);
            if dim == 0 { continue; }
            if dim == 1 && cache.entries.len() == start {
                return Ok(SLOT_ACCEPT1);
            }
            cache.entries.push((dim, codes.bytes));
        }
        if cache.entries.len() == start {
            return Ok(SLOT_REJECT);
        }
        let idx = u16::try_from(cache.spans.len()).map_err(|_| Fault::Error("charset detect cache overflow".into()))?;
        cache.spans.push((start, cache.entries.len()));
        Ok(SLOT_MULTI_BASE + idx)
    }

    /// coding.c `detect_coding_charset` over BYTES for SYSTEM, the system set
    /// up for the charset category: every code must start at a byte its
    /// charset-valids entry accepts and fit the code space of one of the
    /// entry's charsets; an 8-bit byte makes it found. For an `iso-8859-` or
    /// `iso-latin-` system a C1 byte also needs `latin-extra-code-table`.
    fn detect_charset(&mut self, system: Value, bytes: &[u8], head_ascii: usize, info: &mut DetectInfo, pass: &mut Pass) -> R<bool> {
        info.checked |= 1 << CATEGORY_CHARSET;
        let spec = self.coding_required(system)?;
        let attrs = self.vector_get(spec, Value::expect_fixnum(0))?;
        let valids = self.vector_get(attrs, Value::expect_fixnum(16))?;
        let name = self.symbol_name(system)?;
        let check_latin_extra = name.starts_with("iso-8859-") || name.starts_with("iso-latin-");
        let symbol = self.intern("latin-extra-code-table");
        let table = self.variable_value(symbol)?.filter(|&table| self.kind(table) == Kind::Vector);
        let mut at = if self.vector_get(attrs, Value::expect_fixnum(5))? == Value::NIL { 0 } else { head_ascii };
        let mut found = false;
        let mut next = at + CHUNK;
        let mut cache = CharsetDetectCache::new();
        let accepted = loop {
            if !pass.goes_on(at, &mut next) { return Ok(false) }
            let Some(&c) = bytes.get(at) else { break true };
            at += 1;
            let mut slot = cache.slots[usize::from(c)];
            if slot == SLOT_UNKNOWN {
                slot = self.probe_detect_slot(valids, table, check_latin_extra, c, &mut cache)?;
                cache.slots[usize::from(c)] = slot;
            }
            if slot == SLOT_REJECT { break false }
            if c >= 0x80 { found = true; }
            if slot >= SLOT_MULTI_BASE {
                let (s, e) = cache.spans[usize::from(slot - SLOT_MULTI_BASE)];
                if !match_detect_multi(&cache.entries[s..e], bytes, &mut at) { break false }
            }
        };
        let bit = 1 << CATEGORY_CHARSET;
        if accepted { info.found |= if found { bit } else { 0 }; } else { info.rejected |= bit; }
        Ok(accepted)
    }
}

/// Advance AT across multi-byte charsets, carrying IDX across the list as GNU does.
fn match_detect_multi(charsets: &[(usize, [u8; 8])], bytes: &[u8], at: &mut usize) -> bool {
    let mut idx = 1usize;
    for &(dim, code_bytes) in charsets {
        while idx < dim {
            let Some(&b) = bytes.get(*at) else { return false };
            *at += 1;
            let byte = (dim - 1 - idx) * 2;
            if !(code_bytes[byte]..=code_bytes[byte + 1]).contains(&b) { break }
            idx += 1;
        }
        if idx == dim { return true }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::quit::{NativeStop, query_polls};

    type Detect<'a> = &'a mut dyn FnMut(&mut DetectInfo, &mut Pass) -> bool;

    #[test]
    fn a_stopped_detector_decides_nothing() {
        let mut vm = crate::Vm::new();
        vm.eval_source("(progn
            (define-charset-internal 'probe-high 1 [128 255 0 0 0 0 0 0] 128 255 nil nil nil nil nil nil 256 nil nil nil nil nil)
            (define-coding-system-internal 'probe-charset ?C 'charset '(ascii probe-high) t nil nil nil nil ?? nil nil 'unix))").unwrap();
        let mut leaf = Leaf::new(&mut vm);
        let system = leaf.intern("probe-charset");
        let iso = IsoContext { systems: Default::default(), iso: Vec::new(), latin_extra: None, inhibit_ied: false };
        // Big5 and Shift-JIS characters, and one run of ISO-8 codes.
        let bytes = vec![0xE1; 4 * CHUNK];
        // One composite character, which ends before a lead of two bytes.
        let mut composite = vec![0xE1; 4 * CHUNK];
        composite[0] = 0x80;
        let mut mule_bytes = [1; 256];
        mule_bytes[0xE1] = 2;
        let check = |name: &str, detect: Detect<'_>| {
            for stop in [Some(1), None] {
                let (mut info, pass) = (DetectInfo::default(), &mut Pass::new(NativeStop::never()));
                let (complete, asked) = query_polls::count(stop, || detect(&mut info, pass));
                assert_eq!((complete, pass.stopped), (stop.is_none(), stop.is_some()), "{name}");
                assert!(if stop.is_some() { asked == 1 } else { asked >= 3 }, "{name} asked {asked} times");
                if stop.is_some() { assert_eq!((info.found, info.rejected), (0, 0), "{name}"); }
            }
        };
        check("iso-2022", &mut |info, pass| detect_iso_2022(&bytes, 0, &iso, info, pass));
        check("line ends", &mut |_, pass| { detect_eol(&bytes, false, pass); !pass.stopped });
        check("shift-jis", &mut |info, pass| detect_sjis(&bytes, 0, 0xEF, info, pass));
        check("big5", &mut |info, pass| detect_big5(&bytes, 0, info, pass));
        check("emacs-mule", &mut |info, pass| detect_emacs_mule(&bytes, 0, &mule_bytes, info, pass));
        check("emacs-mule composite", &mut |info, pass| detect_emacs_mule(&composite, 0, &mule_bytes, info, pass));
        check("charset", &mut |info, pass| matches!(leaf.detect_charset(system, &bytes, 0, info, pass), Ok(true)));
    }

    #[test]
    fn detect_charset_lazy_cache_preserves_malformed_unused_fallback_latin_extra_and_eof() {
        let mut vm = crate::Vm::new();
        vm.eval_source("(progn
            (define-charset-internal 'r4-dim2 2 [64 90 160 170 0 0 0 0] 41024 43610 nil nil nil nil nil nil 1000 nil nil nil nil nil)
            (define-charset-internal 'r4-dim3 3 [48 57 97 122 160 170 0 0] nil nil nil nil nil nil nil nil 2000 nil nil nil nil nil)
            (define-coding-system-internal 'r4-multi ?M 'charset '(ascii r4-dim2 r4-dim3) t nil nil nil nil ?? nil nil 'unix)
            (define-charset-internal 'r4-lat1 1 [128 255 0 0 0 0 0 0] 128 255 nil nil nil nil nil nil 128 nil nil nil nil nil)
            (define-coding-system-internal 'iso-8859-r4 ?L 'charset '(ascii r4-lat1) t nil nil nil nil ?? nil nil 'unix))").unwrap();
        let mut leaf = Leaf::new(&mut vm);
        let multi = leaf.intern("r4-multi");
        let latin = leaf.intern("iso-8859-r4");
        let bogus = leaf.intern("bogus-unused");
        let Ok(spec) = leaf.coding_required(multi) else { panic!("spec") };
        let Ok(attrs) = leaf.vector_get(spec, Value::expect_fixnum(0)) else { panic!("attrs") };
        let Ok(valids) = leaf.vector_get(attrs, Value::expect_fixnum(16)) else { panic!("valids") };
        assert!(leaf.vector_set(valids, Value::expect_fixnum(255), bogus).is_ok());
        let pass = &mut Pass::new(NativeStop::never());
        // Unused malformed slot 255 never errors; dim2 fails byte 2 (0x20), dim3 consumes byte 3 ('a') + byte 4 ('0')?
        // Wait: dim2 fails on 0x20 (idx stays 1), then dim3 checks idx=1 against 'a' (97..122) and idx=2 against '0' (48..57)!
        let mut info = DetectInfo::default();
        assert!(matches!(leaf.detect_charset(multi, &[160, 65, 160, 0x20, b'a', b'0', 160, 65], 0, &mut info, pass), Ok(true)));
        assert_ne!(info.found & (1 << CATEGORY_CHARSET), 0);
        // Malformed slot 255 DOES error when actually encountered!
        let mut info_err = DetectInfo::default();
        assert!(leaf.detect_charset(multi, &[255], 0, &mut info_err, pass).is_err());
        // Truncated multi-byte sequence at EOF rejects.
        let mut info_eof = DetectInfo::default();
        assert!(matches!(leaf.detect_charset(multi, &[160], 0, &mut info_eof, pass), Ok(false)));
        assert_ne!(info_eof.rejected & (1 << CATEGORY_CHARSET), 0);
        // C1 byte 0x85 rejected for iso-8859-r4 without latin-extra-code-table, accepted with it.
        let mut info_c1 = DetectInfo::default();
        assert!(matches!(leaf.detect_charset(latin, &[0x85], 0, &mut info_c1, pass), Ok(false)));
        vm.eval_source("(progn (setq latin-extra-code-table (make-vector 256 nil)) (aset latin-extra-code-table #x85 t))").unwrap();
        let mut leaf = Leaf::new(&mut vm);
        let mut info_c1_ok = DetectInfo::default();
        assert!(matches!(leaf.detect_charset(latin, &[0x85, 0x85], 0, &mut info_c1_ok, pass), Ok(true)));
        assert_ne!(info_c1_ok.found & (1 << CATEGORY_CHARSET), 0);
        // Dimension-3 idx-carry test (R4-F4): first dim-3 charset accepts lead 160 + 'a' (idx -> 2),
        // rejects ' ' at idx=2; second dim-3 charset accepts 'A' at final idx=2 (fails if idx resets to 1).
        vm.eval_source("(progn
            (define-charset-internal 'r4-d3a 3 [48 57 97 97 160 160 0 0] nil nil nil nil nil nil nil nil 3000 nil nil nil nil nil)
            (define-charset-internal 'r4-d3b 3 [65 65 48 57 160 160 0 0] nil nil nil nil nil nil nil nil 4000 nil nil nil nil nil)
            (define-coding-system-internal 'r4-d3carry ?D 'charset '(ascii r4-d3a r4-d3b) t nil nil nil nil ?? nil nil 'unix))").unwrap();
        let mut leaf = Leaf::new(&mut vm);
        let carry = leaf.intern("r4-d3carry");
        let mut carry_ok = DetectInfo::default();
        assert!(matches!(leaf.detect_charset(carry, &[160, b'a', b' ', b'A'], 0, &mut carry_ok, pass), Ok(true)));
        assert_ne!(carry_ok.found & (1 << CATEGORY_CHARSET), 0);
        let mut carry_bad = DetectInfo::default();
        assert!(matches!(leaf.detect_charset(carry, &[160, b'a', b' ', b'B'], 0, &mut carry_bad, pass), Ok(false)));
    }
}
