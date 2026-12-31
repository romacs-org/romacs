//! A helper conversation's knowledge of each grid.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use alacritty_terminal::grid::{Dimensions, Grid, ReflowedRow, SourceSpan};
use alacritty_terminal::index::Column;
use alacritty_terminal::term::ResizeLineage;
use alacritty_terminal::term::cell::{Cell, Flags};
use alacritty_terminal::vte::ansi::{Color, NamedColor};
use romacs_vm::TerminalImageKey;

use super::images::Images;
use super::placeholders::PLACEHOLDER;
use super::proto::{self, Damage, GridDamage, Row, State, count};
use super::rows::KnownRows;
use super::wire_images::Pixels;

#[derive(Default)]
struct Screen {
    known: KnownRows,
    published: bool,
    reflow: Vec<ReflowedRow>,
}

#[derive(Clone, Copy)]
pub(crate) struct Wanted {
    /// Not the screen alone.
    pub history: bool,
    /// Whether text may name images.
    pub placeholders: bool,
}

/// What decides which images a session needs, once it has the history: cells
/// go with the rows it loses, and none come with a new row.
#[derive(Clone, Copy, PartialEq, Eq)]
struct Needs {
    cells: [u64; 2],
    screens: [bool; 2],
}

/// The rows last sent to one session; resizes between publications accumulate.
#[derive(Default)]
pub(crate) struct Publisher {
    primary: Screen,
    alternate: Screen,
    sent: u64,
    metadata: Option<State>,
    announced: HashSet<TerminalImageKey>,
    /// What ANNOUNCED was made for.
    needs: Option<Needs>,
}

fn remap(source: &SourceSpan, prior: &SourceSpan) -> Option<SourceSpan> {
    let start = source.old_column.max(prior.new_column);
    let end = (source.old_column + source.columns).min(prior.new_column + prior.columns);
    (start < end).then(|| SourceSpan {
        old_row: prior.old_row,
        old_column: prior.old_column + start - prior.new_column,
        new_column: source.new_column + start - source.old_column,
        columns: end - start,
    })
}

fn compose(before: &mut Vec<ReflowedRow>, mut next: Vec<ReflowedRow>) {
    if next.is_empty() {
        return;
    }
    if !before.is_empty() {
        compose_moves(before, &mut next);
    }
    *before = next;
}

fn append_column_moves(reflow: &mut Vec<ReflowedRow>, mut moves: Vec<ReflowedRow>) {
    if reflow.is_empty() {
        *reflow = moves;
        return;
    }
    if moves.is_empty() {
        return;
    }
    compose_moves(reflow, &mut moves);
    let by_id: HashMap<_, _> = moves.into_iter().map(|row| (row.id, row)).collect();
    reflow.retain(|row| !by_id.contains_key(&row.id));
    reflow.extend(by_id.into_values());
}

fn compose_moves(before: &[ReflowedRow], next: &mut [ReflowedRow]) {
    let prior: HashMap<_, _> = before.iter().map(|row| (row.id, row)).collect();
    for row in next {
        row.hard_break = row.hard_break.and_then(|id| prior.get(&id).map_or(Some(id), |r| r.hard_break));
        row.sources = row
            .sources
            .iter()
            .flat_map(|source| {
                if let Some(row) = prior.get(&source.old_row) {
                    row.sources.iter().filter_map(|origin| remap(source, origin)).collect()
                } else {
                    vec![source.clone()]
                }
            })
            .collect();
    }
}

fn row_of(row: &alacritty_terminal::grid::Row<Cell>, columns: usize, minimum: usize) -> Row {
    let plain = |cell: &Cell| {
        cell.c == ' '
            && cell.fg == Color::Named(NamedColor::Foreground)
            && cell.bg == Color::Named(NamedColor::Background)
            && cell.underline_color().is_none()
            && cell.flags.is_empty()
            && cell.zerowidth().is_none()
            && cell.hyperlink().is_none()
    };
    let mut end = columns;
    while end > minimum && plain(&row[Column(end - 1)]) {
        end -= 1;
    }
    let mut link: Option<Arc<str>> = None;
    (0..end)
        .map(|column| {
            let cell = &row[Column(column)];
            let hyperlink = cell.hyperlink().filter(|found| found.uri().len() <= proto::MAX_URI).map(|found| match &link {
                Some(last) if **last == *found.uri() => last.clone(),
                _ => link.insert(Arc::from(found.uri())).clone(),
            });
            proto::Cell {
                c: cell.c,
                zero_width: cell.zerowidth().map(<[char]>::to_vec).unwrap_or_default(),
                fg: cell.fg,
                bg: cell.bg,
                underline_color: cell.underline_color(),
                flags: Flags::from_bits_truncate(cell.flags.bits()),
                hyperlink,
            }
        })
        .collect()
}

/// A placeholder shows an image or nothing. Its colours name the image.
fn blank_placeholders(row: &mut Row) {
    for cell in row.iter_mut().filter(|cell| cell.c == PLACEHOLDER) {
        *cell = proto::Cell { bg: cell.bg, flags: cell.flags & Flags::WRAPLINE, ..proto::Cell::default() };
    }
}

impl Screen {
    fn capture(
        &mut self,
        grid: &mut Grid<Cell>,
        alternate: bool,
        Wanted { history, placeholders }: Wanted,
        images: &mut Images,
    ) -> Option<GridDamage> {
        if placeholders {
            let unread = images.unread(alternate);
            images.read_text(alternate, grid, &self.known.changed(grid, history, unread.as_ref()));
        }
        let dirty = images.take_dirty(alternate);
        let changes = self.known.capture(grid, history, dirty.as_ref());
        if history && changes.prune {
            images.prune(alternate, |id| self.known.contains(id));
        }
        let publish = !self.published
            || changes.order_changed
            || changes.cleared
            || changes.drop_history != 0
            || !changes.rows.is_empty()
            || !self.reflow.is_empty();
        if !publish {
            return None;
        }
        self.published = true;
        let mut damage = GridDamage {
            alternate,
            cleared: changes.cleared,
            reflowed: changes.reflowed,
            drop_history: count(changes.drop_history),
            keep_history: count(changes.keep_history),
            history: changes.history,
            screen: changes.screen,
            cursor_line: u16::try_from(grid.cursor.point.line.0).unwrap_or(0),
            cursor_column: u16::try_from(grid.cursor.point.column.0).unwrap_or(u16::MAX),
            cursor_wraps: grid.cursor.input_needs_wrap,
            rows: Vec::with_capacity(changes.rows.len()),
            images: HashMap::new(),
            reflow: std::mem::take(&mut self.reflow),
        };
        fill_rows(&mut damage, changes.rows, grid, images);
        if placeholders {
            for (_, row) in &mut damage.rows {
                blank_placeholders(row);
            }
        }
        Some(damage)
    }
}

fn fill_rows(damage: &mut GridDamage, rows: Vec<super::rows::ChangedRow>, grid: &mut Grid<Cell>, images: &Images) {
    let mut moves = Vec::new();
    for row in rows {
        let slices = images.row(damage.alternate, row.id, grid.columns());
        let minimum = slices.last().map_or(0, |slice| slice.column + 1);
        if !slices.is_empty() {
            damage.images.insert(row.id, slices);
        }
        let cells = row_of(&grid[row.line], grid.columns(), minimum);
        if let Some(sources) = grid[row.line].take_column_sources() {
            moves.push(ReflowedRow { id: row.id, sources, hard_break: Some(row.id) });
        }
        damage.rows.push((row.id, cells));
    }
    append_column_moves(&mut damage.reflow, moves);
}

impl Publisher {
    pub(crate) fn resized(&mut self, lineage: ResizeLineage, primary: &Grid<Cell>, alternate: &Grid<Cell>) {
        let screens = [(&mut self.primary, primary, lineage.primary), (&mut self.alternate, alternate, lineage.alternate)];
        // A session follows only the rows it has.
        for (screen, grid, rows) in screens.into_iter().filter(|(screen, ..)| screen.published) {
            screen.known.note_resize(grid);
            compose(&mut screen.reflow, rows);
        }
    }

    fn pixels(&mut self, images: &Images, columns: usize, history: bool) -> Pixels {
        let screens = [self.primary.published, self.alternate.published];
        let needs = history.then(|| Needs { cells: images.revisions(), screens });
        if std::mem::replace(&mut self.needs, needs) == needs && history {
            return Pixels::default();
        }
        let (primary, alternate) = (&self.primary.known, &self.alternate.known);
        let visible = |alt, id| if alt { alternate.contains(id) } else { primary.contains(id) };
        let mut current = HashSet::new();
        let mut uploads = Vec::new();
        for raster in images.placed_rasters(columns, visible) {
            if current.insert(raster.key) && !self.announced.contains(&raster.key) {
                uploads.push(raster.clone());
            }
        }
        let retired = self.announced.difference(&current).copied().collect();
        self.announced = current;
        Pixels { uploads, retired }
    }

    pub(crate) fn sent(&self) -> u64 {
        self.sent
    }

    pub(crate) fn capture(
        &mut self,
        (primary, alternate): (&mut Grid<Cell>, &mut Grid<Cell>),
        active_alt: bool,
        wanted: Wanted,
        mut state: State,
        revision: u64,
        images: &mut Images,
    ) -> Option<Damage> {
        let mut grids = Vec::with_capacity(2);
        let columns = primary.columns();
        if (!active_alt || self.primary.published)
            && let Some(damage) = self.primary.capture(primary, false, wanted, images)
        {
            grids.push(damage);
        }
        if (active_alt || self.alternate.published)
            && let Some(damage) = self.alternate.capture(alternate, true, wanted, images)
        {
            grids.push(damage);
        }
        let one_shot = state.clipboard.is_some() || !state.side.notifications.is_empty() || !state.side.completions.is_empty();
        let meta_changed = one_shot || self.metadata.as_ref() != Some(&state);
        let pixels = self.pixels(images, columns, wanted.history);
        if grids.is_empty() && !meta_changed && pixels.retired.is_empty() && pixels.uploads.is_empty() {
            return None;
        }
        let mut saved = state.clone();
        saved.clipboard = None;
        saved.side.notifications.clear();
        saved.side.completions.clear();
        if self.metadata.as_ref().is_some_and(|sent| sent.side.marks == state.side.marks) {
            state.side.marks = None;
        }
        self.metadata = Some(saved);
        state.revision = revision;
        let base = std::mem::replace(&mut self.sent, revision);
        Some(Damage { base, state, grids, pixels })
    }
}
