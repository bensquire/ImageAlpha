# libdeflate, the compressor only

From [libdeflate](https://github.com/ebiggers/libdeflate) v1.27, under the MIT
licence in `COPYING`. The decompressor, checksums, gzip and zlib wrappers, and
the code for other processors are left out.

One thing is added, marked `ImageAlpha:` where it is:
`libdeflate_deflate_compress_piece()`. libdeflate compresses a whole stream in
one call, on one core. This leaves the stream open, so `IndexedPNGEncoder` can
give each core a piece and join them.

To update, copy the same files over from a release and add that back:
`git diff` against the commit that last did so shows it.
