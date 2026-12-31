---
title: Every Run Gives the Same Answer
impact: HIGH
impactDescription: A flaky test is a test nobody trusts
tags: [testing, determinism, fixtures, preferences]
paths: ["ImageAlphaTests/**/*.swift"]
---

## Every Run Gives the Same Answer

**Impact: HIGH**

- **Fixtures are generated.** Images come from `makeTestCGImage` and the
  builders in each suite; pseudo-random pixels come from the shared
  seeded generator (`SeededNoise`, or `makeNoiseImage` for a whole image), not
  `Int.random`.
- **Files go in their own temporary directory** (`makeTemporaryDirectory`,
  `writeTemporaryFile`, `writeTestPNG`), so no test sees another's files or
  depends on the order tests run in.
- **Preferences are isolated.** `PreferencesTests` is `.serialized` and swaps
  `Preferences.defaults` for one fixed suite, emptied before and after. The
  test host is the app itself, so `DocumentModel` reads the real dithering and
  speed preferences when it is made: a test whose outcome depends on them sets
  them on the model.
- **No network.** Nothing in the app uses one, and no test should.
- **Waiting is for something.** An async result is awaited
  (`try await quantizer.quantize(…)`), not slept for. `DocumentModel`'s 50 ms
  debounce is awaited too, through its `parameterTask`. Those tests used to
  sleep 200 ms, four times it, and one still failed on CI, where the main
  thread was busy for seconds.

**Incorrect:**

```swift
let pixels = (0..<(64 * 64)).map { _ in UInt8.random(in: 0..<16) }
let url = FileManager.default.temporaryDirectory.appendingPathComponent("image.png")   // shared by every run
```

**Correct:**

```swift
var noise = SeededNoise()
let pixels = (0..<(width * height)).map { _ in UInt8(noise.next() % 16) }
let url = try writeTestPNG(named: "image.png")   // its own directory
```
