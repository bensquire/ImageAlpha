//! A quicker way than the tree in `nearest` to find the palette entry closest to a color.
//!
//! The space of colors is cut up into cells, each with a list of the palette entries that are the
//! nearest to some color in it. Usually that's just a few, out of up to 256. An image has colors
//! in a small part of the cells, and many in some of those, so a cell gets its list once a few
//! colors have turned up in it.

use crate::pal::{f_pixel, PalF, PalIndex, LIQ_WEIGHT_A, LIQ_WEIGHT_B, LIQ_WEIGHT_G, LIQ_WEIGHT_R};
use core::array;
use core::sync::atomic::{AtomicU8, Ordering::Relaxed};
use std::sync::OnceLock;

/// Cells along each of red, green and blue
const CELLS: usize = 32;
/// Cells when there are enough colors to look up to fill more of them. It takes 27 ms off remapping
/// a 16 MP smooth gradient's 110 ms. K-means, with fewer colors, is a third slower with this many.
const MORE_CELLS: usize = 64;
const MIN_LOOKUPS_FOR_MORE_CELLS: usize = 4_000_000;
/// Dithering makes colors that are out of range, so there are more cells on both sides: this
/// fraction of the ones within it.
const MARGIN: usize = 8;
/// Cells are in blocks of this many along each side: entries too far from
/// a whole block are ruled out once for all of its cells.
const BLOCK: usize = 4;
/// A cell's list takes about as long to make as looking this many colors up in the tree
const LOOKUPS_BEFORE_LIST: u8 = 4;
/// Slices of alpha, from transparent to opaque
const ALPHA_SLICES: usize = 32;
/// Opaque colors have a slice to themselves, after these, and the ones in the margin
const OPAQUE_SLICE: usize = ALPHA_SLICES + ALPHA_SLICES / MARGIN;

/// How far from fully opaque a color can be and still count as it. Averaging opaque colors
/// rounds to within this.
const OPAQUE_TOLERANCE: f32 = 1e-6;
/// Cells reach this far into their neighbours, which is more than rounding can move a color
const EDGE_TOLERANCE: f32 = 1e-6;
/// More than rounding can change the difference between two colors
const DIFF_TOLERANCE: f32 = 1e-6;

pub(crate) struct Grid<'pal> {
    palette: &'pal PalF,
    /// Along each side
    cells: usize,
    slices: [OnceLock<Box<Slice>>; OPAQUE_SLICE + 1],
}

/// Blocks for colors of about the same alpha
struct Slice {
    alpha: Span,
    blocks: Box<[OnceLock<Box<Block>>]>,
}

struct Block {
    /// The entries that can be in a list in this block
    near: Box<[PalIndex]>,
    cells: [Cell; BLOCK * BLOCK * BLOCK],
}

#[derive(Default)]
struct Cell {
    entries: OnceLock<Box<[FourEntries]>>,
    /// Lookups before there was a list
    lookups: AtomicU8,
}

/// Four palette entries, by channel, to compare with a color all at once
#[derive(Clone, Copy)]
#[repr(C, align(16))]
struct FourEntries {
    a: [f32; 4],
    r: [f32; 4],
    g: [f32; 4],
    b: [f32; 4],
    index: [PalIndex; 4],
}

#[derive(Clone, Copy)]
struct Span {
    start: f32,
    end: f32,
}

impl Span {
    /// The nth of equal parts, after some in the margin
    fn nth(n: usize, margin: usize, size: f32) -> Self {
        let start = (n as f32 - margin as f32) * size;
        Self { start: start - EDGE_TOLERANCE, end: start + size + EDGE_TOLERANCE }
    }

    /// The smallest and largest square of a number in the span
    fn square_range(self) -> (f32, f32) {
        let (start, end) = (self.start * self.start, self.end * self.end);
        let smallest = if self.start <= 0. && self.end >= 0. { 0. } else { start.min(end) };
        (smallest, start.max(end))
    }
}

/// Red, green and blue of a cell, or a block, out of this many along each side
fn channel_spans([r, g, b]: [usize; 3], count: usize) -> [Span; 3] {
    let span = |n, weight| Span::nth(n, count / MARGIN, weight / count as f32);
    [span(r, LIQ_WEIGHT_R), span(g, LIQ_WEIGHT_G), span(b, LIQ_WEIGHT_B)]
}

/// Of the entries, those that can be the nearest to a color within the spans: not the ones that
/// are always further than another one is at its furthest.
fn nearest_within(entries: impl Iterator<Item = PalIndex> + Clone, palette: &[f_pixel], alpha: Span, channels: [Span; 3]) -> Box<[PalIndex]> {
    // The bounds of `f_pixel::diff`, which is a sum over channels of the larger square. Bounds of
    // the parts may be looser than bounds of the whole, which only makes the list longer.
    let diff_range = |index: PalIndex| {
        let entry = palette[usize::from(index)];
        let (mut smallest, mut largest) = (0., 0.);
        for (span, channel) in channels.into_iter().zip([entry.r, entry.g, entry.b]) {
            let on_black = Span { start: span.start - channel, end: span.end - channel };
            let on_white = Span { start: on_black.start + entry.a - alpha.end, end: on_black.end + entry.a - alpha.start };
            let (black, white) = (on_black.square_range(), on_white.square_range());
            smallest += black.0.max(white.0);
            largest += black.1.max(white.1);
        }
        (smallest, largest)
    };
    let limit = entries.clone().map(|i| diff_range(i).1).fold(f32::MAX, f32::min) + DIFF_TOLERANCE;
    entries.filter(|&i| diff_range(i).0 <= limit).collect()
}

impl<'pal> Grid<'pal> {
    /// For looking up about this many colors
    pub fn new(palette: &'pal PalF, lookups: usize) -> Self {
        let cells = if lookups < MIN_LOOKUPS_FOR_MORE_CELLS { CELLS } else { MORE_CELLS };
        Self { palette, cells, slices: array::from_fn(|_| OnceLock::new()) }
    }

    /// The nearest entry and its difference, unless none is nearer than the one given.
    /// `None` means to use the tree: there's no list here yet, the color is far out of range, or two
    /// entries are as near as each other. That's about one color in ten million, and which of the two
    /// the tree finds can't be told from here.
    #[inline(always)]
    pub fn search(&self, px: &f_pixel, mut nearest: PalIndex, mut nearest_diff: f32) -> Option<(PalIndex, f32)> {
        let margin = (self.cells / MARGIN) as f32;
        let scale = self.cells as f32;
        let r = px.r * (1. / LIQ_WEIGHT_R) * scale + margin;
        let g = px.g * (1. / LIQ_WEIGHT_G) * scale + margin;
        let b = px.b * (1. / LIQ_WEIGHT_B) * scale + margin;
        let cells = self.cells + self.cells / MARGIN * 2;
        let in_range = 0. ..cells as f32;
        if !(in_range.contains(&r) && in_range.contains(&g) && in_range.contains(&b)) {
            return None;
        }
        let slice_index = if (px.a - LIQ_WEIGHT_A).abs() <= OPAQUE_TOLERANCE {
            OPAQUE_SLICE
        } else if (0. ..LIQ_WEIGHT_A * (OPAQUE_SLICE as f32 / ALPHA_SLICES as f32)).contains(&px.a) {
            ((px.a * (ALPHA_SLICES as f32 / LIQ_WEIGHT_A)) as usize).min(OPAQUE_SLICE - 1)
        } else {
            return None;
        };
        let [r, g, b] = [r as usize, g as usize, b as usize];
        let blocks = cells / BLOCK;
        let slice = self.slices[slice_index].get_or_init(|| Box::new(Slice::new(slice_index, blocks)));
        let block = slice.blocks[(r / BLOCK * blocks + g / BLOCK) * blocks + b / BLOCK]
            .get_or_init(|| slice.block([r, g, b], self));
        let cell = &block.cells[(r % BLOCK * BLOCK + g % BLOCK) * BLOCK + b % BLOCK];
        let entries = match cell.entries.get() {
            Some(entries) => entries,
            None if cell.lookups.fetch_add(1, Relaxed) < LOOKUPS_BEFORE_LIST => return None,
            None => cell.entries.get_or_init(|| block.near_cell([r, g, b], slice.alpha, self)),
        };
        let mut as_near = 0;
        for four in &**entries {
            let (nearer, count) = four.nearer_than(nearest_diff, px);
            if let Some(nearer) = nearer {
                (nearest, nearest_diff) = nearer;
                as_near = 0;
            }
            as_near += count;
        }
        if as_near > 1 {
            return None;
        }
        Some((nearest, nearest_diff))
    }
}

impl Slice {
    fn new(slice: usize, blocks: usize) -> Self {
        Self {
            alpha: if slice == OPAQUE_SLICE {
                Span { start: LIQ_WEIGHT_A - OPAQUE_TOLERANCE, end: LIQ_WEIGHT_A + OPAQUE_TOLERANCE }
            } else {
                Span::nth(slice, 0, LIQ_WEIGHT_A / ALPHA_SLICES as f32)
            },
            blocks: std::iter::repeat_with(OnceLock::new).take(blocks * blocks * blocks).collect(),
        }
    }

    #[cold]
    fn block(&self, cell: [usize; 3], grid: &Grid<'_>) -> Box<Block> {
        let all = (0..grid.palette.len()).map(|i| i as PalIndex);
        let channels = channel_spans(cell.map(|c| c / BLOCK), grid.cells / BLOCK);
        Box::new(Block {
            near: nearest_within(all, grid.palette.as_slice(), self.alpha, channels),
            cells: array::from_fn(|_| Cell::default()),
        })
    }
}

impl Block {
    #[cold]
    fn near_cell(&self, cell: [usize; 3], alpha: Span, grid: &Grid<'_>) -> Box<[FourEntries]> {
        let palette = grid.palette.as_slice();
        nearest_within(self.near.iter().copied(), palette, alpha, channel_spans(cell, grid.cells))
            .chunks(4).map(|four| FourEntries::new(four, palette)).collect()
    }
}

impl FourEntries {
    fn new(indexes: &[PalIndex], palette: &[f_pixel]) -> Self {
        // entries that aren't there are too far away to be found
        let mut new = Self { a: [1e9; 4], r: [1e9; 4], g: [1e9; 4], b: [1e9; 4], index: [0; 4] };
        for (i, &index) in indexes.iter().enumerate() {
            let px = palette[usize::from(index)];
            (new.a[i], new.r[i], new.g[i], new.b[i], new.index[i]) = (px.a, px.r, px.g, px.b, index);
        }
        new
    }

    /// The nearest of them with its `f_pixel::diff`, if that's smaller than the one given. Then how many
    /// have the smaller of the two. Dithering waits for the first before the next pixel, but not for the count.
    #[cfg(target_arch = "aarch64")]
    #[inline(always)]
    fn nearer_than(&self, limit: f32, px: &f_pixel) -> (Option<(PalIndex, f32)>, u32) {
        use core::arch::aarch64::*;
        unsafe {
            let alphas = vsubq_f32(vld1q_f32(self.a.as_ptr()), vdupq_n_f32(px.a));
            let channel = |px_channel: f32, channel: &[f32; 4]| {
                let on_black = vsubq_f32(vdupq_n_f32(px_channel), vld1q_f32(channel.as_ptr()));
                let on_white = vaddq_f32(on_black, alphas);
                vmaxq_f32(vmulq_f32(on_black, on_black), vmulq_f32(on_white, on_white))
            };
            let diffs = vaddq_f32(channel(px.r, &self.r), vaddq_f32(channel(px.g, &self.g), channel(px.b, &self.b)));
            let smallest = vminvq_f32(diffs);
            let count = |diff: f32| vaddvq_u32(vshrq_n_u32::<31>(vceqq_f32(diffs, vdupq_n_f32(diff))));
            if smallest >= limit {
                return (None, count(limit));
            }
            // 16 bits for each of the four, all set in those that are the smallest
            let is_smallest = vget_lane_u64::<0>(vreinterpret_u64_u16(vmovn_u32(vceqq_f32(diffs, vdupq_n_f32(smallest)))));
            let index = self.index[(is_smallest.trailing_zeros() / 16) as usize % 4];
            (Some((index, smallest)), count(smallest))
        }
    }

    #[cfg(not(target_arch = "aarch64"))]
    fn nearer_than(&self, limit: f32, px: &f_pixel) -> (Option<(PalIndex, f32)>, u32) {
        let diffs = [0, 1, 2, 3].map(|i| px.diff(&f_pixel(rgb::Argb { a: self.a[i], r: self.r[i], g: self.g[i], b: self.b[i] })));
        let nearer = (0..4).map(|i| (self.index[i], diffs[i])).filter(|&(_, diff)| diff < limit).min_by(|a, b| a.1.total_cmp(&b.1));
        let smallest = nearer.map_or(limit, |(_, diff)| diff);
        (nearer, diffs.iter().filter(|&&diff| diff == smallest).count() as u32)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pal::{gamma_lut, PalPop, ARGBF, RGBA};

    /// A third are translucent, and one is fully transparent
    fn random_color(seed: u32) -> RGBA {
        let [r, g, b, a] = (seed.wrapping_mul(0x9E37_79B9) ^ seed.wrapping_mul(0x85EB_CA6B).rotate_left(13)).to_le_bytes();
        RGBA::new(r, g, b, if seed % 3 == 2 { a } else { 255 })
    }

    #[test]
    fn finds_what_comparing_with_every_entry_finds() {
        let lut = gamma_lut(0.45455);
        for (len, lookups) in [(1, 0), (2, 0), (5, 0), (40, 0), (256, 0), (256, MIN_LOOKUPS_FOR_MORE_CELLS)] {
            let mut palette = PalF::new();
            for i in 0..len {
                palette.push(f_pixel::from_rgba(&lut, random_color(i)), PalPop::new(1.));
            }
            let entries = palette.as_slice();
            let grid = Grid::new(&palette, lookups);
            for i in 0..50_000 {
                let mut px = f_pixel::from_rgba(&lut, random_color(1_000_000 + i));
                // some are out of range, like dithered ones
                px.0 *= [1., 0.99, 1.1][i as usize / 3 % 3];
                px.0 -= [0., 0.01][i as usize / 9 % 2] * f32::from(u8::from(px.a > 0.1));
                let expected = entries.iter().map(|entry| px.diff(entry)).fold(f32::MAX, f32::min);

                // as many times as it takes for there to be a list
                let (found, diff) = (0..=LOOKUPS_BEFORE_LIST).find_map(|_| grid.search(&px, 0, px.diff(&entries[0]))).unwrap();

                assert_eq!(diff, expected, "{len} entries, color {i}: {px:?}");
                assert_eq!(px.diff(&entries[usize::from(found)]), expected);
            }
        }
    }

    #[test]
    fn leaves_colors_far_out_of_range_to_the_tree() {
        let white = f_pixel::from_rgba(&gamma_lut(0.45455), RGBA::new(255, 255, 255, 255));
        let mut palette = PalF::new();
        palette.push(white, PalPop::new(1.));
        let grid = Grid::new(&palette, 0);
        let search = |px: ARGBF| (0..=LOOKUPS_BEFORE_LIST).find_map(|_| grid.search(&f_pixel(px), 9, 1.));
        assert_eq!(search(white.0), Some((0, 0.)));

        for beyond in [-0.2, 1.2] {
            assert_eq!(search(ARGBF { a: white.a * beyond, ..white.0 }), None);
            assert_eq!(search(ARGBF { r: white.r * beyond, ..white.0 }), None);
            assert_eq!(search(ARGBF { g: white.g * beyond, ..white.0 }), None);
            assert_eq!(search(ARGBF { b: white.b * beyond, ..white.0 }), None);
        }
    }

    #[test]
    fn leaves_ties_to_the_tree() {
        let lut = gamma_lut(0.45455);
        let color = |r, g| f_pixel::from_rgba(&lut, RGBA::new(r, g, 90, 255));
        // one ahead of the pair, to have them in the same four, and then one in each of two
        for entries_before in [1, 3] {
            let mut palette = PalF::new();
            for _ in 0..entries_before {
                palette.push(color(100, 104), PalPop::new(1.));
            }
            palette.push(color(100, 100), PalPop::new(1.));
            palette.push(color(100, 100), PalPop::new(1.));
            let grid = Grid::new(&palette, 0);
            let search = |px: f_pixel| (0..=LOOKUPS_BEFORE_LIST).find_map(|_| grid.search(&px, 0, px.diff(&palette.as_slice()[0])));

            assert_eq!(search(color(100, 101)), None);
        }
    }
}
