//! A pane header's text measured and cut in columns under the buffer's
//! width rule (a wide character two, an icon in a private-use area one):
//! a buffer's name cut in its middle, its extension kept when it fits, a
//! status at its end, each with one `…` of its columns; a header line
//! after its last whole segment that fits.
use super::render::PieceOut;
use super::click::ClickPiece;
use crate::width_rule::WidthRule;
use std::borrow::Cow;

/// The columns C takes under RULE: an icon in a private-use area one.
fn char_columns(c: char, rule: Option<&WidthRule>) -> usize {
    if c.is_ascii() || matches!(c, '\u{E000}'..='\u{F8FF}' | '\u{F0000}'..='\u{FFFFD}' | '\u{100000}'..='\u{10FFFD}') { 1 } else { rule.map_or(1, |r| r.width(c as u32)) }
}

/// The columns S takes under RULE (`char_columns`).
pub(super) fn text_columns(s: &str, rule: Option<&WidthRule>) -> usize {
    if s.is_ascii() { return s.len(); }
    s.chars().map(|c| char_columns(c, rule)).sum()
}

/// The end of TEXT's longest prefix of at most ROOM columns under RULE.
fn fitting(text: &str, room: usize, rule: Option<&WidthRule>) -> usize {
    let mut used = 0;
    text.char_indices().find(|&(_, c)| { used += char_columns(c, rule); used > room }).map_or(text.len(), |(at, _)| at)
}

/// The start of TEXT's longest suffix of at most ROOM columns under RULE.
fn fitting_tail(text: &str, room: usize, rule: Option<&WidthRule>) -> usize {
    let mut used = 0;
    text.char_indices().rev().find(|&(_, c)| { used += char_columns(c, rule); used > room }).map_or(0, |(at, c)| at + c.len_utf8())
}

/// The columns an ellipsis takes under RULE: two in a language
/// environment that makes `…` wide.
fn ellipsis(rule: Option<&WidthRule>) -> usize { char_columns('…', rule) }

/// Keep both ends of a name. As in the completion panel, divide the
/// stem around the ellipsis if its extension leaves room for both ends.
pub(super) fn middle_cut<'a>(name: &'a str, width: usize, rule: Option<&WidthRule>) -> Cow<'a, str> {
    let ell = ellipsis(rule);
    if text_columns(name, rule) <= width { return Cow::Borrowed(name); }
    if width <= ell { return Cow::Borrowed(&name[..fitting(name, width, rule)]); }
    let room = width - ell;
    let extension = name.rsplit_once('.')
        .filter(|(stem, ext)| !stem.is_empty() && !stem.ends_with('/') && !ext.contains(['/', ' ', '…']))
        .map_or(0, |(_, ext)| 1 + text_columns(ext, rule));
    let stem = if extension + 2 <= room { room - extension } else { room };
    let head = stem.div_ceil(2);
    let (left, right) = (fitting(name, head, rule), fitting_tail(name, room - head, rule));
    // A second cut can reach the first ellipsis if the extension no longer fits.
    let prefix = name[..left].split('…').next().unwrap_or_default();
    Cow::Owned(format!("{prefix}…{}", &name[right..]))
}

/// Where TEXT is cut to fit ROOM columns under RULE before an ellipsis:
/// after its longest prefix that fits, back to the blank before a word it
/// would split where that keeps 55 percent of ROOM, and before any
/// blank or `·`, `:`, `-` or `,` it would leave dangling.
fn word_cut(text: &str, room: usize, rule: Option<&WidthRule>) -> usize {
    let gap = |c: char| matches!(c, ' ' | '·' | ':' | '-' | ',');
    let mut cut = fitting(text, room, rule);
    let split = text[cut..].chars().next().is_some_and(|c| !gap(c)) && text[..cut].chars().next_back().is_some_and(|c| !gap(c));
    if split && let Some(blank) = text[..cut].rfind(' ') && text_columns(&text[..blank], rule) * 100 >= room * 55 { cut = blank; }
    text[..cut].trim_end_matches(gap).len()
}

/// Where TEXT is cut to WIDTH columns under RULE, and whether an ellipsis
/// follows: none where it fits, or where WIDTH holds no more than one.
pub(super) fn ellipsis_cut(text: &str, width: usize, rule: Option<&WidthRule>) -> (usize, bool) {
    let ell = ellipsis(rule);
    if text_columns(text, rule) <= width { return (text.len(), false); }
    if width <= ell { return (fitting(text, width, rule), false); }
    (word_cut(text, width - ell, rule), true)
}

/// Where TEXT, a header line of segments parted by two blanks or ` · `,
/// is cut to ROOM columns under RULE, and whether an ellipsis follows:
/// after its last whole segment that fits, none; else its first segment
/// cut with one (`ellipsis_cut`), or nothing where that leaves under four
/// columns.
pub(super) fn segment_cut(text: &str, room: usize, rule: Option<&WidthRule>) -> (usize, bool) {
    let fit = if text.is_ascii() { room.min(text.len()) } else { fitting(text, room, rule) };
    if fit == text.len() { return (fit, false); }
    // Measure the prefix once. A separator can extend past its end
    // because none of the trailing blanks or dots will be painted.
    let last = text.len() - text[fit..].trim_start_matches([' ', '·']).len();
    if let Some(at) = SEGMENT_GAPS.into_iter().filter_map(|gap| text[..last].rfind(gap)).max() {
        let whole = text[..at].trim_end_matches([' ', '·']);
        if !whole.trim_start().is_empty() { return (whole.len(), false); }
    }
    let (cut, ell) = ellipsis_cut(text, room, rule);
    if text_columns(text[..cut].trim_start(), rule) < 4 { (0, false) } else { (cut, ell) }
}

pub(super) fn kept_pieces(pieces: &[PieceOut], columns: usize) -> Vec<bool> {
    let mut keep = vec![true; pieces.len()];
    kept_width(pieces, columns, |i| keep[i] = false);
    keep
}

fn kept_width(pieces: &[PieceOut], columns: usize, drop_at: impl FnMut(usize)) -> usize {
    let width: usize = pieces.iter().map(|p| p.width).sum();
    if width <= columns { return width; }
    let mut ranked: Vec<_> = pieces.iter().enumerate().filter_map(|(i, p)| Some((p.priority?, i))).collect();
    drop_ranked(pieces, &mut ranked, width, columns, drop_at)
}

fn drop_ranked(pieces: &[PieceOut], ranked: &mut [(i64, usize)], mut width: usize, columns: usize,
               mut drop_at: impl FnMut(usize)) -> usize {
    ranked.sort_by_key(|&(prio, i)| (prio, std::cmp::Reverse(i)));
    for &(_, i) in ranked.iter() {
        if width <= columns { break; }
        drop_at(i);
        width -= pieces[i].width;
    }
    width
}

const GAP: &str = " · ";
const SEGMENT_GAPS: [&str; 2] = ["  ", GAP];
pub(super) const MAX_STATUS: usize = 40;

pub(super) fn needs_fit(pieces: &[PieceOut], columns: usize) -> bool {
    let mut total = 0;
    pieces.iter().any(|p| {
        total += p.width;
        total > columns || (p.width > MAX_STATUS && p.name.as_deref() == Some("process"))
    })
}

#[derive(Clone, Copy, Debug, Default)]
struct Widths {
    back: usize,
    tab: usize,
    status: usize,
    line: usize,
}

/// The minimum useful tab shows its icon and the start of its name.
/// A missing higher reservation precludes all lower ones. Finish the
/// name and fit ranked pieces before spending space on counts and keys.
fn budget(columns: usize, want: Widths, status: &str, menu: usize, rule: Option<&WidthRule>,
          pieces: &[PieceOut]) -> Widths {
    let mut have = Widths::default();
    if want.back > columns { return have; }
    have.back = want.back;
    let mut free = columns - have.back;
    if want.tab.min(8) > free { return have; }
    have.tab = want.tab.min(8);
    free -= have.tab;
    let mut parts = status.split(GAP);
    let outcome = text_columns(parts.next().unwrap_or_default(), rule);
    if outcome <= free.min(want.status) {
        have.status = outcome;
        free -= outcome;
        if menu <= free {
            have.line = menu;
            free -= menu;
        }
    } else if !status.contains(GAP) {
        // A free-form status can use even part of its request.
        have.status = free.min(want.status);
        free -= have.status;
    }
    // Leave a blank between the shortened tab and the outcome on a visit.
    if have.back > 0 && have.status > 0 && free > 0 && want.tab > have.tab + free { free -= 1; }
    let more = (want.tab - have.tab).min(free);
    have.tab += more;
    free -= more;
    if have.status < outcome || have.line < menu { return have; }
    free -= ranked_width(pieces, free);
    for count in parts {
        let extra = text_columns(GAP, rule) + text_columns(count, rule);
        if extra > free || have.status + extra > want.status { break; }
        have.status += extra;
        free -= extra;
    }
    have.line = want.line.min(have.line + free);
    have
}

/// These pieces have their own budget even at a custom low priority.
fn fits_separately(piece: &PieceOut) -> bool {
    matches!(piece.name.as_deref(), Some("process" | "header-line" | "view-help"))
}

/// Reserve indicators above the counts in the usual drop order.
/// Lower-ranked pieces (column shortcuts, branch) still yield to them.
fn ranked_width(pieces: &[PieceOut], free: usize) -> usize {
    let mut total = 0;
    let mut ranks = Vec::new();
    for (i, p) in pieces.iter().enumerate() {
        let Some(rank) = p.priority else { continue };
        if rank <= super::spec::PROCESS_PRIORITY || p.width == 0 || fits_separately(p) { continue; }
        total += p.width;
        ranks.push((rank, i));
    }
    if total > free { drop_ranked(pieces, &mut ranks, total, free, |_| {}) } else { total }
}

/// A marked outcome can follow a count (grep). Budget it first but
/// retain the mode's original order when both fit.
fn process_parts(piece: &PieceOut) -> Cow<'_, str> {
    let Some(at) = piece.reserve.filter(|&at| at > 0) else { return Cow::Borrowed(&piece.text) };
    let (counts, result) = piece.text.split_at(at);
    let lead = &counts[..counts.len() - counts.trim_start().len()];
    // A browser can have zoom and download badges after the marked state.
    let (word, tail) = result.split_at(result.find(' ').unwrap_or(result.len()));
    Cow::Owned(format!("{lead}{word}{GAP}{}{tail}", counts.trim_start().trim_end_matches(GAP)))
}

fn view_action(piece: &PieceOut) -> bool {
    matches!(piece.name.as_deref(), Some("view-first" | "view-second" | "view-third"))
}

/// A view menu may be a separate segment beside a column header or
/// the last key on the embedded line. The line includes its opening gap.
fn measure(pieces: &[PieceOut], columns: usize, rule: Option<&WidthRule>, name_without_mode: Option<&str>)
    -> (Widths, usize, bool) {
    let mut want = Widths::default();
    let mut space = columns;
    let mut status = Cow::Borrowed("");
    let mut menu = 0;
    let mut tab = None;
    let mut used = 0;
    let mut actions = false;
    // Empty action slots still set the drop order. Without a ranked
    // action the entire row has to fit before the label can return.
    let lowest = pieces.iter().filter(|p| view_action(p)).filter_map(|p| p.priority).min().unwrap_or(i64::MIN);
    for p in pieces {
        if p.priority.is_none_or(|rank| rank >= lowest) || fits_separately(p) { used += p.width; }
        actions |= p.width > 0 && view_action(p);
        match p.name.as_deref() {
            Some("return") => want.back = p.width,
            Some("tab") => tab = Some(p),
            Some("process") => { want.status = p.width; status = process_parts(p); }
            Some("view-help") if !p.text.contains(GAP) && p.width > 0 => {
                menu = p.width;
                want.line = p.width;
            }
            Some("header-line") if p.width > 0 => {
                want.line = p.width;
                if let Some(at) = p.reserve {
                    menu = p.text.len() - p.text.trim_start().len() + text_columns(&p.text[at..], rule);
                }
            }
            _ if p.priority.is_none() => space = space.saturating_sub(p.width),
            _ => {}
        }
    }
    // A label returns only once all the actions fit together. Filling
    // gaps between actions would make it disappear again on widening.
    let view = actions || menu > 0;
    let hide = view && used > columns;
    if let Some(tab) = tab {
        want.tab = if hide { unlabelled_width(tab, name_without_mode, rule) } else { tab.width };
    }
    if view && !hide && want.status <= MAX_STATUS { return (want, menu, false); }
    if want.line == 0 && want.status == 0 && want.back == 0 { return (want, 0, hide); }
    // The bare header line needs one column beyond right-align.
    if want.status == 0 && want.line > 0 { space = space.saturating_sub(super::embed::ROOM - 1); }
    want.status = want.status.min(MAX_STATUS);
    (budget(space, want, &status, menu, rule, pieces), menu, hide)
}

/// Replace a span within one piece, moving its faces and click boundaries
/// together. A shortened name stays a buffer-name click target.
fn splice(p: &mut PieceOut, start: usize, end: usize, replacement: &str) {
    if start == end { return; }
    let shift = |at: usize| {
        if at <= start { at } else if at < end { start } else { at - (end - start) + replacement.len() }
    };
    p.reserve = p.reserve.filter(|at| !(start..end).contains(at)).map(shift);
    p.runs.retain_mut(|r| {
        r.bytes = shift(r.bytes.start)..shift(r.bytes.end);
        !r.bytes.is_empty()
    });
    let mut at = 0;
    p.clicks.retain_mut(|c| {
        let next = at + c.len();
        *c = c.cut(shift(next) - shift(at));
        at = next;
        c.len() > 0
    });
    p.text.replace_range(start..end, replacement);
}

/// Byte span of the buffer name and start of the optional two-space
/// mode suffix, before the tab's closing pad.
fn tab_parts(p: &PieceOut) -> (Option<std::ops::Range<usize>>, Option<usize>) {
    let mut at = 0;
    let mut name = None;
    for &click in &p.clicks {
        match click {
            ClickPiece::BufferName(n) => name = Some(at..at + n),
            ClickPiece::ModeName(_) => return (name, Some(at.saturating_sub(2))),
            _ => {}
        }
        at += click.len();
    }
    (name, None)
}

/// The embedded tab's share protects the line until we know its width.
/// Use only columns left after every segment, including the alignment gap.
pub(super) fn restore_name(pieces: &mut [PieceOut], columns: usize, rule: Option<&WidthRule>, full: &str, maximum: usize) {
    // A live line such as a chat timer must not resize the name on each tick.
    if !pieces.iter().any(|p| p.name.as_deref() == Some("header-line") && p.reserve.is_some()) { return; }
    let used = kept_width(pieces, columns, |_| {});
    // Keep the blank that budget leaves before a visit's outcome.
    let gap = usize::from(pieces.iter().any(|p| p.name.as_deref() == Some("return") && p.width > 0));
    let Some(tab) = pieces.iter_mut().find(|p| p.name.as_deref() == Some("tab")) else { return };
    let (Some(span), _) = tab_parts(tab) else { return };
    let before = text_columns(&tab.text[span.clone()], rule);
    let limit = maximum.min(before + columns.saturating_sub(used + gap));
    if limit <= before { return; }
    let shown = middle_cut(full, limit, rule);
    if text_columns(&shown, rule) > before {
        splice(tab, span.start, span.end, &shown);
        tab.width = text_columns(&tab.text, rule);
    }
}

/// The name may already have yielded columns to the mode at the
/// embedded tab's limit. Count them again when the label goes.
fn unlabelled_width(tab: &PieceOut, longer: Option<&str>, rule: Option<&WidthRule>) -> usize {
    let (name, mode) = tab_parts(tab);
    let Some(end) = mode else { return tab.width };
    let width = text_columns(&tab.text[..end], rule) + 1;
    match (name, longer) {
        (Some(range), Some(full)) => width - text_columns(&tab.text[range], rule) + text_columns(full, rule),
        _ => width,
    }
}

/// Give up the mode label first. Only the buffer name is elastic:
/// keep the icon, modified or read-only glyph, narrowing mark and pads.
fn fit_tab(p: &mut PieceOut, room: usize, rule: Option<&WidthRule>, longer: Option<&str>) {
    if room == 0 { p.cut((0, false), None); return; }
    let (name, mode) = tab_parts(p);
    if let Some(end) = mode {
        p.cut((end, false), None);
        p.push_plain(" ", None);
    }
    let Some(range) = name else { p.cap(room, None, rule); return };
    let fixed = text_columns(&p.text[..range.start], rule) + text_columns(&p.text[range.end..], rule);
    let limit = room.saturating_sub(fixed);
    if let Some(full) = longer {
        splice(p, range.start, range.end, &middle_cut(full, limit, rule));
    } else {
        match middle_cut(&p.text[range.clone()], limit, rule) {
            Cow::Owned(short) => splice(p, range.start, range.end, &short),
            Cow::Borrowed(prefix) => splice(p, range.start + prefix.len(), range.end, ""),
        }
    }
}

/// Fit a pane after expansion, before optional pieces compete by rank.
pub(super) fn fit(pieces: &mut [PieceOut], columns: usize, rule: Option<&WidthRule>, name_without_mode: Option<&str>) {
    let (room, menu, hide) = measure(pieces, columns, rule, name_without_mode);
    let longer = name_without_mode.filter(|_| hide);
    for p in pieces {
        let face = p.runs.last().map(|r| r.face);
        match p.name.as_deref() {
            Some("return") if room.back == 0 => p.cut((0, false), None),
            Some("tab") if p.width > room.tab || longer.is_some() => fit_tab(p, room.tab, rule, longer),
            Some("process") => {
                if p.reserve.is_some() || p.text.contains(GAP) {
                    if p.width > room.status && let Some(at) = p.reserve {
                        let lead = p.text.len() - p.text.trim_start().len();
                        splice(p, lead.min(at), at, "");
                    }
                    p.cut((fitting(&p.text, room.status, rule), false), None);
                } else {
                    p.cap(room.status, face, rule);
                }
                p.priority = None;
            }
            Some("view-help") if menu > 0 => {
                if room.line < menu { p.cut((0, false), None); }
                p.priority = None;
            }
            Some("header-line") if p.reserve.is_some() && menu > 0 => {
                fit_hints(p, room.line, menu, rule);
                p.priority = None;
            }
            Some("header-line") => p.cut(segment_cut(&p.text, room.line, rule), face),
            _ => continue,
        }
        p.width = text_columns(&p.text, rule);
    }
}

/// View hints have faces but no click properties. Remove a contiguous
/// range of whole actions before the final key, preserving its face.
fn fit_hints(p: &mut PieceOut, room: usize, menu: usize, rule: Option<&WidthRule>) {
    if room < menu { p.cut((0, false), None); return; }
    if p.width <= room { return; }
    let mut start = p.text.len() - p.text.trim_start().len();
    let mut free = room - menu;
    for (at, _) in p.text.match_indices(' ') {
        if at < start { continue; }
        let Some(gap) = SEGMENT_GAPS.into_iter().find(|&gap| p.text[at..].starts_with(gap)) else { continue };
        let end = p.text.len() - p.text[at + gap.len()..].trim_start_matches(' ').len();
        let width = text_columns(&p.text[start..end], rule);
        if width > free { break; }
        start = end;
        free -= width;
    }
    if let Some(end) = p.reserve { splice(p, start.min(end), end, ""); }
}

/// A mode already named by the tab, alone or as its title before a colon
/// or a middle dot ("Log · main").
pub(super) fn repeats_mode(full: &str, label: &str) -> bool {
    let name = full.trim_matches('*').trim();
    let titles = |gap: &str| name.split_once(gap).is_some_and(|(title, _)| label.eq_ignore_ascii_case(title));
    label.eq_ignore_ascii_case(name) || titles(":") || titles(" · ")
}

/// The columns a tab's buffer name may take beside an embedded header
/// line, and whether its mode's name still shows: the whole tab, OVERHEAD
/// columns of pads, icon and glyphs, NAME of its buffer's name and MODE of
/// its mode's name and gap, in 48% of COLUMNS (18 at least), so the header
/// line keeps the rest. Name and mode show whole where they fit; else the
/// mode's name stays on a pane of 70 columns that leaves the name 18, and
/// goes on any other, the name keeping 14 columns at least.
pub(super) fn embedded_name_budget(columns: usize, overhead: usize, name: usize, mode: usize) -> (usize, bool) {
    let pill = (columns * 48 / 100).max(18);
    let fits = overhead + name + mode <= pill;
    if mode > 0 && (fits || (columns >= 70 && pill.saturating_sub(overhead + mode) >= 18)) { return (pill - overhead - mode, true); }
    (pill.saturating_sub(overhead).max(14), false)
}

#[cfg(test)]
mod tests {
    use super::{ClickPiece, PieceOut, fit, kept_pieces, Widths, budget, embedded_name_budget, fit_tab, middle_cut, segment_cut, word_cut};

    fn piece(name: &str, text: &str, rank: Option<i64>, mark: Option<&str>) -> PieceOut {
        let mut p = PieceOut::new(Some(name.into()), rank);
        p.push_plain(text, None);
        p.reserve = mark.map(|m| text.find(m).unwrap());
        p.width = text.chars().count();
        p
    }

    #[test]
    fn repository_state_yields_one_part_at_a_time_before_the_menu_key() {
        let path = " ▣ ~/Worktrees/romacs/ui-lang-b3/";
        let trunk = format!("{path}  against ⎇ beta");
        let trees = format!("{trunk}  60 worktrees");
        let branches = format!("{trees}  12 branches");
        let review = format!("{branches}  3 dirty  ? keys");
        let review = review.as_str();
        let log = " ● ui-lang-b3-menus  RET change · i message · ? keys";
        for (text, room, expected) in [
            (review, 85, format!("{branches}  ? keys")),
            (review, 75, format!("{trees}  ? keys")),
            (review, 60, format!("{trunk}  ? keys")),
            (review, 46, format!("{path}  ? keys")),
            (review, 38, " ? keys".into()),
            (log, 46, " ● ui-lang-b3-menus  RET change · ? keys".into()),
            (log, 38, " ● ui-lang-b3-menus  ? keys".into()),
        ] {
            let mut line = piece("header-line", text, Some(85), Some("? keys"));
            super::fit_hints(&mut line, room, 7, None);
            assert_eq!(line.text, expected, "{room}");
            assert_eq!(line.reserve, Some(expected.len() - "? keys".len()));
        }
    }

    #[test]
    fn renamed_occur_uses_only_spare_columns_up_to_the_name_limit() {
        let name = "*Occur: a rather long search in journal.el*";
        let hints = "RET open · e edit · g refresh · ? keys";
        for (columns, maximum, expected) in [(95, 48, 43), (95, 41, 41), (86, 48, 41), (74, 48, 29)] {
            let (limit, _) = embedded_name_budget(columns, 6, name.len(), 0);
            let short = middle_cut(name, limit, None);
            let mut tab = piece("tab", &format!(" O {short} • "), None, None);
            tab.clicks = vec![ClickPiece::Plain(3), ClickPiece::BufferName(short.len()), ClickPiece::Plain(" • ".len())];
            let mut row = [tab, PieceOut::blank(), piece("header-line", hints, Some(85), Some("? keys"))];
            assert!(!super::needs_fit(&row, columns));
            super::restore_name(&mut row, columns, None, name, maximum);
            let shown = middle_cut(name, expected, None);
            assert_eq!(row[0].text, format!(" O {shown} • "));
            assert_eq!(row[0].width, expected + 6);
            assert_eq!(super::tab_parts(&row[0]).0, Some(3..3 + shown.len()));
            assert_eq!(row[2].text, hints);
        }
    }

    #[test]
    fn a_capped_status_cannot_reserve_text_past_its_cut() {
        for prefix in ["x", "λ", "漢", "a\u{301}"] {
            let text = format!("{}failed", prefix.repeat(55));
            let mut status = piece("process", &text, Some(55), Some("failed"));
            status.cap(super::MAX_STATUS, None, None);
            status.width = super::text_columns(&status.text, None);
            fit(std::slice::from_mut(&mut status), 35, None, None);
            assert_eq!(status.reserve, None);
            assert!(status.width <= 35);
        }
    }

    #[test]
    fn view_keys_precede_the_mode_label_at_every_width() {
        for (name, line, mark, threshold) in [
            ("view-first", "  RET open ·", None, 50),
            ("header-line", "RET open · ? keys", Some("? keys"), 48),
            ("header-line", "reading a long article", None, 32),
        ] {
            for columns in 24..=100 {
                let mut tab = piece("tab", " λ *Packages* •  Package Menu ", None, None);
                tab.clicks = vec![ClickPiece::Plain(" λ ".len()), ClickPiece::BufferName(10),
                                  ClickPiece::Plain(" •  ".len()), ClickPiece::ModeName(12), ClickPiece::Plain(1)];
                let mut row = vec![tab, PieceOut::blank(), piece(name, line, Some(45), mark)];
                if name == "view-first" { row.push(piece("view-help", " ? keys", Some(30), None)); }
                if super::needs_fit(&row, columns) { fit(&mut row, columns, None, None); }
                let keep = kept_pieces(&row, columns);
                let text: String = row.iter().zip(keep).filter(|(_, k)| *k).map(|(p, _)| p.text.as_str()).collect();
                assert_eq!(text.contains("Package Menu"), columns >= threshold, "{columns}: {text}");
                if name == "view-first" || mark.is_some() {
                    assert!(text.ends_with("? keys"), "{columns}: {text}");
                    if columns >= 36 { assert!(text.contains("*Packages* •") && text.contains("RET open"), "{columns}: {text}"); }
                }
                assert_eq!(row[0].clicks.iter().map(|c| c.len()).sum::<usize>(), row[0].text.len());
            }
        }
    }

    #[test]
    fn a_clock_yields_before_the_label_even_without_a_menu_key() {
        for menu in ["", " ? keys"] {
            for clock in ["", " 12:34  Mail: 5"] {
                for columns in 36..=100 {
                    let mut tab = piece("tab", " P *Packages* L  Package Menu ", None, None);
                    tab.clicks = vec![ClickPiece::Plain(3), ClickPiece::BufferName(10), ClickPiece::Plain(4),
                                      ClickPiece::ModeName(12), ClickPiece::Plain(1)];
                    let mut row = [
                        tab, PieceOut::blank(), piece("global-mode", clock, Some(40), None),
                        piece("view-first", "  RET open ·", Some(45), None),
                        piece("view-second", " i mark ·", Some(44), None),
                        piece("view-third", " x execute · S sort ·", Some(43), None),
                        piece("view-help", menu, Some(50), None),
                    ];
                    if super::needs_fit(&row, columns) { fit(&mut row, columns, None, None); }
                    let keep = kept_pieces(&row, columns);
                    let all = 30 + 1 + 12 + 9 + 21 + menu.len();
                    assert_eq!(row[0].text.contains("Package Menu"), columns >= all, "{clock} {menu} {columns}");
                    assert!(keep[3] && keep[6], "{columns}");
                    if columns >= all { assert!(keep[4] && keep[5]); }
                }
            }
        }
    }

    #[test]
    fn the_row_sets_the_rank_below_which_a_clock_yields() {
        // Even an unused action slot counts. Without one the whole row counts.
        for (rank, show) in [(Some(35), false), (Some(40), false), (Some(45), true), (None, false)] {
            let mut tab = piece("tab", " *Help*  View ", None, None);
            tab.clicks = vec![ClickPiece::Plain(1), ClickPiece::BufferName(6), ClickPiece::Plain(2),
                              ClickPiece::ModeName(4), ClickPiece::Plain(1)];
            let mut row = vec![tab, PieceOut::blank(), piece("global-mode", " 12:34", Some(40), None),
                               piece("header-line", "RET visit · ? keys", Some(30), Some("? keys"))];
            if rank.is_some() {
                row.push(piece("view-first", "", Some(50), None));
                row.push(piece("view-second", "", rank, None));
            }
            fit(&mut row, 34, None, None);
            assert_eq!(row[0].text.contains("View"), show, "{rank:?}");
            assert!(row[3].text.ends_with("? keys"));
        }
    }

    #[test]
    fn a_mode_can_already_title_the_buffer() {
        for name in ["*STATUS*", "*status: /src/vc*", "Status:main"] {
            assert!(super::repeats_mode(name, "Status"), "{name}");
        }
        for name in ["*status report*", "*StatusBar: A*", "*My Status: A*"] {
            assert!(!super::repeats_mode(name, "Status"), "{name}");
        }
        for (name, mode) in [("Status · repo", "Status"), ("Log · repo", "Log"), ("Log · fix: a word", "Log")] {
            assert!(super::repeats_mode(name, mode), "{name}");
        }
        for name in ["Login · repo", "Change Log · repo", "repo · Log", "Log of repo"] {
            assert!(!super::repeats_mode(name, "Log"), "{name}");
        }
    }

    #[test]
    fn an_absent_label_returns_its_columns_to_the_name() {
        let name = "*Occur: romacs-pane-header-name*";
        for (columns, width) in [(69, 27), (70, 27), (90, 32)] {
            let (limit, label) = embedded_name_budget(columns, 6, name.len(), 7);
            let shown = middle_cut(name, limit, None);
            let mut tab = piece("tab", &format!(" O {shown} L"), None, None);
            let face = romacs_layout_input::FaceHandle(7);
            tab.runs.push(romacs_layout_input::FaceRun { bytes: 3..3 + shown.len(), face });
            tab.clicks = vec![ClickPiece::Plain(3), ClickPiece::BufferName(shown.len()), ClickPiece::Plain(2)];
            if label {
                tab.push_plain("  ", None);
                tab.text.push_str("Occur");
                tab.clicks.push(ClickPiece::ModeName(5));
            }
            tab.push_plain(" ", None);
            tab.width = tab.text.chars().count();
            let line = "RET visit · e edit · n next · p previous · g refresh · ? keys";
            let mut row = [tab, PieceOut::blank(), piece("header-line", line, Some(85), Some("? keys"))];
            let longer = middle_cut(name, embedded_name_budget(columns, 6, name.len(), 0).0, None);
            fit(&mut row, columns, None, label.then_some(longer.as_ref()));
            let expected = middle_cut(name, width, None);
            assert_eq!(row[0].text, format!(" O {expected} L "), "{columns}");
            let run = &row[0].runs[0];
            assert_eq!(run.face, face);
            assert_eq!(&row[0].text[run.bytes.clone()], expected.as_ref());
            assert_eq!(row[0].clicks.iter().map(|c| c.len()).sum::<usize>(), row[0].text.len());
            assert!(row[2].text.ends_with("? keys"));
        }
    }

    #[test]
    fn fit_keeps_ranked_indicators_ahead_of_counts_and_shortcuts() {
        for columns in 10..=160 {
            for marked in [false, true] {
                let mut tab = piece("tab", " *buffer name* • ", None, None);
                tab.clicks = vec![ClickPiece::Plain(1), ClickPiece::BufferName(13), ClickPiece::Plain(5)];
                let line = if marked { "  RET open · m mark · ? keys" } else { "  C-c C-c commit · C-c C-k cancel" };
                let mut row = [
                    tab, PieceOut::blank(), piece("search", " 1/7", Some(90), None),
                    piece("selection", " 4L 200c", Some(75), None),
                    piece("process", "3 matches · failed", Some(55), Some("failed")),
                    piece("header-line", line, Some(85), marked.then_some("? keys")),
                ];
                fit(&mut row, columns, None, None);
                let keep = kept_pieces(&row, columns);
                let used: usize = row.iter().zip(&keep).filter(|(_, k)| **k).map(|(p, _)| p.width).sum();
                assert!(used <= columns && row[0].text.ends_with(" • "), "{columns}");
                assert!(row.iter().all(|p| p.clicks.iter().map(|c| c.len()).sum::<usize>() == p.text.len()));
                assert_eq!(row[4].reserve, row[4].text.find("failed"));
                assert_eq!(row[4].text.ends_with("failed"), columns >= 15);
                if marked { assert_eq!(row[5].text.ends_with("? keys"), columns >= 23); }
                else if row[5].text.contains("cancel") { assert!(row[5].text.contains("commit")); }
                let base = 17 + 1 + 6 + if marked { 8 } else { 0 };
                assert_eq!(keep[2], columns >= base + 4, "{columns}");
                assert_eq!(keep[3], columns >= base + 12, "{columns}");
                assert_eq!(row[4].text.starts_with("3 matches"), columns >= base + 24);
            }
        }
    }

    #[test]
    fn reservations_survive_whole_in_order() {
        for columns in 10..=160 {
            for back in [0, 14] {
                for status in ["", "failed · 1 error · 1 warning"] {
                    for (line, menu) in [(0, 0), (29, 8), (180, 0)] {
                        let want = Widths { back, tab: 23, status: status.chars().count(), line };
                        let got = budget(columns, want, status, menu, None, &[]);
                        assert!(got.back + got.tab + got.status + got.line <= columns);
                        assert_eq!(got.back, if columns >= back { back } else { 0 });
                        let room = columns.saturating_sub(back);
                        let outcome = if status.is_empty() { 0 } else { 6 };
                        assert_eq!(got.status > 0, outcome > 0 && room >= 8 + outcome);
                        assert!(matches!(got.status, 0 | 6 | 16 | 28));
                        if menu > 0 {
                            assert_eq!(got.line >= menu, room >= 8 + outcome + menu);
                            assert!(got.line == 0 || got.line >= menu);
                        }
                        let tab = (room - got.status - got.line.min(menu)).min(want.tab);
                        let gap = usize::from(back > 0 && got.status > 0 && tab > 8 && tab < want.tab);
                        assert_eq!(got.tab, if tab < 8 { 0 } else { tab - gap });
                        if got.status > outcome || got.line > menu { assert_eq!(got.tab, want.tab); }
                        if got.line > menu && got.status < want.status {
                            let next = if got.status == 6 { 16 } else { 28 };
                            assert!(room < want.tab + next + menu);
                        }
                    }
                }
            }
        }
    }

    /// A name cut in its middle takes one `…`, never more columns than it
    /// is given.
    #[test]
    fn a_cut_name_takes_one_ellipsis() {
        assert_eq!(middle_cut("abcdefghij", 10, None), "abcdefghij");
        assert_eq!(middle_cut("abcdefghijkl", 7, None), "abc…jkl");
        assert_eq!(middle_cut("abcdefghijkl", 8, None), "abcd…jkl");
        assert_eq!(middle_cut("abc", 1, None), "a");
        assert_eq!(middle_cut("chapter notes.tex", 10, None), "cha…es.tex");
        assert_eq!(middle_cut("chapter notes.tex", 7, None), "c…s.tex");
        assert_eq!(middle_cut("chapter notes.tex", 6, None), "cha…ex");
        assert_eq!(middle_cut("c…s.tex", 6, None), "c…ex");
        assert_eq!(middle_cut("init.el…ktree>", 13, None), "init.e…ktree>");
    }

    /// A header line is cut at a gap, its trailing blanks and `·` dropped,
    /// unless that would lose more than 45% of the room: then mid-word.
    #[test]
    fn a_cut_header_line_ends_cleanly() {
        let text = "✦ gemini-4-neon · high  bypass  39%  24s";
        let cut = |room| &text[..word_cut(text, room, None)];
        assert_eq!(cut(38), "✦ gemini-4-neon · high  bypass  39%");
        assert_eq!(cut(22), "✦ gemini-4-neon · high");
        assert_eq!(cut(20), "✦ gemini-4-neon", "no word split, no `·` left");
        assert_eq!(cut(13), "✦ gemini-4-ne", "a long word cut in its middle");
        assert_eq!(&"a-branch-name-with-no-gaps"[..word_cut("a-branch-name-with-no-gaps", 9, None)], "a-branch", "no dangling `-`");
    }

    #[test]
    fn a_narrower_tab_keeps_the_worktree_and_marks() {
        for suffix in ["alpha", "bravo"] {
            let name = format!("*Log: project/worktrees/{suffix}*");
            let mut tab = piece("tab", &format!(" {name} • "), None, None);
            tab.clicks = vec![ClickPiece::Plain(1), ClickPiece::BufferName(name.len()), ClickPiece::Plain(5)];
            fit_tab(&mut tab, 17, None, None);
            assert_eq!(tab.text, format!(" *Log: …{suffix}* • "));
        }
    }

    /// A header line drops its last whole segments, no `…`; a first
    /// segment too long alone is cut with one, or not shown as a stub.
    #[test]
    fn a_header_line_drops_whole_segments() {
        let agent = "✦ gemini-4-neon · high  bypass  39%  24s · C-c TAB stops";
        let cut = |text: &'static str, room| { let (at, ell) = segment_cut(text, room, None); format!("{}{}", &text[..at], if ell { "…" } else { "" }) };
        assert_eq!(cut(agent, 60), agent);
        assert_eq!(cut(agent, 37), "✦ gemini-4-neon · high  bypass  39%");
        assert_eq!(cut(agent, 41), "✦ gemini-4-neon · high  bypass  39%  24s");
        assert_eq!(cut(agent, 24), "✦ gemini-4-neon · high");
        assert_eq!(cut("feat/pane-header-unified  2 modified · clean upstream", 26), "feat/pane-header-unified");
        assert_eq!(cut("  feat/pane-header-unified  2 modified", 28), "  feat/pane-header-unified", "the gap before it kept");
        assert_eq!(cut("feat/pane-header-unified  2 modified", 12), "feat/pane-h…", "one long segment");
        assert_eq!(cut("abcdefgh  ij", 4), "", "no stub");
        assert_eq!(cut("αβγδ·  status", 4), "αβγδ", "the separator itself need not fit");
    }

    /// The whole tab keeps to 48% of a pane beside its header line: name
    /// and mode both where they fit; else a pane under 70 columns drops
    /// the mode's name, as does one where it would leave the name under 18.
    #[test]
    fn a_tab_beside_a_header_line_keeps_to_its_budget() {
        assert_eq!(embedded_name_budget(72, 4, 26, 7), (23, true));
        assert_eq!(embedded_name_budget(49, 4, 19, 4), (19, false), "*vc-status: romacs* fits whole");
        assert_eq!(embedded_name_budget(48, 4, 26, 7), (19, false));
        assert_eq!(embedded_name_budget(48, 2, 5, 4), (17, true), "a short name keeps its mode");
        assert_eq!(embedded_name_budget(76, 4, 40, 15), (32, false), "a mode that leaves the name under 18 goes");
        assert_eq!(embedded_name_budget(20, 30, 40, 5), (14, false), "a floor for the name");
    }
}
