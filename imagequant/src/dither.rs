//! Remapping with Floyd-Steinberg dithering

use crate::image::Image;
use crate::nearest::Nearest;
use crate::pal::{f_pixel, PalF, PalIndex, ARGBF};
use crate::quant::QuantizationResult;
use crate::remap::DitherMapMode;
use crate::rows::{try_default_vec, DynamicRows, TempRow};
use crate::seacow::RowBitmapMut;
use crate::Error;
use core::mem::MaybeUninit;
use rayon::prelude::*;

/// Errors left by dithering a row are kept for comparing after every this many rows
const ROWS_PER_CHECKPOINT: usize = 16;

/// Uses edge/noise map to apply dithering only to flat areas. Dithering on edges creates jagged lines, and noisy areas are "naturally" dithered.
///
///  If `output_image_is_remapped` is true, only pixels noticeably changed by error diffusion will be written to output image.
#[inline(never)]
pub(crate) fn remap_to_palette_floyd(image: &Image, mut output_pixels: RowBitmapMut<'_, MaybeUninit<PalIndex>>, palette: &PalF, quant: &QuantizationResult, max_error: f32, output_image_is_remapped: bool) -> Result<(), Error> {
    let (width, height) = (image.width(), image.height());
    let progress_stage1 = if quant.use_dither_map != DitherMapMode::None { 20. } else { 0. };
    let is_aborted = |parts_done: f32| quant.remap_progress(progress_stage1 + parts_done * (100. - progress_stage1));
    if is_aborted(0.) {
        return Err(Error::Aborted);
    }

    let dither_map = if quant.use_dither_map != DitherMapMode::None {
        image.dither_map.as_deref().or(image.edges()).unwrap_or(&[])
    } else {
        &[]
    };
    // response to this value is non-linear and without it any value < 0.8 would give almost no dithering
    let mut base_level = (1. - quant.dither_level).mul_add(-(1. - quant.dither_level), 1.) * (15. / 16.); // prevent small errors from accumulating
    if !dither_map.is_empty() {
        base_level *= 1. / 255.; // dither_map is in 0-255 scale
    }

    let nearest = Nearest::for_lookups(palette, width * height)?;
    let palette = palette.as_slice();
    let transparent_index = if image.background.is_some() { nearest.search(&f_pixel::default(), 0).0 } else { 0 };
    let background = image.background.as_ref().map(|bg| &bg.px)
        .filter(|_| palette[transparent_index as usize].is_fully_transparent());

    let dithering = Dithering {
        px: &image.px,
        background,
        dither_map,
        base_level,
        max_error,
        nearest: &nearest,
        palette,
        transparent_index,
        // when using remapping on top of a background, lots of pixels may be transparent, making poor guesses
        // (guesses are for speed, and make no difference except between entries that are as near as each other)
        guess_from_output: output_image_is_remapped && background.is_none(),
    };

    let threads = rayon::current_num_threads();
    let num_parts = if quant.seamless_dithering {
        (height / (ROWS_PER_CHECKPOINT * 2)).clamp(1, threads)
    } else {
        // Chunks have overhead, so should be big (more than 2 bring diminishing results). Chunks risk causing seams, so should be tall.
        (width * height / 524_288).min(height / 128).max(if height > 128 {2} else {1}).min(threads)
    };
    let rows_per_part = height.div_ceil(num_parts);
    let mut parts = output_pixels.chunks(rows_per_part).enumerate().map(|(i, rows)| {
        Ok(Part { first_row: i * rows_per_part, rows, errors: dithering.no_errors()?, checkpoints: Vec::new(), guesses: Vec::new() })
    }).collect::<Result<Vec<_>, Error>>()?;

    if quant.seamless_dithering {
        dithering.dither_seamlessly(&mut parts, is_aborted)
    } else {
        parts.into_par_iter().try_for_each(|part| dithering.dither_separately(part))
    }
}

struct Dithering<'a> {
    px: &'a DynamicRows<'a, 'a>,
    background: Option<&'a DynamicRows<'a, 'a>>,
    dither_map: &'a [u8],
    base_level: f32,
    max_error: f32,
    nearest: &'a Nearest<'a>,
    palette: &'a [f_pixel],
    transparent_index: PalIndex,
    guess_from_output: bool,
}

/// Rows to dither on one core
struct Part<'a> {
    first_row: usize,
    rows: RowBitmapMut<'a, MaybeUninit<PalIndex>>,
    /// Errors to spread to the next row
    errors: Errors,
    /// What `errors` was along the way
    checkpoints: Vec<Errors>,
    /// What `rows` was before dithering, if that's where guesses are from
    guesses: Vec<MaybeUninit<PalIndex>>,
}

/// For two rows, which take turns in being the one that's dithered and the one after it
type Errors = Box<[f_pixel]>;

impl Dithering<'_> {
    fn no_errors(&self) -> Result<Errors, Error> {
        // +2 saves from checking out of bounds access
        Ok(try_default_vec((self.px.width() + 2) * 2)?.into())
    }

    /// The same result as dithering all rows one after another, on many cores.
    ///
    /// Errors can't be known before the rows above are done, so each part starts with a guess that
    /// there are none. Then it's done again with the errors the part above has really ended with. Some
    /// of every error is dropped along the way, so after a while, usually 20 to 500 rows in a photo,
    /// it makes no difference any more where they started: the errors are the same as the first time,
    /// and so is everything after. A part that gets to its end without that has changed the errors
    /// for the next one, which has to be done again in turn. At worst, in smooth computer-made
    /// gradients, this goes on part by part to the last, and takes as long as one core does.
    fn dither_seamlessly(&self, parts: &mut [Part<'_>], is_aborted: impl Fn(f32) -> bool) -> Result<(), Error> {
        parts.par_iter_mut().try_for_each(|part| self.dither_until_same(part).map(drop))?;
        let mut has_changed = vec![true; parts.len()];
        for done in 1..parts.len() {
            if is_aborted(done as f32 / parts.len() as f32) {
                return Err(Error::Aborted);
            }
            let errors_above: Vec<_> = parts.iter().zip(&has_changed)
                .map(|(part, &has_changed)| has_changed.then(|| part.errors.clone())).collect();
            has_changed = parts.par_iter_mut().enumerate().map(|(i, part)| {
                let Some(errors) = i.checked_sub(1).and_then(|above| errors_above[above].clone()) else {
                    return Ok(false);
                };
                part.errors = errors;
                self.dither_until_same(part)
            }).collect::<Result<_, Error>>()?;
            if !has_changed.contains(&true) {
                break;
            }
        }
        Ok(())
    }

    /// False if the errors got to be the same as they were the last time, so that the rest is too
    fn dither_until_same(&self, part: &mut Part<'_>) -> Result<bool, Error> {
        let len = part.rows.len();
        let width = self.px.width as usize;
        let mut temp_rows = TempRows::new(width)?;
        // the first part is only done once
        let keeps_guesses = self.guess_from_output && part.first_row > 0;
        if keeps_guesses {
            part.guesses.try_reserve_exact(width * len - part.guesses.len())?;
        }
        for (i, output_row) in part.rows.rows_mut().enumerate() {
            if keeps_guesses {
                // Of two palette entries as near as each other, the guess wins, so it has to be the same every time
                match part.guesses.get(i * width..(i + 1) * width) {
                    Some(guesses) => output_row.copy_from_slice(guesses),
                    None => part.guesses.extend_from_slice(output_row),
                }
            }
            self.dither_row(part.first_row + i, output_row, &mut part.errors, &mut temp_rows);
            if (i + 1) % ROWS_PER_CHECKPOINT == 0 || i + 1 == len {
                match part.checkpoints.get_mut(i / ROWS_PER_CHECKPOINT) {
                    Some(last_time) if *last_time == part.errors => return Ok(false),
                    Some(last_time) => last_time.copy_from_slice(&part.errors),
                    None => part.checkpoints.push(part.errors.clone()),
                }
            }
        }
        Ok(true)
    }

    /// Faster, but can leave a seam above the part
    fn dither_separately(&self, mut part: Part<'_>) -> Result<(), Error> {
        let width = self.px.width as usize;
        let mut temp_rows = TempRows::new(width)?;
        // restart of dithering creates a seam. this does redundant work to init diffusion state,
        // so that later chunks don't start from scratch
        let mut discarded_row = vec![MaybeUninit::new(0); width];
        if part.first_row > 2 {
            for row in part.first_row - 2..part.first_row {
                self.dither_row(row, &mut discarded_row, &mut part.errors, &mut temp_rows);
            }
        }
        for (i, output_row) in part.rows.rows_mut().enumerate() {
            self.dither_row(part.first_row + i, output_row, &mut part.errors, &mut temp_rows);
        }
        Ok(())
    }

    #[inline(never)]
    fn dither_row(&self, row: usize, output_pixels_row: &mut [MaybeUninit<PalIndex>], errors: &mut [f_pixel], temp_rows: &mut TempRows) {
        let width = self.px.width as usize;
        let row_pixels = &self.px.row_f(&mut temp_rows.px, row)[..width];
        let bg_pixels = self.background.map_or(&[][..], |bg| bg.row_f(&mut temp_rows.background, row));
        let dither_map = self.dither_map.get(row * width..(row + 1) * width).unwrap_or(&[]);
        let scan_forward = row % 2 == 0;
        assert_eq!(output_pixels_row.len(), width);

        let (thiserr, nexterr) = {
            // +2 saves from checking out of bounds access
            let (d1, d2) = errors.split_at_mut(width + 2);
            if scan_forward { (d1, d2) } else { (d2, d1) }
        };

        nexterr.fill_with(f_pixel::default);

        let mut undithered_bg_used = 0u8;
        let mut last_match = 0;
        for x in 0..width {
            let col = if scan_forward { x } else { width - 1 - x };
            let thiserr = &mut thiserr[col .. col + 3];
            let nexterr = &mut nexterr[col .. col + 3];
            let input_px = row_pixels[col];

            let mut dither_level = self.base_level;
            if let Some(&l) = dither_map.get(col) {
                dither_level *= f32::from(l);
            }

            let spx = get_dithered_pixel(dither_level, self.max_error, &thiserr[1], &input_px);
            let guessed_match = if self.guess_from_output {
                unsafe { output_pixels_row[col].assume_init() }
            } else {
                last_match
            };
            let (mut matched, dither_diff) = self.nearest.search(&spx, guessed_match);
            last_match = matched;
            let mut output_px = self.palette[last_match as usize];
            if let Some(bg_pixel) = bg_pixels.get(col) {
                // if the background makes better match *with* dithering, it's a definitive win
                let bg_for_dither_diff = spx.diff(bg_pixel);
                if bg_for_dither_diff <= dither_diff {
                    output_px = *bg_pixel;
                    matched = self.transparent_index;
                } else if undithered_bg_used > 1 {
                    // the undithered fallback can cause artifacts when too many undithered pixels accumulate a big dithering error
                    // so periodically ignore undithered fallback to prevent that
                    undithered_bg_used = 0;
                } else {
                    // if dithering is not applied, there's a high risk of creating artifacts (flat areas, error accumulating badly),
                    // OTOH poor dithering disturbs static backgrounds and creates oscilalting frames that break backgrounds
                    // back and forth in two differently bad ways
                    let max_diff = input_px.diff(bg_pixel);
                    let dithered_diff = input_px.diff(&output_px);
                    // if dithering is worse than natural difference between frames
                    // (this rule dithers moving areas, but does not dither static areas)
                    if dithered_diff > max_diff {
                        // then see if an undithered color is closer to the ideal
                        let guessed_px = self.palette[guessed_match as usize];
                        let undithered_diff = input_px.diff(&guessed_px); // If dithering error is crazy high, don't propagate it that much
                        if undithered_diff < max_diff {
                            undithered_bg_used += 1;
                            output_px = guessed_px;
                            matched = guessed_match;
                        }
                    }
                }
            }
            output_pixels_row[col].write(matched);
            let mut err = f_pixel(spx.0 - output_px.0);
            // This prevents weird green pixels popping out of the blue (or red or black! ;)
            if sum_of_squares(&err) > self.max_error {
                err.0 *= 0.75;
            }
            if scan_forward {
                thiserr[2].0 += err.0 * (7. / 16.);
                nexterr[0].0 += err.0 * (3. / 16.);
                nexterr[1].0 += err.0 * (5. / 16.);
                nexterr[2].0 = err.0 * (1. / 16.);
            } else {
                thiserr[0].0 += err.0 * (7. / 16.);
                nexterr[0].0 = err.0 * (1. / 16.);
                nexterr[1].0 += err.0 * (5. / 16.);
                nexterr[2].0 += err.0 * (3. / 16.);
            }
        }
    }
}

struct TempRows {
    px: TempRow,
    background: TempRow,
}

impl TempRows {
    fn new(width: usize) -> Result<Self, Error> {
        Ok(Self { px: TempRow::new(width)?, background: TempRow::new(width)? })
    }
}

/// What a channel of a dithered color may go beyond black and white by.
/// Allowing some overflow prevents undithered bands caused by clamping of all channels.
const MAX_OVERFLOW: f32 = 1.1;
const MAX_UNDERFLOW: f32 = -0.1;
/// Errors smaller than this aren't noticeable
const MIN_DITHER_ERROR: f32 = 2. / 256. / 256.;

/// How much of the error to add, if all of it would take a channel out of range
fn ratio_within_range(s: ARGBF, px: f_pixel) -> f32 {
    [(px.r, s.r), (px.g, s.g), (px.b, s.b)].into_iter().fold(1., |ratio: f32, (px, s)| {
        if px + s > MAX_OVERFLOW {
            ratio.min((MAX_OVERFLOW - px) / s)
        } else if px + s < MAX_UNDERFLOW {
            ratio.min((MAX_UNDERFLOW - px) / s)
        } else {
            ratio
        }
    })
}

/// The same as `tests::sum_of_squares`, to the last bit. Each pixel waits for the one before it, so dithering
/// takes as long as this and `get_dithered_pixel` do. Writing the color out in parts, to be read back whole for
/// the search, was a quarter of it.
#[inline(always)]
fn sum_of_squares(px: &f_pixel) -> f32 {
    use core::arch::aarch64::*;
    unsafe {
        let px = vld1q_f32((px as *const f_pixel).cast::<f32>());
        let squares = vmulq_f32(px, px);
        let b_r = vrev64q_f32(vuzp2q_f32(px, px));
        let sums = vfmaq_f32(vuzp1q_f32(squares, squares), b_r, b_r);
        vaddv_f32(vget_low_f32(sums))
    }
}

/// The same as `tests::get_dithered_pixel`, to the last bit
#[inline(always)]
fn get_dithered_pixel(dither_level: f32, max_dither_error: f32, thiserr: &f_pixel, px: &f_pixel) -> f_pixel {
    use core::arch::aarch64::*;
    unsafe {
        let mut s = f_pixel::default();
        let s_lanes = vmulq_n_f32(vld1q_f32((thiserr as *const f_pixel).cast::<f32>()), dither_level);
        vst1q_f32((&mut s as *mut f_pixel).cast::<f32>(), s_lanes);
        let dither_error = sum_of_squares(&s);
        if dither_error < MIN_DITHER_ERROR {
            return *px;
        }
        let px_lanes = vld1q_f32((px as *const f_pixel).cast::<f32>());
        let sum = vaddq_f32(px_lanes, s_lanes);
        let out_of_range = vorrq_u32(vcgtq_f32(sum, vdupq_n_f32(MAX_OVERFLOW)), vcltq_f32(sum, vdupq_n_f32(MAX_UNDERFLOW)));
        let mut ratio = if vmaxvq_u32(out_of_range) != 0 { ratio_within_range(s.0, *px) } else { 1. };
        if dither_error > max_dither_error {
            ratio *= 0.8;
        }
        let alpha = vminq_f32(vmaxq_f32(sum, vdupq_n_f32(0.)), vdupq_n_f32(1.));
        let dithered = vcopyq_laneq_f32::<0, 0>(vfmaq_n_f32(px_lanes, s_lanes, ratio), alpha);
        let mut result = f_pixel::default();
        vst1q_f32((&mut result as *mut f_pixel).cast::<f32>(), dithered);
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sum_of_squares(px: &f_pixel) -> f32 {
        px.r.mul_add(px.r, px.g * px.g) + px.b.mul_add(px.b, px.a * px.a)
    }

    fn get_dithered_pixel(dither_level: f32, max_dither_error: f32, thiserr: &f_pixel, px: &f_pixel) -> f_pixel {
        let s = thiserr.0 * dither_level;
        // This prevents gaudy green pixels popping out of the blue (or red or black! ;)
        let dither_error = sum_of_squares(&f_pixel(s));
        if dither_error < MIN_DITHER_ERROR {
            // don't dither areas that don't have noticeable error — makes file smaller
            return *px;
        }
        let mut ratio = ratio_within_range(s, *px);
        if dither_error > max_dither_error {
            ratio *= 0.8;
        }
        f_pixel(ARGBF {
            a: (px.a + s.a).clamp(0., 1.),
            r: s.r.mul_add(ratio, px.r),
            g: s.g.mul_add(ratio, px.g),
            b: s.b.mul_add(ratio, px.b),
        })
    }

    #[test]
    fn neon_gives_the_same_bits() {
        let bits = |px: f_pixel| [px.a, px.r, px.g, px.b].map(f32::to_bits);
        for i in 0..100_000u32 {
            let random = |n: u32| f32::from((i * 8 + n).wrapping_mul(0x9E37_79B9).rotate_left(11).wrapping_mul(0x85EB_CA6B) as u16) / 65535.;
            let px = f_pixel(ARGBF { a: random(0), r: random(1), g: random(2), b: random(3) });
            let around_zero = ARGBF { a: random(4) - 0.5, r: random(5) - 0.5, g: random(6) - 0.5, b: random(7) - 0.5 };
            // from too small to matter to large enough to go out of range
            let error = f_pixel(around_zero * [0.005, 0.1, 2.][i as usize % 3]);

            assert_eq!(super::sum_of_squares(&error).to_bits(), sum_of_squares(&error).to_bits(), "{error:?}");
            assert_eq!(bits(super::get_dithered_pixel(0.9, 0.1, &error, &px)), bits(get_dithered_pixel(0.9, 0.1, &error, &px)), "{px:?}, {error:?}");
        }
    }
}
