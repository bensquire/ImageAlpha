use crate::hist::{HistItem, HistogramInternal};
use crate::pal::{f_pixel, PalF, PalLen, PalPop, ARGBF};
use crate::quant::quality_to_mse;
use crate::OrdFloat;
use core::cmp::Reverse;
use rayon::prelude::*;
use rgb::prelude::*;

/// Enough colors to be worth handing to another core
const COLORS_PER_TASK: usize = 4096;

struct MedianCutter<'hist> {
    boxes: Vec<MBox<'hist>>,
    hist_total_perceptual_weight: f64,
    target_colors: PalLen,
}

struct MBox<'hist> {
    /// Histogram entries that fell into this bucket
    pub colors: &'hist mut [HistItem],
    pub stats: BoxStats,
    /// The box's split, when it has been made before being asked for
    split: Option<Box<Split>>,
}

struct BoxStats {
    /// Center color selected to represent the colors
    pub avg_color: f_pixel,
    /// Difference from the average color, per channel, weighed using `adjusted_weight`
    pub variance: ARGBF,
    pub adjusted_weight_sum: f64,
    pub total_error: Option<f64>,
    /// max color difference between avg_color and any histogram entry
    pub max_error: f32,
}

/// Made while the two halves were still one box
struct Split {
    /// Where the right half begins
    right_start: usize,
    halves: [BoxStats; 2],
    /// Splitting puts the box's colors in another order. This is the one they had, for when the
    /// split isn't wanted after all: the order makes a difference to the sums done later.
    colors_before: Box<[HistItem]>,
}

impl BoxStats {
    fn new(hist: &[HistItem]) -> Self {
        debug_assert!(!hist.is_empty());
        let (avg_color, adjusted_weight_sum) = weighed_average_color(hist);
        debug_assert!(adjusted_weight_sum.is_finite());
        let mut variance = ARGBF::default();
        let mut max_error = 0.;
        for item in hist {
            variance += (avg_color.0 - item.color.0).map(|c| c * c) * item.adjusted_weight;
            let diff = avg_color.diff(&item.color);
            if diff > max_error {
                max_error = diff;
            }
        }
        Self { avg_color, variance, adjusted_weight_sum, total_error: None, max_error }
    }

    /// How much the box needs splitting
    fn score(&self, max_mse: f64) -> f64 {
        let sum = self.adjusted_weight_sum * self.variance.iter().map(|f| f as f64).sum::<f64>();
        if f64::from(self.max_error) > max_mse {
            sum * f64::from(self.max_error) / max_mse
        } else {
            sum
        }
    }
}

impl<'hist> MBox<'hist> {
    pub fn new(hist: &'hist mut [HistItem]) -> Self {
        Self { stats: BoxStats::new(hist), colors: hist, split: None }
    }

    pub fn compute_total_error(&mut self) -> f64 {
        let avg = self.stats.avg_color;
        let colors = self.split.as_ref().map_or(&*self.colors, |split| &split.colors_before);
        let e = colors.iter().map(move |a| f64::from(avg.diff(&a.color)) * f64::from(a.perceptual_weight)).sum::<f64>();
        self.stats.total_error = Some(e);
        e
    }

    pub fn prepare_sort(&mut self) {
        struct ChanVariance {
            pub chan: usize,
            pub variance: f32,
        }

        // Sort dimensions by their variance, and then sort colors first by dimension with the highest variance
        let vars: [f32; 4] = rgb::bytemuck::cast(self.stats.variance);
        let mut channels = [
            ChanVariance { chan: 0, variance: vars[0] },
            ChanVariance { chan: 1, variance: vars[1] },
            ChanVariance { chan: 2, variance: vars[2] },
            ChanVariance { chan: 3, variance: vars[3] },
        ];
        channels.sort_unstable_by_key(|ch| Reverse(OrdFloat::new(ch.variance)));

        for item in self.colors.iter_mut() {
            let chans: [f32; 4] = rgb::bytemuck::cast(item.color.0);
            // Only the first channel really matters. But other channels are included, because when trying median cut
            // many times with different histogram weights, I don't want sort randomness to influence the outcome.
            item.sort_val_pal_index_union = (u32::from((chans[channels[0].chan] * 65535.) as u16) << 16)
                | u32::from(((chans[channels[2].chan] + chans[channels[1].chan] / 2. + chans[channels[3].chan] / 4.) * 65535.) as u16); // box will be split to make color_weight of each side even
        }
    }

    fn median_color(&mut self) -> f_pixel {
        let len = self.colors.len();
        let (_, mid_item, _) = self.colors.select_nth_unstable_by_key(len / 2, |a| a.mc_sort_value());
        mid_item.color
    }

    pub fn prepare_color_weight_total(&mut self) -> f64 {
        let median = self.median_color();
        self.colors.iter_mut().map(move |a| {
            let w = (median.diff(&a.color).sqrt() * (2. + a.adjusted_weight)).sqrt();
            debug_assert!(w.is_finite());
            a.mc_color_weight = w;
            f64::from(w)
        })
        .sum()
    }

    /// Splits the box in place, keeping what it takes to put it back.
    fn split_ahead(&mut self) {
        let colors_before = Box::from(&*self.colors);
        self.prepare_sort();
        let half_weight = self.prepare_color_weight_total() / 2.;
        // yeah, there's some off-by-one error in there
        let right_start = hist_item_sort_half(self.colors, half_weight).max(1);

        let (left, right) = self.colors.split_at(right_start);
        let (left, mut right) = if self.colors.len() > COLORS_PER_TASK {
            rayon::join(|| BoxStats::new(left), || BoxStats::new(right))
        } else {
            (BoxStats::new(left), BoxStats::new(right))
        };
        right.adjusted_weight_sum = self.stats.adjusted_weight_sum - left.adjusted_weight_sum;
        self.split = Some(Box::new(Split { right_start, halves: [left, right], colors_before }));
    }

    fn undo_split(&mut self) {
        if let Some(split) = self.split.take() {
            self.colors.clone_from_slice(&split.colors_before);
        }
    }

    fn into_halves(mut self) -> [Self; 2] {
        if self.split.is_none() {
            self.split_ahead();
        }
        let Split { right_start, halves: [left_stats, right_stats], .. } = *self.split.take().unwrap();
        let (left, right) = self.colors.split_at_mut(right_start);
        [
            MBox { colors: left, stats: left_stats, split: None },
            MBox { colors: right, stats: right_stats, split: None },
        ]
    }
}

/// LLVM 21 can't reliably optimize out bounds checks - it keeps forgetting the known range
/// of values at any non-trivial if/else.
/// When LLVM fails to optimize out checks, it's way better to have a fallback value than a panic.
/// The fallback doesn't have side effects and allows code reordering.
#[inline(always)]
fn mc_sort_value(base: &[HistItem], idx: usize) -> Option<u32> {
    debug_assert!(base.get(idx).is_some());
    base.get(idx).map(|item| item.mc_sort_value())
}

#[inline]
fn qsort_pivot(base: &[HistItem]) -> Option<usize> {
    let len = base.len();
    if len < 32 {
        return Some(len / 2);
    }
    let mut pivots = [8, len / 2, len - 1];
    pivots.sort_unstable_by_key(move |&idx| mc_sort_value(base, idx).unwrap_or_default());
    // this is redundant, but tracking `!base.is_empty()` through `qsort_pivot()` is too much for LLVM
    debug_assert!(pivots[1] < base.len());
    (pivots[1] < base.len()).then_some(pivots[1])
}

fn qsort_partition(base: &mut [HistItem]) -> Option<usize> {
    let mut r = base.len();
    base.swap(qsort_pivot(base)?, 0);
    let pivot_value = mc_sort_value(base, 0)?;
    let mut l = 1;
    while l < r {
        if mc_sort_value(base, l)? >= pivot_value {
            l += 1;
        } else {
            r -= 1;
            while l < r && mc_sort_value(base, r)? <= pivot_value {
                r -= 1;
            }
            debug_assert!(l < base.len() && r < base.len());
            if r >= base.len() { return None; } // always false, but LLVM needs this ;(
            base.swap(l, r);
        }
    }
    l -= 1;
    if l >= base.len() { return None; } // always false, but LLVM needs this ;(
    base.swap(l, 0);
    Some(l)
}

/// sorts the slice to make the sum of weights lower than `weight_half_sum` one side,
/// returns index of the edge between <halfvar and >halfvar parts of the set
#[inline(never)]
fn hist_item_sort_half(mut base: &mut [HistItem], mut weight_half_sum: f64) -> usize {
    let mut base_index = 0;
    if base.is_empty() {
        return 0;
    }
    loop {
        let Some(partition) = qsort_partition(base) else { return base_index; };
        let Some((left, right)) = base.split_at_mut_checked(partition + 1) else { return base_index; }; // +1, because pivot stays on the left side
        let left_sum = left.iter().map(|c| f64::from(c.mc_color_weight)).sum::<f64>();
        if left_sum >= weight_half_sum {
            match left.get_mut(..partition) { // trim pivot point, avoid panic branch in [..]
                Some(left) if !left.is_empty() => { base = left; continue; },
                _ => return base_index,
            }
        }
        weight_half_sum -= left_sum;
        base_index += left.len();
        if !right.is_empty() {
            base = right;
        } else {
            return base_index;
        }
    }
}

impl<'hist> MedianCutter<'hist> {
    fn total_box_error_below_target(&mut self, mut target_mse: f64) -> bool {
        target_mse *= self.hist_total_perceptual_weight;
        let mut total_error = self.boxes.iter().filter_map(|mb| mb.stats.total_error).sum::<f64>();
        if total_error > target_mse {
            return false;
        }
        for mb in self.boxes.iter_mut().filter(|mb| mb.stats.total_error.is_none()) {
            total_error += mb.compute_total_error();
            if total_error > target_mse {
                return false;
            }
        }
        true
    }

    pub fn new(hist: &'hist mut HistogramInternal, target_colors: PalLen) -> Self {
        let hist_total_perceptual_weight = hist.total_perceptual_weight;

        debug_assert!(hist.clusters[0].begin == 0);
        debug_assert!(hist.clusters.last().unwrap().end as usize == hist.items.len());

        let mut hist_items = &mut hist.items[..];
        let mut clusters = Vec::new();

        let used_boxes = hist.clusters.iter().filter(|b| b.begin != b.end).count();
        if used_boxes <= target_colors as usize / 3 {
            // boxes are guaranteed to be sorted
            let mut prev_end = 0;
            for b in hist.clusters.iter().filter(|b| b.begin != b.end) {
                let begin = b.begin as usize;
                debug_assert_eq!(begin, prev_end);
                let end = b.end as usize;
                prev_end = end;
                let (this_box, rest) = hist_items.split_at_mut(end - begin);
                hist_items = rest;
                clusters.push(this_box);
            }
        } else {
            clusters.push(hist_items);
        }
        let boxes = clusters.into_par_iter().with_max_len(1).map(MBox::new).collect();

        Self { boxes, hist_total_perceptual_weight, target_colors }
    }

    fn into_palette(mut self) -> PalF {
        let entries = self.boxes.par_iter_mut().enumerate().map(|(pal_index, mbox)| {
            mbox.undo_split();
            mbox.colors.iter_mut().for_each(move |a| a.set_likely_palette_index(pal_index as _));

            // store total color popularity (perceptual_weight is approximation of it)
            let pop = mbox.colors.iter().map(|a| f64::from(a.perceptual_weight)).sum::<f64>();
            let mut representative_color = mbox.stats.avg_color;
            if mbox.colors.len() > 2 {
                representative_color = mbox.colors.iter().min_by_key(|a| OrdFloat::new(representative_color.diff(&a.color))).map(|a| a.color).unwrap_or_default();
            }
            (representative_color, PalPop::new(pop as f32))
        }).collect::<Vec<_>>();

        let mut palette = PalF::new();
        for (color, pop) in entries {
            palette.push(color, pop);
        }
        palette
    }

    fn cut(mut self, target_mse: f64, max_mse: f64) -> PalF {
        let max_mse = max_mse.max(quality_to_mse(20));

        while self.boxes.len() < self.target_colors as usize {
            // first splits boxes that exceed quality limit (to have colors for things like odd green pixel),
            // later raises the limit to allow large smooth areas/gradients get colors.
            let fraction_done = self.boxes.len() as f64 / f64::from(self.target_colors);
            let current_max_mse = (fraction_done * 16.).mul_add(max_mse, max_mse);
            let Some(best) = self.best_splittable_box(current_max_mse) else {
                break
            };
            if self.boxes[best].split.is_none() {
                self.split_likely_boxes(current_max_mse);
            }
            let halves = self.boxes.swap_remove(best).into_halves();
            self.boxes.extend(halves);

            if self.total_box_error_below_target(target_mse) {
                break;
            }
        }

        self.into_palette()
    }

    fn best_splittable_box(&self, max_mse: f64) -> Option<usize> {
        self.boxes.iter().enumerate()
            .filter(|(_, mbox)| mbox.colors.len() > 1)
            .max_by_key(|(_, mbox)| OrdFloat::new64(mbox.stats.score(max_mse)))
            .map(|(i, _)| i)
    }

    /// Boxes are split one at a time, the one that needs it most first, and which that is isn't
    /// known until the last one has been split. But most boxes get their turn, so this splits
    /// all that might, a core to each. The boxes that turn out not to be needed are put back,
    /// and the palette is the same as from splitting only the best each time.
    fn split_likely_boxes(&mut self, max_mse: f64) {
        let splits_left = self.target_colors as usize - self.boxes.len();
        let mut likely: Vec<_> = self.boxes.iter_mut().filter(|mbox| mbox.colors.len() > 1)
            .map(|mbox| (OrdFloat::new64(mbox.stats.score(max_mse)), mbox)).collect();
        likely.sort_by_key(|&(score, _)| Reverse(score));
        likely.truncate(splits_left);
        likely.retain(|(_, mbox)| mbox.split.is_none());
        // the longest first, so that none is left running alone at the end
        likely.sort_by_key(|(_, mbox)| Reverse(mbox.colors.len()));
        likely.into_par_iter().with_max_len(1).for_each(|(_, mbox)| mbox.split_ahead());
    }
}

#[inline(never)]
pub(crate) fn mediancut(hist: &mut HistogramInternal, target_colors: PalLen, target_mse: f64, max_mse_per_color: f64) -> PalF {
    MedianCutter::new(hist, target_colors).cut(target_mse, max_mse_per_color)
}

/// The average, and the sum of the weights
fn weighed_average_color(hist: &[HistItem]) -> (f_pixel, f64) {
    let mut t = f_pixel::default();
    let mut sum = 0.;
    let mut precise_sum = 0.;
    for c in hist {
        debug_assert!(c.adjusted_weight.is_finite() && c.adjusted_weight > 0.);
        sum += c.adjusted_weight;
        precise_sum += f64::from(c.adjusted_weight);
        t.0 += c.color.0 * c.adjusted_weight;
    }
    if sum != 0. {
        t.0 /= sum;
    }
    (t, precise_sum)
}

#[cfg(test)]
fn skewed_histogram() -> HistogramInternal {
    use crate::{Attributes, Histogram, HistogramEntry, RGBA};
    let mut attributes = Attributes::new();
    attributes.set_speed(1).unwrap();
    let mut histogram = Histogram::new(&attributes);
    let entries: Vec<_> = (0..20_000u32).map(|i| {
        let [r, g, b, count] = i.wrapping_mul(0x9E37_79B9).rotate_left(11).wrapping_mul(0x85EB_CA6B).to_le_bytes();
        // mostly dark with a few far out, so that one half of a box can need splitting more than other boxes do
        let skewed = |c: u8| (f32::from(c) / 255.).powi(5).mul_add(200., f32::from(c) / 5.) as u8;
        HistogramEntry { color: RGBA::new(skewed(r), skewed(g), skewed(b), 255), count: u32::from(count) + 1 }
    }).collect();
    histogram.add_colors(&entries, 0.).unwrap();
    histogram.finalize_builder(0.45455).unwrap()
}

#[test]
fn splitting_ahead_makes_the_same_palette_as_one_at_a_time() {
    let histogram = skewed_histogram();

    for target_colors in [2, 3, 10, 100, 256] {
        let (mut ahead, mut one_at_a_time) = (histogram.clone(), histogram.clone());
        let max_mse = quality_to_mse(20);
        let mut cutter = MedianCutter::new(&mut one_at_a_time, target_colors);
        while cutter.boxes.len() < target_colors as usize {
            let fraction_done = cutter.boxes.len() as f64 / f64::from(target_colors);
            let best = cutter.best_splittable_box((fraction_done * 16.).mul_add(max_mse, max_mse)).unwrap();
            let halves = cutter.boxes.swap_remove(best).into_halves();
            cutter.boxes.extend(halves);
        }
        let expected = cutter.into_palette();

        let palette = mediancut(&mut ahead, target_colors, 0., 0.);

        assert_eq!(palette.as_slice(), expected.as_slice(), "{target_colors} colors");
        // later steps add the colors up in this order
        let order = |histogram: &HistogramInternal| histogram.items.iter().map(|item| item.color).collect::<Vec<_>>();
        assert_eq!(order(&ahead), order(&one_at_a_time), "{target_colors} colors");
    }
}

#[test]
fn a_box_split_ahead_has_the_same_total_error() {
    let mut histogram = skewed_histogram();
    let mut mbox = MBox::new(&mut histogram.items);
    let expected = mbox.compute_total_error();

    mbox.split_ahead();

    assert_eq!(mbox.compute_total_error(), expected);
}
