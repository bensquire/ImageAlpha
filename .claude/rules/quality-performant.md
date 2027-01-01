---
title: Fast Where It Counts, and Measured
impact: HIGH
impactDescription: Scrubbing a slider asks for a new quantization on every change; on a 12 MP photo each takes 150 ms or more
tags: [quality, performance, concurrency, encoding, allocation]
paths: ["*.swift", "Views/**/*.swift"]
---

## Fast Where It Counts, and Measured

**Impact: HIGH**

The cost is in a few places, and they are written for the machine:

- **Quantization.** libimagequant took about 400 ms on a 12 MP photo, and our
  changed copy takes 170: see `imagequant/README.md`. It keeps the colours it has
  counted, so `Quantizer` holds on to the image until 10 s after the last
  change. With the encoding, a first result takes 199 ms and later ones 155,
  where both took 455; at speed 1 with dithering, 431 and 381, where both took
  1,356. A speed-up must give the same palette and pixels as before, and
  `imagequant/tests/same_result.rs` checks that.
  A parameter change waits 50 ms for the slider to settle, libimagequant asks
  `Quantizer` as it works whether to go on, so a superseded request stops in
  about 30 ms (it used to run on for up to 1.5 s, with the next one waiting),
  identical options are skipped, and the last two results are kept so switching
  modes restores one without quantizing again.
- **Previews.** A result takes too long to follow a slider: in a 2 s drag of
  Quality the app used to show none. `PreviewRenderer` starts at once, without
  the 50 ms wait, on a palette from 40,000 pixels and the GPU's match for every
  pixel. On an 8 MP photo that showed over 80 pictures in the same drag, and
  the first one 76 ms after a single change rather than 394. It costs 3.4 s of
  processor time in that drag rather than 1.2, and about 100 MB at the peak.
  Previews don't queue: the next is of the newest parameters. The result
  replaces the preview, and only the result is saved, copied or dragged out.
- **Encoding.** On the same image the encoder was the slowest phase, 990 ms,
  until `packScanlines` stopped appending byte by byte (410 ms to 2 ms). It is
  now bound by deflate, which runs in 512 KB pieces across the cores. It was the
  system's libz; libdeflate takes 23 ms for a result as it arrives where libz
  took 49, and makes saved files 1 to 9 % smaller. That costs saves time: 224 ms
  on a 12 MP photo rather than 161, and 670 ms on a 12 MP gradient, the slowest
  found, rather than 14. So it runs off the main actor, 400 ms after the result
  settles, and a save asks for it directly through `finalPNGData()`.
- **The canvas.** Layer-hosting, with the background as a layer, so panning
  moves layers rather than redrawing. Results and previews are `IOSurface`s,
  which a layer shows as they are. As a `CGImage`, a 12 MP result held the main
  thread for 42 ms while its colours were converted, where it's now 8; the
  background thumbnails show the same surface, since any one of them asking for
  a `CGImage` brings all of that back.

Everything else is written for the reader. Which is which is decided by
measuring — on a large image, before and after, with the figures in the commit
and in the comment on the fast path.

**Incorrect (the work on every slider tick, and nothing can stop it):**

```swift
var numberOfColors = 256 { didSet { Task { await quantizer.quantize(cgImage: image, options: options) } } }
```

**Correct (debounced, cancellable, skipped when nothing changed):**

```swift
parameterTask?.cancel()
parameterTask = Task { [weak self] in
    try? await Task.sleep(for: .milliseconds(50))
    guard let self, !Task.isCancelled else { return }
    self.requestQuantization()   // returns at once if the options produced the current result
}
```
