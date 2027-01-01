use crate::attr::{Attributes, CountingOptions};
use crate::blur::{liq_blur, liq_max3, liq_min3, ROWS_PER_TASK};
use crate::error::*;
use crate::hist::Histogram;
use crate::pal::{f_pixel, PalF, PalIndexRemap, MAX_COLORS, RGBA};
use crate::rows::{DynamicRows, PixelsSource, TempRow};
use crate::seacow::{RowBitmap, SeaCow};
use crate::PushInCapacity;
use rgb::prelude::*;
use core::mem::{self, MaybeUninit};
use rayon::prelude::*;


/// Images larger than this get no contrast maps
const MAX_CONTRAST_MAP_PIXELS: usize = (1 << 26) / 3;

/// Describes image dimensions and pixels for the library
///
/// Create one using [`Attributes::new_image()`].
///
/// All images are internally in the RGBA format.
#[derive(Clone)]
pub struct Image<'pixels> {
    pub(crate) px: DynamicRows<'pixels, 'pixels>,
    pub(crate) importance_map: Option<Box<[u8]>>,
    pub(crate) edges: Option<Box<[u8]>>,
    pub(crate) dither_map: Option<Box<[u8]>>,
    pub(crate) background: Option<Box<Image<'pixels>>>,
    pub(crate) fixed_colors: Vec<RGBA>,
    /// The colors counted by the last `quantize()`. They don't depend on the number of colors
    /// or the quality asked for, so trying others can start from here.
    pub(crate) counted: Option<(CountingOptions, Histogram)>,
    /// `importance_map` and `edges` are from `contrast_maps()`, not the user
    has_contrast_maps: bool,
}

impl<'pixels> Image<'pixels> {
    /// Makes an image from RGBA pixels.
    ///
    /// See the [`rgb`] and [`bytemuck`](https://lib.rs/bytemuck) crates for making `[RGBA]` slices from `[u8]` slices.
    ///
    /// The `pixels` argument can be `Vec<RGBA>`, or `Box<[RGBA]>` or `&[RGBA]`.
    ///
    /// If you want to supply RGB or ARGB pixels, convert them to RGBA first, or use [`Image::new_fn`] to supply your own pixel-swapping function.
    ///
    /// Use `0.` for gamma if the image is sRGB (most images are).
    #[inline(always)]
    pub fn new<VecRGBA>(attr: &Attributes, pixels: VecRGBA, width: usize, height: usize, gamma: f64) -> Result<Self, Error> where VecRGBA: Into<Box<[RGBA]>> {
        Self::new_stride(attr, pixels, width, height, width, gamma)
    }

    /// Describe dimensions of a slice of RGBA pixels.
    ///
    /// Same as [`Image::new`], except it doesn't copy the pixels, but holds a temporary reference instead.
    ///
    /// If you want to supply RGB or ARGB pixels, use [`Image::new_fn`] to supply your own pixel-swapping function.
    ///
    /// See the [`rgb`] and [`bytemuck`](https://lib.rs/bytemuck) crates for making `[RGBA]` slices from `[u8]` slices.
    ///
    /// Use `0.` for gamma if the image is sRGB (most images are).
    #[inline(always)]
    pub fn new_borrowed(attr: &Attributes, pixels: &'pixels [RGBA], width: usize, height: usize, gamma: f64) -> Result<Self, Error> {
        Self::new_stride_borrowed(attr, pixels, width, height, width, gamma)
    }

    /// Generate rows on demand using a callback function.
    ///
    /// The callback function should be cheap (e.g. just byte-swap pixels). The parameters are: line of RGBA pixels (slice's len is equal to image width), and row number (0-indexed).
    /// The callback will be called multiple times per row. May be called from multiple threads at once.
    ///
    /// Use `0.` for gamma if the image is sRGB (most images are).
    ///
    /// ## Safety
    ///
    /// This function is marked as unsafe, because the callback function MUST initialize the entire row (call `write` on every `MaybeUninit` pixel).
    ///
    pub unsafe fn new_fn<F: 'pixels + Fn(&mut [MaybeUninit<RGBA>], usize) + Send + Sync>(attr: &Attributes, convert_row_fn: F, width: usize, height: usize, gamma: f64) -> Result<Self, Error> {
        let width = width.try_into().map_err(|_| ValueOutOfRange)?;
        let height = height.try_into().map_err(|_| ValueOutOfRange)?;
        Image::new_internal(attr, PixelsSource::Callback(Box::new(convert_row_fn)), width, height, gamma)
    }

    pub(crate) fn new_internal(
        attr: &Attributes,
        pixels: PixelsSource<'pixels, 'pixels>,
        width: u32,
        height: u32,
        gamma: f64,
    ) -> Result<Self, Error> {
        if !Self::check_image_size(width, height) {
            return Err(ValueOutOfRange);
        }

        if !(0. ..=1.).contains(&gamma) {
            attr.verbose_print("  error: gamma must be >= 0 and <= 1 (try 1/gamma instead)");
            return Err(ValueOutOfRange);
        }
        Ok(Image {
            px: DynamicRows::new(
                width,
                height,
                pixels,
                if gamma > 0. { gamma } else { 0.45455 },
            ),
            importance_map: None,
            edges: None,
            dither_map: None,
            background: None,
            fixed_colors: Vec::new(),
            counted: None,
            has_contrast_maps: false,
        })
    }

    fn check_image_size(width: u32, height: u32) -> bool {
        if width == 0 || height == 0 {
            return false;
        }
        if width.max(height) as usize > i32::MAX as usize ||
            width as usize > isize::MAX as usize / mem::size_of::<f_pixel>() / height as usize {
            return false;
        }
        true
    }

    pub(crate) fn update_dither_map(&mut self, remapped_image: &RowBitmap<'_, PalIndexRemap>, palette: &PalF, uses_background: bool) -> Result<(), Error> {
        if self.edges.is_none() {
            self.contrast_maps()?;
        }
        let Some(edges) = self.edges.as_ref() else { return Ok(()) };
        // the edges are kept for the next palette
        let mut dither_map = edges.clone();
        let colors = palette.as_slice();

        let width = self.width();
        let height = self.height();
        dither_map.par_chunks_exact_mut(width).with_min_len(ROWS_PER_TASK).enumerate().for_each(|(y, edges)| {
            let this_row = remapped_image.row(y);
            let prev_row = y.checked_sub(1).map(|y| remapped_image.row(y));
            let next_row = (y + 1 < height).then(|| remapped_image.row(y + 1));
            let mut lastpixel = this_row[0];
            let mut lastcol = 0;
            for (col, px) in this_row.iter().copied().enumerate().skip(1) {
                if uses_background && colors[px as usize].is_fully_transparent() {
                    // Transparency may or may not create an edge. When there's an explicit background set, assume no edge.
                    continue;
                }
                if px != lastpixel || col == width - 1 {
                    let same = |row: Option<&[PalIndexRemap]>| row.map_or(0, |row| row[lastcol..col].iter().filter(|&&px| px == lastpixel).count());
                    let neighbor_count = 10 * (col - lastcol) + 15 * (same(prev_row) + same(next_row));
                    for edge in &mut edges[lastcol..=col] {
                        *edge = (f32::from(u16::from(*edge) + 128)
                            * (255. / (255 + 128) as f32)
                            * (1. - 20. / (20 + neighbor_count) as f32))
                            as u8;
                    }
                    lastcol = col + 1;
                    lastpixel = px;
                }
            }
        });
        self.dither_map = Some(dither_map);
        Ok(())
    }

    /// Counts the image's colors, or finds them counted already by an earlier call with the same options.
    /// Put them back with `keep_counted`.
    pub(crate) fn take_counted(&mut self, attr: &Attributes) -> Result<Histogram, Error> {
        let options = attr.counting_options();
        match self.counted.take() {
            Some((counted_with, histogram)) if counted_with == options => return Ok(histogram),
            Some(_) if self.has_contrast_maps => {
                self.importance_map = None;
                self.edges = None;
                self.has_contrast_maps = false;
            },
            _ => {},
        }
        let mut histogram = Histogram::new(attr);
        histogram.add_image(attr, self)?;
        Ok(histogram)
    }

    pub(crate) fn keep_counted(&mut self, attr: &Attributes, histogram: Histogram) {
        // Making a palette puts fixed colors in with the counted ones, which can change their order.
        if self.fixed_colors.is_empty() {
            self.counted = Some((attr.counting_options(), histogram));
        }
    }

    /// Set which pixels are more important (and more likely to get a palette entry)
    ///
    /// The map must be `width`×`height` pixels large. Higher numbers = more important.
    pub fn set_importance_map(&mut self, map: impl Into<Box<[u8]>>) -> Result<(), Error> {
        let map = map.into();
        if map.len() != self.width() * self.height() {
            return Err(BufferTooSmall);
        }
        self.importance_map = Some(map);
        self.has_contrast_maps = false;
        self.counted = None;
        Ok(())
    }

    /// Remap pixels assuming they will be displayed on this background. This is designed for GIF's "keep" mode.
    ///
    /// Pixels that match the background color will be made transparent if there's a fully transparent color available in the palette.
    ///
    /// The background image's pixels must outlive this image.
    pub fn set_background(&mut self, background: Self) -> Result<(), Error> {
        if background.background.is_some() {
            return Err(Unsupported);
        }
        if self.px.width != background.px.width || self.px.height != background.px.height {
            return Err(BufferTooSmall);
        }
        self.background = Some(Box::new(background));
        Ok(())
    }

    /// Reserves a color in the output palette created from this image. It behaves as if the given color was used in the image and was very important.
    ///
    /// The RGB values are assumed to have the same gamma as the image.
    ///
    /// It must be called before the image is quantized.
    ///
    /// Returns error if more than 256 colors are added. If image is quantized to fewer colors than the number of fixed colors added, then excess fixed colors will be ignored.
    pub fn add_fixed_color(&mut self, color: RGBA) -> Result<(), Error> {
        if self.fixed_colors.len() >= MAX_COLORS { return Err(Unsupported); }
        self.fixed_colors.try_reserve(1)?;
        self.fixed_colors.push_in_cap(color);
        self.counted = None;
        Ok(())
    }

    /// Width of the image in pixels
    #[must_use]
    #[inline(always)]
    pub const fn width(&self) -> usize {
        self.px.width as _
    }

    /// Height of the image in pixels
    #[must_use]
    #[inline(always)]
    pub const fn height(&self) -> usize {
        self.px.height as _
    }

    #[inline(always)]
    pub(crate) fn gamma(&self) -> Option<f64> {
        if self.px.gamma > 0. { Some(self.px.gamma) } else { None }
    }

    /// Builds two maps:
    ///    `importance_map` - approximation of areas with high-frequency noise, except straight edges. 1=flat, 0=noisy.
    ///    edges - noise map including all edges
    pub(crate) fn contrast_maps(&mut self) -> Result<(), Error> {
        let width = self.width();
        let height = self.height();
        if width < 4 || height < 4 || width * height > MAX_CONTRAST_MAP_PIXELS {
            return Ok(()); // shrug
        }
        let mut noise_map = try_zero_vec(width * height)?.into_boxed_slice();
        let mut edges_map = try_zero_vec(width * height)?.into_boxed_slice();
        let (noise, edges) = (&mut noise_map[..], &mut edges_map[..]);

        let px = &self.px;
        noise.par_chunks_mut(width * ROWS_PER_TASK).zip(edges.par_chunks_mut(width * ROWS_PER_TASK)).enumerate().try_for_each(|(task, (noise, edges))| {
            let first_row = task * ROWS_PER_TASK;
            let (mut above, mut here, mut below) = (TempRow::new(width)?, TempRow::new(width)?, TempRow::new(width)?);
            px.row_f(&mut here, first_row.saturating_sub(1));
            px.row_f(&mut below, first_row);
            for (i, (noise_row, edges_row)) in noise.chunks_exact_mut(width).zip(edges.chunks_exact_mut(width)).enumerate() {
                mem::swap(&mut above, &mut here);
                mem::swap(&mut here, &mut below);
                let next_row = px.row_f(&mut below, (first_row + i + 1).min(height - 1));
                contrast_of_row(above.converted(), here.converted(), next_row, noise_row, edges_row);
            }
            Ok::<_, Error>(())
        })?;
        // noise areas are shrunk and then expanded to remove thin edges from the map
        let mut tmp = try_zero_vec(width * height)?;
        liq_max3(noise, &mut tmp, width, height);
        liq_max3(&tmp, noise, width, height);
        liq_blur::<3>(noise, &mut tmp, width, height);
        liq_max3(noise, &mut tmp, width, height);
        liq_min3(&tmp, noise, width, height);
        liq_min3(noise, &mut tmp, width, height);
        liq_min3(&tmp, noise, width, height);
        liq_min3(edges, &mut tmp, width, height);
        liq_max3(&tmp, edges, width, height);
        edges.par_chunks_mut(width * ROWS_PER_TASK).zip(noise.par_chunks(width * ROWS_PER_TASK)).for_each(|(edges, noise)| {
            for (edge, &noise) in edges.iter_mut().zip(noise) {
                *edge = noise.min(*edge);
            }
        });

        self.edges = Some(edges_map);
        if self.importance_map.is_none() {
            self.importance_map = Some(noise_map);
            self.has_contrast_maps = true;
        }
        Ok(())
    }

    /// Stride is in pixels. Allows defining regions of larger images or images with padding without copying. The stride is in pixels.
    ///
    /// Otherwise the same as [`Image::new_borrowed`].
    #[inline(always)]
    pub fn new_stride_borrowed(attr: &Attributes, pixels: &'pixels [RGBA], width: usize, height: usize, stride: usize, gamma: f64) -> Result<Self, Error> {
        Self::new_stride_internal(attr, SeaCow::borrowed(pixels), width, height, stride, gamma)
    }

    /// Create new image by copying `pixels` to an internal buffer, so that it makes a self-contained type.
    ///
    /// The `pixels` argument can be `Vec<RGBA>`, or `Box<[RGBA]>` or `&[RGBA]`.
    ///
    /// Otherwise the same as [`Image::new_stride_borrowed`].
    #[inline]
    pub fn new_stride<VecRGBA>(attr: &Attributes, pixels: VecRGBA, width: usize, height: usize, stride: usize, gamma: f64) -> Result<Image<'static>, Error> where VecRGBA: Into<Box<[RGBA]>> {
        Self::new_stride_internal(attr, SeaCow::boxed(pixels.into()), width, height, stride, gamma)
    }

    fn new_stride_internal<'a>(attr: &Attributes, pixels: SeaCow<'a, RGBA>, width: usize, height: usize, stride: usize, gamma: f64) -> Result<Image<'a>, Error> {
        let width = width.try_into().map_err(|_| ValueOutOfRange)?;
        let height = height.try_into().map_err(|_| ValueOutOfRange)?;
        let stride = stride.try_into().map_err(|_| ValueOutOfRange)?;

        let pixels_len = pixels.as_slice().len();
        let pixels_rows = match PixelsSource::for_pixels(pixels, width, height, stride) {
            Ok(p) => p,
            Err(e) => {
                attr.verbose_print(format!("Buffer length is {} bytes, which is not enough for {}×{}×4 RGBA bytes", pixels_len * 4, stride, height));
                return Err(e);
            },
        };
        Image::new_internal(attr, pixels_rows, width, height, gamma)
    }
}

/// Contrast is the difference between pixels neighbouring horizontally and vertically.
fn contrast_of_row(prev_row: &[f_pixel], curr_row: &[f_pixel], next_row: &[f_pixel], noise_row: &mut [u8], edges_row: &mut [u8]) {
    let last = curr_row.len() - 1;
    for (i, (noise, edges)) in noise_row.iter_mut().zip(edges_row).enumerate() {
        let curr = curr_row[i].0;
        let differs = |a: f_pixel, b: f_pixel| {
            let d = (a.0 + b.0 - curr * 2.).map(f32::abs); // noise is amplified
            d.a.max(d.r).max(d.g.max(d.b))
        };
        let horiz = differs(curr_row[i.saturating_sub(1)], curr_row[(i + 1).min(last)]);
        let vert = differs(prev_row[i], next_row[i]);
        let edge = horiz.max(vert);
        let mut z = (horiz - vert).abs().mul_add(-0.5, edge);
        z = 1. - z.max(horiz.min(vert));
        z *= z;
        z *= z;
        // 85 is about 1/3rd of weight (not 0, because noisy pixels still need to be included, just not as precisely).
        *noise = z.mul_add(176., 80.) as u8;
        *edges = ((1. - edge) * 256.) as u8;
    }
}

fn try_zero_vec(len: usize) -> Result<Vec<u8>, Error> {
    let mut vec = Vec::new();
    vec.try_reserve_exact(len)?;
    vec.resize(len, 0);
    Ok(vec)
}
