---
title: Small, Because the System Does the Rest
impact: MEDIUM
impactDescription: The app is 1.2 MB with libimagequant linked in; growth is a signal the wrong path was taken
tags: [native, macos, bundle, dependencies, size]
paths: ["ImageAlpha.xcodeproj/**", "*.xcconfig", "Makefile", "textures/**", "imagequant/**/Cargo.toml"]
---

## Small, Because the System Does the Rest

**Impact: MEDIUM**

The Release `ImageAlpha.app` is about 1.2 MB (1 January 2027, `make
release`): an 889 KB arm64 executable with libimagequant and libdeflate's
compressor linked in statically, 276 KB of textures, a 76 KB icon, and no
`Frameworks` folder. There are no Swift package dependencies; vImage, ImageIO
and Metal are the system's. `release.xcconfig` builds for size (`-Osize`,
dead-code stripping, stripped symbols, and no coverage counters, which Xcode
otherwise adds to every build: 130 KB of them), and `imagequant/Cargo.toml` builds libimagequant with thin LTO and
one codegen unit.

That size is a consequence of using the system's features and a check on
them. A feature that arrives with a package, a bundled image library, or a
second copy of something macOS provides is a sign the wrong path was taken.
Check after a change that could grow it:

```sh
make release
du -sh "$(make -s app-path-Release)"
```

Growth needs a reason, stated in the commit with the before and after.

**Incorrect:**

```
Add the libpng package to write indexed PNGs   # IndexedPNGEncoder does it in about 250 lines
```

**Correct:**

```swift
import Accelerate   // already on every Mac
```
