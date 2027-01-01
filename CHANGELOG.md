# Changelog

## v0.3.0

- Moving a slider shows a rough preview straight away, and the real result
  replaces it when it's ready. Only the real one is saved, copied or dragged
  out, and the status bar gives no size until it's in
- Results come in less than half the time. On a 12-megapixel photo the first
  takes about 0.2 seconds instead of 0.46, and each one after that 0.16.
  Dithered at the best quality setting, it's 0.4 seconds instead of 1.4. The
  results themselves are the same as before
- Saved files are 1 to 9% smaller. Compressing one can take longer, up to 0.7
  seconds on the slowest image tried, but that's done in the background once
  you stop changing settings
- The app stays responsive as a large image's result appears. A 12-megapixel
  one holds it up for 8 milliseconds instead of 42

## v0.2.0

- Faster on large images. On a 12-megapixel image a new preview takes about
  0.26 seconds instead of 0.62, and compressing the file for a save 0.5
  seconds instead of 4. Moving a slider no longer waits for the previous
  setting to finish
- Saving straight after changing a setting writes that setting's result; it
  could write the one before it
- Quitting waits for a save to finish. Quitting just after Overwrite could
  leave the original file in place
- 24-bit mode shows the original image, where it could keep showing the last
  reduced one, and choosing it after an overwrite brings the original back
- Overwriting an image again after ImageOptim has optimized it asks once, not
  twice
- Cancelling the Save panel also cancels a change to its "Optimize with
  ImageOptim" box
- Saved images keep their resolution (DPI), so Retina screenshots open at the
  right size
- Dropping an image no longer closes an unsaved one dragged in earlier from
  Photos, Mail or a browser. Several dragged in together all open, and each
  keeps its name
- New windows open beside the last one, not exactly on top of it
- Zooming keeps the middle of the view in place, pinching works evenly on
  images shown smaller than full size, and resizing the window can't leave
  the image out of reach
- Holding the middle mouse button shows the original without turning Compare
  off, and both sides of Compare are drawn equally sharp
- Tools → Quality shows the current setting when the app opens. "Automatic"
  is gone from Tools → Dithering; it did the same as No Dithering
- The status bar shows how many colours the result really has, and counts the
  original's more accurately where it is partly transparent

## v0.1.0

- Saving from the close or quit sheet now asks before overwriting the
  original, as File → Save does; Cancel keeps the window open or stops the
  quit
- Overwrite now goes through the standard save, which warns if another app
  has changed the file
- Dropped files open as documents of their own, and only PNGs are accepted,
  so a dropped JPEG can no longer be overwritten with PNG data. Dropping onto
  the empty starting window still replaces it
- Images dragged from Photos, Mail or a browser can be dropped onto the
  canvas; they open as untitled documents
- Dragging the image out names the file after the original
  (`dice-quantized.png`), never replaces an existing file, and no longer
  reports success without writing anything
- Scrolling pans the image; pinch, ⌘-scroll or ⌥-scroll zooms. Zoom In no
  longer jumps from a fitted view straight to 4×
- Nearly transparent pixels keep their colour when quantized, and colours
  are read and previewed in sRGB
- A file that isn't a valid image now shows an error instead of opening an
  empty window, and a failed load keeps the current image
- The canvas re-fits when the window is resized, and the checkerboard
  follows each window's light or dark appearance
- Help → ImageAlpha Help opens the project page; added File → New and
  Window → Bring All to Front, and removed a duplicate Open Recent
- VoiceOver labels for the colour slider and stepper; the background
  swatches are now buttons that VoiceOver and the keyboard can reach
- The status bar formats numbers for your locale

## v0.0.12

- Saved PNGs are now compressed with zlib at maximum effort (system libz,
  level 9): typically 2–7% smaller on large images, and smaller than
  pngquant's own output in our measurements
- Interactive previews keep the fast encoder, then a background re-encode
  upgrades the result moments after you stop adjusting — the status bar size
  ticks down when it lands; the shown size is always an upper bound on what
  gets saved
- Saving always produces the maximum-effort encode, computed on demand — no
  waiting on background timers
- Replaced the hand-rolled Adler-32/CRC-32 implementations with libz's

## v0.0.11

- Added Quality mode: pick a 0–100% quality target and the fewest colors that
  reach it are chosen automatically, instead of fixing the palette size
- The status bar now shows libimagequant's measured quality for every result
- Fixed the Compare split showing the previously loaded image on one side
  after dropping a new image while Compare was active
- Toggling between Colors and Quality modes with unchanged settings restores
  the cached result instantly instead of re-quantizing
- Dragging the Compare divider no longer re-converts the image on every
  mouse move
- New screenshot showing the Quality mode UI; added `samples/dice.png` as an
  alpha-heavy manual test image
- Internal cleanups: quantizer options centralized in one place, result state
  consolidated, sidebar layout and test fixtures deduplicated

## v0.0.10

- Quantized PNGs are now written as true 8-bit indexed PNGs (PLTE/tRNS, with
  1/2/4-bit packing for small palettes) instead of 32-bit RGBA — dramatically
  smaller files, which is the point of the app
- Removed the "IE6-friendly alpha" option: it has been a silent no-op since
  the Rust libimagequant port (`liq_set_min_opacity` is a deprecated stub)
- Semi-transparent pixels no longer lose precision before quantization
  (vImage unpremultiply with correct rounding replaces integer math)
- Fixed a race where loading a second image while the first was still being
  analyzed could show the wrong "Original: N colors" count
- Copy (Cmd+C) now puts a single pasteboard item with PNG and TIFF
  representations on the clipboard, so paste targets get the quantized image
- Scroll-wheel zoom now accumulates trackpad deltas instead of doubling the
  zoom on every event
- Documents now track unsaved changes (edited dot, save prompt on close), and
  the status bar refreshes after overwriting the original file
- Drag-and-drop only accepts image files, and dropping multiple images opens
  each in its own window
- Fractional zoom levels display with one decimal (e.g. "1.5×") instead of
  truncating
- Centralized preferences handling; removed debug logging; spelling
  consistency ("colors")
- PNG encoding is ~2× faster on large images (was the slowest pipeline
  phase; now bound by deflate)
- Scrubbing the colors slider no longer runs every superseded quantization
  to completion — stale requests are skipped immediately
- libimagequant is built with thin LTO

## v0.0.9

- Fixed drag-and-drop onto the canvas being broken in v0.0.8: a duplicate object ID
  in the Xcode project caused `ImageCanvasNSView+DragDrop.swift` to be silently
  excluded from the build, so the app never accepted dropped files

## v0.0.8

- Added "Optimize with ImageOptim" checkbox in the Save panel
- After saving, the file is automatically opened in ImageOptim for further optimization
- Preference is persisted and also used for the Overwrite save path
- Feature is hidden entirely when ImageOptim is not installed

## v0.0.7

- Added Copy (Cmd+C) to copy the quantized image to the clipboard
- Added drag-out support: drag the quantized image from the canvas to Finder or other apps
- Added side-by-side split comparison view with draggable divider
- Added `LSHandlerRank` so ImageAlpha appears in Finder's "Open With" menu for PNGs

## v0.0.6

- Checkerboard transparency pattern now adapts to dark mode (dark gray tones instead of bright white)
- Both sidebar thumbnails and main canvas checkerboard respond to appearance changes
- Removed static `photoshop.png` texture in favor of dynamically generated checkerboard
- Fixed bug where dragging a non-image file onto the canvas would incorrectly update the window title

## v0.0.5

- Added 38 unit tests using Swift Testing framework
- Added SwiftLint with project-specific configuration
- Improved code quality: descriptive variable names, reduced duplication, extracted testable functions
- Added `make lint` and `make test` targets
- Added lint and test steps to CI pipeline

## v0.0.4

- Added code signing and notarization support for release builds

## v0.0.3

- Added credits for original author (Kornel Lesiński) in About dialog

## v0.0.2

- Switched distribution from ZIP to DMG with drag-to-Applications installer

## v0.0.1

- Rewritten in Swift (replacing the original Python/PyObjC implementation)
- Modernized for macOS 15+
- Removed Sparkle auto-updater
- Updated to latest pngquant/libimagequant

This release is based on a fork of [ImageAlpha](https://github.com/pornel/ImageAlpha) by Kornel Lesiński.
