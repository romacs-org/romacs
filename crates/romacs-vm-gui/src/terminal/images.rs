//! What the graphics commands of one terminal do to its images. Images only
//! record; the tap moves the terminal under them.

use std::collections::{BTreeSet, HashSet};
use std::sync::Arc;
use std::time::Instant;

use alacritty_terminal::grid::{Dimensions, Grid, ReflowedRow};
use alacritty_terminal::index::Line;
use alacritty_terminal::term::cell::Cell;
use romacs_vm::{TerminalImageKey, TerminalRaster};

use super::decode::Image;
use super::draft::{self, Draft, Epoch};
use super::geometry::{self, Fit, Mode, Raster, Request};
use super::kitty::{self, Action, Address, Command, INVALID, LIMIT, Placement, Result, UNSUPPORTED};
use super::kitty::{MAX_CELLS, MAX_TERMINAL_IMAGE_BYTES};
use super::layer::{Name, Placed};
use super::placements::Screen;
use super::scale;
use super::store::{Origin, Rasters};
use super::wire_images::Slice;

mod text;

/// Where a command finds the terminal.
#[derive(Clone, Copy)]
pub(super) struct View<'a> {
    pub grid: &'a Grid<Cell>,
    /// The screen not in use, which comes back as it was.
    pub other: &'a Grid<Cell>,
    pub alternate: bool,
    pub epoch: Epoch,
    /// Pixels of a cell.
    pub cell: [u32; 2],
    /// The next character would start a new line.
    pub wraps: bool,
}

impl View<'_> {
    /// The primary and the alternate screen.
    fn grids(&self) -> [&Grid<Cell>; 2] {
        if self.alternate { [self.other, self.grid] } else { [self.grid, self.other] }
    }

    fn column(&self, still: bool) -> usize {
        if self.wraps && !still { 0 } else { self.grid.cursor.point.column.0 }
    }

    /// The part of RASTER that PLACING asks for, and how it lands here.
    fn fit(&self, place: &Placement, raster: &Raster) -> Result<(Request, Fit)> {
        let request = Request {
            source: crop(place.source, raster.size)?,
            columns: place.columns,
            rows: place.rows,
            offset: place.offset,
            mode: place.mode,
        };
        let columns_left = self.grid.columns() - self.column(place.still);
        let line = usize::try_from(self.grid.cursor.point.line.0).unwrap_or(0);
        let rows_left = place.still.then(|| count(self.grid.screen_lines() - line));
        let fit = geometry::fit(&request, raster, self.cell.map(|side| side.max(1)), count(columns_left), rows_left)?;
        Ok((request, fit))
    }
}

fn count(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

fn crop([x, y, width, height]: [u32; 4], [across, down]: [u32; 2]) -> Result<[u32; 4]> {
    let rest = |given: u32, all: u32, from: u32| if given == 0 { all.saturating_sub(from) } else { given };
    let source = [x, y, rest(width, across, x), rest(height, down, y)];
    kitty::inside(source, across, down).then_some(source).ok_or(INVALID)
}

/// A placement for the tap to lay out, row by row, and then to settle.
#[derive(Debug)]
pub(super) struct Showing {
    pub fit: Fit,
    pub still: bool,
    /// Text shows a virtual one, so it is not laid out.
    pub mode: Mode,
    pub column: usize,
    alternate: bool,
    serial: u64,
    /// The image it was placed from, held until then.
    source: Option<TerminalImageKey>,
    original: Option<Original>,
}

/// An image sent with its placement, to keep if there is room for it then.
#[derive(Debug)]
struct Original {
    image: Image,
    id: u32,
    canvas: TerminalImageKey,
    source: [u32; 4],
}

#[derive(Default)]
pub(super) struct Outcome {
    pub reply: Option<String>,
    pub showing: Option<Showing>,
}

enum Step {
    /// More chunks have to come.
    Open,
    Done(Option<Showing>),
}

/// How much may stay, in quarters of the limits.
#[derive(Clone, Copy)]
struct Quarters {
    cells: usize,
    shared: usize,
}

const FULL: Quarters = Quarters { cells: 4, shared: 4 };
const ROOMY: Quarters = Quarters { cells: 3, shared: 3 };

/// Which limits what is kept goes over.
#[derive(Clone, Copy)]
struct Over {
    /// Cells of one screen.
    cells: bool,
    /// Bytes or rasters, which both screens share.
    shared: bool,
}

impl Over {
    fn any(self) -> bool {
        self.cells || self.shared
    }
}

#[derive(Debug, Default)]
pub(super) struct Images {
    screens: [Screen; 2],
    rasters: Rasters,
    last: u64,
    draft: Option<Draft>,
    /// The resets of the terminal that are known here.
    resets: u64,
    #[cfg(test)]
    place_prunes: usize,
}

impl Images {
    #[cfg(test)]
    pub(super) fn place_prunes(&self) -> usize {
        self.place_prunes
    }

    #[cfg(test)]
    pub(super) fn used(&self) -> (usize, usize) {
        self.rasters.used()
    }

    #[cfg(test)]
    pub(super) fn placed(&self) -> usize {
        self.screens.iter().map(Screen::placed).sum()
    }

    #[cfg(test)]
    pub(super) fn cells(&self) -> usize {
        self.screens.iter().map(Screen::len).sum()
    }

    #[cfg(test)]
    pub(super) fn agrees(&self) -> bool {
        self.screens.iter().all(Screen::agrees)
    }

    #[cfg(test)]
    pub(super) fn waiting(&self) -> usize {
        self.screens.iter().map(Screen::waiting).sum()
    }

    pub(super) fn newest_rows(&self) -> [u64; 2] {
        self.screens.each_ref().map(Screen::newest_row)
    }

    pub(super) fn deadline(&self) -> Option<Instant> {
        self.draft.as_ref().map(|d| d.expires)
    }

    pub(super) fn expire(&mut self, now: Instant, exiting: bool) {
        if exiting || self.deadline().is_some_and(|deadline| deadline <= now) {
            self.draft = None;
        }
    }

    /// Forget an upload begun on another screen or before a reset. A reset
    /// takes every placement too.
    pub(super) fn interrupt(&mut self, epoch: Epoch) {
        self.draft.take_if(|draft| draft.epoch != epoch);
        if std::mem::replace(&mut self.resets, epoch.1) != epoch.1 {
            for screen in &mut self.screens {
                screen.reset(&mut self.rasters);
            }
        }
    }

    /// Obey one command. PRUNE says whether this pass may still compare the
    /// images with the grids. The first time clears it.
    pub(super) fn execute(&mut self, bytes: &[u8], view: View<'_>, now: Instant, prune: &mut bool) -> Outcome {
        self.expire(now, false);
        if bytes.is_empty() {
            // What was cut off ends its upload. Its program is not there for an answer.
            self.draft = None;
            return Outcome::default();
        }
        let command = kitty::parse(bytes);
        let mut address = command.address;
        let result = match command.action {
            _ if self.draft.as_ref().is_some_and(|draft| draft.goes_on(&command)) => {
                let Some(draft) = self.draft.take() else { return Outcome::default() };
                address = address.of_upload(draft.address);
                self.receive(draft, &command, &view, now, prune)
            }
            Ok(Action::Continue) => return Outcome::default(),
            Ok(Action::Query(encoding)) => draft::probe(&encoding, command.payload).map(|()| Step::Done(None)),
            Ok(Action::Transmit { encoding, place }) => {
                self.draft = None;
                Draft::open(address, encoding, place, view.epoch, now)
                    .and_then(|draft| self.receive(draft, &command, &view, now, prune))
            }
            Ok(Action::Animate) => Err(UNSUPPORTED),
            Ok(Action::Place(place)) => self.place(address, &place, &view).map(|showing| Step::Done(Some(showing))),
            Ok(Action::Delete { visible, free }) => {
                self.draft = None;
                self.delete(address, visible, free, &view, prune);
                return Outcome::default();
            }
            Err(error) => {
                if let Some(draft) = self.draft.take()
                    && address.id == 0
                {
                    address = address.of_upload(draft.address);
                }
                Err(error)
            }
        };
        match result {
            Ok(Step::Open) => Outcome::default(),
            Ok(Step::Done(showing)) => Outcome { reply: address.reply(Ok(())), showing },
            Err(error) => Outcome { reply: address.reply(Err(error)), showing: None },
        }
    }

    fn receive(&mut self, mut draft: Draft, command: &Command<'_>, view: &View<'_>, now: Instant, prune: &mut bool) -> Result<Step> {
        if !draft.append(command, now)? {
            self.draft = Some(draft);
            return Ok(Step::Open);
        }
        let (id, name, place) = (draft.address.id, draft.address.placement, draft.place);
        let image = draft.decode()?;
        let showing = match place {
            None => self.store(id, image, view, prune).map(|()| None),
            Some(place) => self.show(Name { image: id, name }, image, &place, view).map(Some),
        };
        showing.map(Step::Done)
    }

    fn store(&mut self, id: u32, image: Image, view: &View<'_>, prune: &mut bool) -> Result<()> {
        geometry::stored_bytes(image.width, image.height)?;
        self.forget(id);
        let key = self.rasters.add(image, id);
        self.rasters.hold(key);
        self.make_room(usize::from(view.alternate), view, prune);
        self.rasters.release(key);
        Ok(())
    }

    /// Show an image just sent. Its fit is never larger than all that may stay.
    fn show(&mut self, name: Name, image: Image, place: &Placement, view: &View<'_>) -> Result<Showing> {
        let (request, fit) = view.fit(place, &Raster { size: [image.width, image.height], opaque: image.opaque })?;
        let (pixels, original) =
            if fit.direct { (image, None) } else { (draw(&image.rgba, image.width, &request, &fit), Some(image)) };
        self.forget(name.image);
        let key = self.rasters.add(pixels, if fit.direct { name.image } else { 0 });
        let showing = self.begin(key, name, fit, place, view);
        let original = original.filter(|_| name.image != 0);
        let original = original.map(|image| Original { image, id: name.image, canvas: key, source: request.source });
        Ok(Showing { original, ..showing })
    }

    fn place(&mut self, address: Address, place: &Placement, view: &View<'_>) -> Result<Showing> {
        let name = Name { image: address.id, name: address.placement };
        let source = self.rasters.named(name.image).ok_or("ENOENT:unknown image")?;
        let (raster, opaque) = self.rasters.get(source).ok_or("ENOENT:unknown image")?;
        let (request, fit) = view.fit(place, &Raster { size: [raster.width, raster.height], opaque })?;
        let origin = Origin { original: source.0, source: request.source, fit };
        let key = if fit.direct {
            source
        } else if let Some(live) = self.rasters.canvas(&origin) {
            live
        } else {
            // Anything else can go to make room, but not the image it shows.
            if raster.rgba.len() + canvas_bytes(&fit) > MAX_TERMINAL_IMAGE_BYTES {
                return Err(LIMIT);
            }
            let raster = raster.clone();
            let key = self.rasters.add(draw(&raster.rgba, raster.width, &request, &fit), 0);
            self.rasters.drawn_from(key, origin);
            key
        };
        // The placement of this name may be all that holds them.
        self.rasters.hold(source);
        self.rasters.hold(key);
        self.end_same(usize::from(view.alternate), name, place.mode);
        let showing = self.begin(key, name, fit, place, view);
        self.rasters.release(key);
        Ok(Showing { source: Some(source), ..showing })
    }

    fn begin(&mut self, key: TerminalImageKey, name: Name, fit: Fit, place: &Placement, view: &View<'_>) -> Showing {
        let &Placement { still, mode, .. } = place;
        let alternate = view.alternate;
        let text = (mode == Mode::Virtual).then(|| Box::new(fit));
        self.last += 1;
        self.screens[usize::from(alternate)].begin(self.last, Placed { key, name, text, used: false }, &mut self.rasters);
        let (column, serial) = (view.column(still), self.last);
        Showing { fit, still, mode, column, alternate, serial, source: None, original: None }
    }

    /// Give SHOWING the cells of its logical row ROW, on the grid's row ID.
    pub(super) fn cover(&mut self, showing: &Showing, row: u32, id: u64) {
        let Showing { fit, column, alternate, serial, .. } = showing;
        for across in 0..fit.shown {
            let at = (id, column + across as usize);
            self.screens[usize::from(*alternate)].cover(at, *serial, fit.tile(across, row), &mut self.rasters);
        }
    }

    /// Make room for SHOWING, now that it covers its cells. What it covered
    /// has ended by itself, so a frame drawn over the last one takes nothing.
    pub(super) fn settle(&mut self, showing: Showing, view: &View<'_>, prune: &mut bool) {
        let target = usize::from(showing.alternate);
        self.screens[target].end_if_empty(showing.serial, &mut self.rasters);
        self.make_room(target, view, prune);
        if let Some(source) = showing.source {
            self.rasters.release(source);
        }
        if let Some(original) = showing.original {
            self.keep(original, showing.fit);
        }
    }

    /// Nothing shows an original, so it only takes the place of older ones.
    fn keep(&mut self, original: Original, fit: Fit) {
        let Original { image, id, canvas, source } = original;
        if geometry::stored_bytes(image.width, image.height).is_ok_and(|bytes| self.rasters.spare_room(bytes)) {
            let key = self.rasters.add(image, id);
            self.rasters.drawn_from(canvas, Origin { original: key.0, source, fit });
        }
    }

    /// Bring everything back under its limit. The newest is the last to go and
    /// fits alone, so it stays. The session gets every line after a picture
    /// that goes once more, so once one has to, others nobody sees go too,
    /// down to three quarters. Both walks are for the first time in a pass,
    /// which is sent as a whole.
    fn make_room(&mut self, target: usize, view: &View<'_>, prune: &mut bool) {
        if !self.over(target, FULL).any() {
            return;
        }
        let first = std::mem::replace(prune, false);
        if first {
            self.prune_lost_rows(view);
        }
        if self.evict(target, FULL, |_, _| false) && first {
            let grids = view.grids();
            let seen = [0, 1].map(|i| {
                let screen = &self.screens[i];
                screen.in_rows(visible_rows(grids[i])).into_iter().chain(screen.unused()).collect::<HashSet<_>>()
            });
            // On a screen of one line the newest may have scrolled off.
            let newest = self.last;
            self.evict(target, ROOMY, |screen, serial| serial == newest || seen[screen].contains(&serial));
        }
    }

    /// Whether anything is over QUARTERS of its limit.
    fn over(&self, target: usize, quarters: Quarters) -> Over {
        let cells = self.screens[target].len() > MAX_CELLS / 4 * quarters.cells;
        Over { cells, shared: self.rasters.over(quarters.shared) }
    }

    /// End placements by age until nothing is over QUARTERS of its limit,
    /// except those SPARED by screen and serial. Return whether any ended.
    /// Bytes are shared, cells are counted for each screen.
    fn evict(&mut self, target: usize, quarters: Quarters, spared: impl Fn(usize, u64) -> bool) -> bool {
        let (mut last, mut ended) = (0, false);
        loop {
            let over = self.over(target, quarters);
            if over.shared && self.rasters.drop_spare() {
                continue;
            }
            if !over.any() {
                return ended;
            }
            let next = |screen: usize| self.screens[screen].after(last).map(|serial| (serial, screen));
            let other = if over.shared { next(1 - target) } else { None };
            let Some((serial, screen)) = next(target).into_iter().chain(other).min() else { return ended };
            last = serial;
            if !spared(screen, serial) {
                self.screens[screen].end(serial, &mut self.rasters);
                ended = true;
            }
        }
    }

    /// End what an upload under the id IMAGE takes the place of.
    fn forget(&mut self, image: u32) {
        if image != 0 {
            for screen in 0..2 {
                self.end_image(screen, Name { image, name: 0 });
            }
            self.rasters.unname(image);
        }
    }

    /// End the placements of an image, or the one of that name.
    fn end_image(&mut self, screen: usize, name: Name) -> bool {
        let placed: Vec<_> = self.screens[screen].of_image(name).collect();
        for &serial in &placed {
            self.screens[screen].end(serial, &mut self.rasters);
        }
        !placed.is_empty()
    }

    /// End what a placement with this NAME takes the place of. Of those without
    /// one, text can only reach the newest.
    fn end_same(&mut self, screen: usize, name: Name, mode: Mode) {
        if name.name != 0 {
            self.end_image(screen, name);
        } else if mode == Mode::Virtual
            && let Some(serial) = self.screens[screen].unnamed(name.image)
        {
            self.screens[screen].end(serial, &mut self.rasters);
        }
    }

    /// Detached helpers have no publication pass to prune evicted rows.
    fn prune_lost_rows(&mut self, view: &View<'_>) {
        #[cfg(test)]
        {
            self.place_prunes += 1;
        }
        for (alternate, grid) in [false, true].into_iter().zip(view.grids()) {
            self.prune_lost(alternate, grid);
        }
    }

    fn prune_lost(&mut self, alternate: bool, grid: &Grid<Cell>) {
        if !self.screens[usize::from(alternate)].is_empty() {
            let rows = grid.topmost_line().0..=grid.bottommost_line().0;
            let live: HashSet<_> = rows.map(|line| grid[Line(line)].row_stamp().0).collect();
            self.prune(alternate, |id| live.contains(&id));
        }
    }

    fn delete(&mut self, address: Address, visible: bool, free: bool, view: &View<'_>, prune: &mut bool) {
        let target = usize::from(view.alternate);
        let mut images = BTreeSet::new();
        if visible {
            for serial in self.screens[target].direct_in_rows(visible_rows(view.grid)) {
                images.insert(self.screens[target].image_of(serial));
                self.screens[target].end(serial, &mut self.rasters);
            }
        } else {
            let name = Name { image: address.id, name: address.placement };
            if self.end_image(target, name) || name.name == 0 {
                images.insert(name.image);
            }
        }
        for image in images.into_iter().filter(|_| free) {
            if self.is_placed(image) && std::mem::replace(prune, false) {
                self.prune_lost_rows(view);
            }
            if !self.is_placed(image) {
                self.rasters.unname(image);
            }
        }
    }

    fn is_placed(&self, image: u32) -> bool {
        self.screens.iter().any(|screen| screen.of_image(Name { image, name: 0 }).next().is_some())
    }

    pub(super) fn clear(&mut self, alternate: bool, rows: Option<HashSet<u64>>) {
        self.screens[usize::from(alternate)].clear(rows, &mut self.rasters);
    }

    pub(super) fn before_resize(&mut self, alternate: bool, grid: &Grid<Cell>) {
        let screen = &mut self.screens[usize::from(alternate)];
        if !screen.is_empty() {
            // Pending ICH/DCH provenance may be older than a placement.
            let rows = (grid.topmost_line().0..=grid.bottommost_line().0).map(|i| &grid[Line(i)]);
            for row in rows.filter(|row| row.has_column_moves()) {
                screen.clear_row(row.row_stamp().0, &mut self.rasters);
            }
        }
    }

    pub(super) fn reflow(&mut self, alternate: bool, rows: &[ReflowedRow], kept: usize) {
        self.screens[usize::from(alternate)].reflow(rows, kept, &mut self.rasters);
    }

    pub(super) fn take_dirty(&mut self, alternate: bool) -> Option<HashSet<u64>> {
        self.screens[usize::from(alternate)].take_dirty()
    }

    pub(super) fn row(&self, alternate: bool, id: u64, columns: usize) -> Vec<Slice> {
        self.screens[usize::from(alternate)].row(id, columns)
    }

    pub(super) fn prune(&mut self, alternate: bool, keep: impl Fn(u64) -> bool) {
        self.screens[usize::from(alternate)].prune(keep, &mut self.rasters);
    }

    /// Another one for a screen whenever its cells or its width change.
    pub(super) fn revisions(&self) -> [u64; 2] {
        self.screens.each_ref().map(Screen::revision)
    }

    /// The rasters with a visible cell on a screen COLUMNS wide.
    pub(super) fn placed_rasters(
        &self,
        columns: usize,
        visible: impl Copy + Fn(bool, u64) -> bool,
    ) -> impl Iterator<Item = &Arc<TerminalRaster>> {
        self.screens
            .iter()
            .enumerate()
            .flat_map(move |(i, screen)| screen.rasters(columns, move |row| visible(i == 1, row)))
            .filter_map(|key| self.rasters.get(key).map(|(raster, _)| raster))
    }
}

fn canvas_bytes(fit: &Fit) -> usize {
    fit.canvas().iter().map(|&side| side as usize).product::<usize>() * 4
}

/// The canvas of a placement. FIT says where the source rectangle lands on it.
fn draw(rgba: &[u8], width: u32, request: &Request, fit: &Fit) -> Image {
    let (width, height, rgba) = scale::canvas(rgba, width, request, fit);
    Image { width, height, rgba, opaque: false }
}

fn visible_rows(grid: &Grid<Cell>) -> impl Iterator<Item = u64> + '_ {
    (0..grid.screen_lines()).map(|line| grid[Line::from(line)].row_stamp().0)
}
