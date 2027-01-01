use rayon::prelude::*;

/// Enough rows to be worth handing to another core
pub(crate) const ROWS_PER_TASK: usize = 32;

/// Picks maximum of neighboring pixels (blur + lighten)
#[inline(never)]
pub(crate) fn liq_max3(src: &[u8], dst: &mut [u8], width: usize, height: usize) {
    liq_op3(src, dst, width, height, |a, b| a.max(b));
}

/// Picks minimum of neighboring pixels (blur + darken)
#[inline(never)]
pub(crate) fn liq_min3(src: &[u8], dst: &mut [u8], width: usize, height: usize) {
    liq_op3(src, dst, width, height, |a, b| a.min(b));
}

/// Combines each pixel with the four next to it, or with itself where there isn't one
fn liq_op3(src: &[u8], dst: &mut [u8], width: usize, height: usize, op: impl Fn(u8, u8) -> u8 + Sync) {
    debug_assert!(width > 1);
    let last = width - 1;
    dst[..width * height].par_chunks_mut(width).with_min_len(ROWS_PER_TASK).enumerate().for_each(|(y, dst)| {
        let row = &src[y * width..][..width];
        let above = &src[y.saturating_sub(1) * width..][..width];
        let below = &src[(y + 1).min(height - 1) * width..][..width];
        let pick = |left: u8, x: usize, right: u8| op(row[x], op(op(left, right), op(above[x], below[x])));

        dst[0] = pick(row[0], 0, row[1]);
        for ((dst, near), (&above, &below)) in dst[1..last].iter_mut().zip(row.windows(3)).zip(above[1..last].iter().zip(&below[1..last])) {
            *dst = op(near[1], op(op(near[0], near[2]), op(above, below)));
        }
        dst[last] = pick(row[last - 1], last, row[last]);
    });
}

/// Blurs the image in place, along rows and then along columns, overwriting tmp in the process.
///
/// Each pixel becomes the mean of 2×SIZE of them, from SIZE-1 before it to SIZE after,
/// with the edges repeated beyond the image.
pub(crate) fn liq_blur<const SIZE: usize>(src_dst: &mut [u8], tmp: &mut [u8], width: usize, height: usize) {
    if width.min(height) < 2 * SIZE + 1 {
        return;
    }
    tmp[..width * height].par_chunks_mut(width).with_min_len(ROWS_PER_TASK)
        .zip(src_dst.par_chunks(width))
        .for_each(|(dst, src)| blur_row::<SIZE>(src, dst));
    src_dst[..width * height].par_chunks_mut(width * ROWS_PER_TASK).enumerate()
        .for_each(|(task, dst)| blur_columns::<SIZE>(tmp, dst, task * ROWS_PER_TASK, width, height));
}

fn blur_row<const SIZE: usize>(src: &[u8], dst: &mut [u8]) {
    let last = src.len() - 1;
    let at = |x: usize| u16::from(src[x.min(last)]);
    // what the mean of the pixel before the first would be made of
    let mut sum = at(0) * SIZE as u16 + (0..SIZE).map(at).sum::<u16>();
    for (x, dst) in dst.iter_mut().enumerate() {
        sum = sum + at(x + SIZE) - at(x.saturating_sub(SIZE));
        *dst = (sum / (2 * SIZE as u16)) as u8;
    }
}

/// Blurs the rows from `top` that `dst` has room for. Going down the columns side by side
/// keeps to the order of memory, and adds 8 at once.
fn blur_columns<const SIZE: usize>(src: &[u8], dst: &mut [u8], top: usize, width: usize, height: usize) {
    let row = |y: usize| &src[y.min(height - 1) * width..][..width];
    let mut sums = vec![0u16; width];
    // what the mean of the row before the first would be made of
    for y in 0..2 * SIZE {
        for (sum, &px) in sums.iter_mut().zip(row((top + y).saturating_sub(SIZE))) {
            *sum += u16::from(px);
        }
    }
    for (y, dst) in dst.chunks_exact_mut(width).enumerate() {
        let y = top + y;
        for (((dst, sum), &enters), &leaves) in dst.iter_mut().zip(&mut sums).zip(row(y + SIZE)).zip(row(y.saturating_sub(SIZE))) {
            *sum = *sum + u16::from(enters) - u16::from(leaves);
            *dst = (*sum / (2 * SIZE as u16)) as u8;
        }
    }
}

#[test]
fn blur_is_the_mean_of_its_neighbours() {
    const SIZE: usize = 3;
    let (width, height) = (83, 70);
    let src: Vec<u8> = (0..width * height).map(|i| (i * i * 31 / 7 % 251) as u8).collect();

    let mut blurred = src.clone();
    liq_blur::<SIZE>(&mut blurred, &mut vec![0; width * height], width, height);

    let mean = |at: &dyn Fn(usize) -> u8, pos: usize, len: usize| {
        let sum: usize = (1..=2 * SIZE).map(|i| usize::from(at((pos + i).saturating_sub(SIZE).min(len - 1)))).sum();
        (sum / (2 * SIZE)) as u8
    };
    let rows: Vec<u8> = (0..width * height).map(|i| mean(&|x| src[i / width * width + x], i % width, width)).collect();
    let expected: Vec<u8> = (0..width * height).map(|i| mean(&|y| rows[y * width + i % width], i / width, height)).collect();
    assert_eq!(blurred, expected);
}

#[test]
fn max_and_min_see_the_pixel_and_its_four_neighbours() {
    let (width, height) = (37, 70);
    let src: Vec<u8> = (0..width * height).map(|i| (i * i * 31 / 7 % 251) as u8).collect();
    let near = |i: usize| {
        let (x, y) = (i % width, i / width);
        [(x, y), (x.saturating_sub(1), y), ((x + 1).min(width - 1), y), (x, y.saturating_sub(1)), (x, (y + 1).min(height - 1))]
            .map(|(x, y)| src[y * width + x])
    };

    let (mut max, mut min) = (vec![0; width * height], vec![0; width * height]);
    liq_max3(&src, &mut max, width, height);
    liq_min3(&src, &mut min, width, height);

    assert!((0..width * height).all(|i| max[i] == near(i).into_iter().max().unwrap()));
    assert!((0..width * height).all(|i| min[i] == near(i).into_iter().min().unwrap()));
}
