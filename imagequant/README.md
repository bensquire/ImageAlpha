# libimagequant, ImageAlpha's copy

From [libimagequant](https://github.com/ImageOptim/libimagequant) at commit
`9388d26` (21 June 2026), by Kornel Lesiński and others, under the GPL v3 or
later in `COPYRIGHT`.

**This is a modified version**, changed for ImageAlpha from 1 January 2027 on.
Please don't report its problems to libimagequant.

Left out: the examples, benchmarks, C test, and the build files and bindings for
other languages. `Cargo.lock` is ours, since upstream ignores its own.

## What's changed

It makes the same palettes and the same pixels, in about half the time. The
exception is where the original's own result varies: dithering at speeds 2 to 10
warms up each part of the image with a guess from memory it hasn't set, and the
guess decides between two palette entries that are exactly as close to a colour.
Here it's always zero.

- **Finding the nearest palette entry** (`grid.rs`, new). The colour space is
  cut into cells, each with a list of the few entries that can be nearest to a
  colour in it. The tree in `nearest.rs` is still used when there are fewer than
  100,000 colours to look up, and when two entries are exactly as close.
- **Median cut** (`mediancut.rs`). Boxes that are likely to be split get split
  ahead of their turn, one on each core. A split that turns out not to be wanted
  is undone.
- **Dithering at speed 1** (`dither.rs`, out of `remap.rs`). It used one core,
  because dithering in parts leaves seams. Now each core does a part, and redoes
  the start of it until it agrees exactly with the part above.
- **Counting colours, edge maps and blur** (`hist.rs`, `image.rs`, `blur.rs`)
  use all cores.
- **An image can be quantized again** and its counted colours and edge maps are
  kept for it, so only the first palette pays for them. The maps used to be
  written over the user's own importance map.
- **The image isn't copied as floats** (`rows.rs`), which took 192 MB at 12 MP.
  Rows are converted as they're needed.
- **Sums are added up in the same order** whatever the number of cores, so the
  result doesn't depend on which core finishes first. Dithering at speeds 2 to
  10 still splits the image by the number of cores.
- **Removed**: the options to build without threads, without `std`, or for
  palettes over 256 colours, and the SSE code. ImageAlpha is for Apple silicon.

`tests/same_result.rs` and the tests in those files hold it to this.
