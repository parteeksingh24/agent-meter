# CZstd

Decode-only [Zstandard v1.6.0](https://github.com/meta/zstd/releases/tag/v1.6.0) under the upstream BSD license in [LICENSE](LICENSE).

## Reproduction

1. Download `https://codeload.github.com/meta/zstd/tar.gz/refs/tags/v1.6.0` (SHA-256 `289bb207935e5b4f241239f9832e665fa6b9636c3f87f479e125371e13842b8e`).
2. Extract it and run `cd build/single_file_libs && sh create_single_file_decoder.sh`.
3. Copy the unmodified `zstddeclib.c` to `zstddeclib.inc` (SHA-256 `4cfed1bbf0c884e2974c6a1229f22f9ed9e9181254bae6208e3844c579437b6c`) and the root `LICENSE` here.

The amalgamation excludes compression, dictionary building, legacy frames, and assembly. `CZstd.c` exposes a single-frame streaming reader capped at an 8 MiB window (`ZSTD_d_windowLogMax = 23`), so macOS 14+ builds need no external `libzstd` or `zstd` binary.
