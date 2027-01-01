use crate::error::Error;
use crate::image::Image;
use crate::kmeans::Kmeans;
use crate::nearest::Nearest;
use crate::pal::{f_pixel, PalF, PalIndexRemap, Palette};
use crate::rows::{DynamicRows, TempRow};
use crate::seacow::{RowBitmap, RowBitmapMut};
use core::mem::MaybeUninit;
use rayon::prelude::*;


#[repr(u8)]
#[derive(Eq, PartialEq, Clone, Copy)]
pub enum DitherMapMode {
    None = 0,
    Enabled = 1,
    Always = 2,
}

#[derive(Clone)]
pub(crate) struct Remapped {
    pub(crate) int_palette: Palette,
    pub(crate) palette_error: Option<f64>,
}

/// Enough rows to be worth handing to another core. It's fixed, so that the sums, which depend
/// on the order of adding, don't depend on the number of cores.
const ROWS_PER_TASK: usize = 32;

#[inline(never)]
pub(crate) fn remap_to_palette<'x, 'b: 'x>(px: &DynamicRows, background: Option<&Image<'_>>, importance_map: Option<&[u8]>, output_pixels: &'x mut RowBitmapMut<'b, MaybeUninit<PalIndexRemap>>, palette: &mut PalF) -> Result<(f64, RowBitmap<'x, PalIndexRemap>), Error> {
    let width = px.width as usize;
    let n = Nearest::for_lookups(palette, width * px.height as usize)?;
    let colors = palette.as_slice();
    let palette_len = colors.len();
    if palette_len > PalIndexRemap::MAX as usize + 1 {
        return Err(Error::Unsupported);
    }

    let (background, transparent_index) = background.map(|background| {
        (Some(&background.px), n.search(&f_pixel::default(), 0).0 as PalIndexRemap)
    })
    .filter(|&(_, transparent_index)| colors[usize::from(transparent_index)].is_fully_transparent())
    .unwrap_or((None, 0));

    let (mut kmeans, remapping_error) = output_pixels.chunks(ROWS_PER_TASK).collect::<Vec<_>>().into_par_iter().enumerate().map(|(task, mut output_rows)| {
        let mut kmeans = Kmeans::new(palette_len)?;
        let (mut temp_row, mut temp_row_bg) = (TempRow::new(width)?, TempRow::new(width)?);
        let mut remapping_error = 0.;
        for (row, output_pixels_row) in output_rows.rows_mut().enumerate() {
            let row = task * ROWS_PER_TASK + row;
            let importance_map = importance_map.map_or(&[][..], |m| &m[row * width..][..width]);
            let row_pixels = px.row_f(&mut temp_row, row);
            let bg_pixels = background.map_or(&[][..], |bg| bg.row_f(&mut temp_row_bg, row));

            let mut last_match = 0;
            for (col, (inp, out)) in row_pixels.iter().zip(output_pixels_row).enumerate() {
                let (matched, diff) = n.search(inp, last_match as _);
                let matched = matched as PalIndexRemap;
                last_match = matched;
                if let Some(bg) = bg_pixels.get(col) {
                    let bg_diff = bg.diff(inp);
                    if bg_diff <= diff {
                        remapping_error += f64::from(bg_diff);
                        out.write(transparent_index);
                        continue;
                    }
                }
                remapping_error += f64::from(diff);
                out.write(matched);
                let importance = f32::from(importance_map.get(col).copied().unwrap_or(1));
                kmeans.update_color(*inp, importance, matched as _);
            }
        }
        Ok((kmeans, remapping_error))
    })
    .collect::<Result<Vec<_>, Error>>()?
    .into_iter().reduce(|(kmeans, error), (next_kmeans, next_error)| (kmeans.merge(next_kmeans), error + next_error))
    .ok_or(Error::ValueOutOfRange)?;

    if background.is_some() {
        kmeans.update_color(f_pixel::default(), 1., transparent_index as _);
    }
    kmeans.finalize(palette);

    let remapping_error = remapping_error / f64::from(px.width * px.height);
    Ok((remapping_error, unsafe { output_pixels.assume_init() }))
}

#[test]
fn send() {
    fn is_send<T: Send>() {}

    is_send::<RowBitmapMut<'_, MaybeUninit<u8>>>();
}

#[test]
fn background_to_nop() {
    use crate::RGBA;
    let pixels: Vec<_> = (0..200*200).map(|n| RGBA::new(n as u8, (n/17) as u8, (n/78) as u8, 255)).collect();

    let mut attr = crate::new();
    let mut img = attr.new_image_borrowed(&pixels, 200, 200, 0.).unwrap();
    let img2 = attr.new_image_borrowed(&pixels, 200, 200, 0.).unwrap();
    img.set_background(img2).unwrap();
    img.add_fixed_color(RGBA::new(0,0,0,0)).unwrap();
    attr.set_max_colors(3).unwrap();
    let mut res = attr.quantize(&mut img).unwrap();
    res.set_dithering_level(0.).unwrap();
    let (_, idx) = res.remapped(&mut img).unwrap();
    let first = idx[0];
    assert!(idx.iter().all(|&x| x == first));

    res.set_dithering_level(1.).unwrap();
    let (_, idx) = res.remapped(&mut img).unwrap();
    let first = idx[0];
    assert!(idx.iter().all(|&x| x == first));
}
