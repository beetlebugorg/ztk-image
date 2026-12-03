# References

Each format description and each paper that the code follows has an entry here: the title, the place where a reader finds it, and the files of `src/` that follow it. The code is our own. No code of another project is copied.

- Netpbm, "PBM(5), PGM(5), PPM(5), and PNM(5)", <https://netpbm.sourceforge.net/doc/pbm.html>, <https://netpbm.sourceforge.net/doc/pgm.html>, <https://netpbm.sourceforge.net/doc/ppm.html>, <https://netpbm.sourceforge.net/doc/pnm.html>. File: `src/formats/pnm.zig`.
- ITU-R Recommendation BT.601-7, "Studio encoding parameters of digital
  television", section 2.5.1 (the luma weights 0.299, 0.587, 0.114).
  File: `src/ops/adjust.zig`.
## Quite OK Image Format (QOI)

- "Quite OK Image Format", version 1.0, Dominic Szablewski,
  <https://qoiformat.org/qoi-specification.pdf>.
- Files: `src/formats/qoi.zig`.

## ZLIB

- "RFC 1950, ZLIB Compressed Data Format Specification version 3.3",
  section 8.2 (Adler-32), <https://www.rfc-editor.org/rfc/rfc1950>.
- File: `src/codec/adler32.zig`.

## Portable Network Graphics (PNG)

- "Portable Network Graphics (PNG) Specification (Third Edition)", W3C,
  section 5.5 "Cyclic Redundancy Code algorithm",
  <https://www.w3.org/TR/png-3/>.
- File: `src/codec/crc32.zig`.
## Truevision TGA

- "Truevision TGA File Format Specification, Version 2.0", Truevision Inc.
- File: `src/formats/tga.zig`.
## ICO and CUR

- "Icons in Win32", John Hornick, Microsoft Developer Network, the ICO and CUR directory.
- "BITMAPINFOHEADER structure (wingdi.h)", Microsoft Learn, the DIB header.
- File: `src/formats/ico.zig`.
## BMP

- "Bitmap Storage" and "Bitmap Compression", Microsoft Learn, <https://learn.microsoft.com/en-us/windows/win32/gdi/bitmap-storage> and <https://learn.microsoft.com/en-us/windows/win32/gdi/bitmap-compression>. File: `src/formats/bmp.zig`.

## DEFLATE

- RFC 1951, "DEFLATE Compressed Data Format Specification version 1.3",
  <https://www.rfc-editor.org/rfc/rfc1951>.
- File: `src/codec/huffman.zig`.

## EXIF

- "CIPA DC-008-2019, Exchangeable image file format for digital still
  cameras: Exif Version 2.32", CIPA, and "TIFF Revision 6.0", Adobe, 1992.
  File: `src/meta/exif.zig`.

## Resize filters

- Mitchell, D. P. and Netravali, A. N., "Reconstruction Filters in Computer
  Graphics", SIGGRAPH 1988 (the cubic filters, with Catmull-Rom as B = 0,
  C = 0.5).
- Turkowski, K., "Filters for Common Resampling Tasks", Graphics Gems, 1990
  (Lanczos).
- File: `src/ops/resize.zig`.
