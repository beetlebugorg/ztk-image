# ztk-image

ztk-image is the image library of ztk: decoders, encoders, metadata, color conversion, and later resize. It is written in Zig. It has no dependency on ztk and no dependency on a library of another project.

ztk uses it for the `image` command. Its own Tcl commands are in the namespace `ztk::image`. Another program can use it alone.

## Scope

- Read and write each modern image format. The plan and the format matrix are in the ztk issue "Images: each modern format on each platform, the whole image command, and metadata" (ztk 864).
- Metadata: EXIF, XMP, IPTC, ICC profiles, the text chunks of PNG, and the facts of the header, with no decode of the pixels.
- Color: the conversion of an embedded profile to sRGB.
- Later: resize with a choice of filter, crop, rotate, and flip.

## Rules

- No dependency. The code is our own. Copy no code with a copyleft license, and credit each source of a format description in `docs/references/`.
- Each decoder and each parser faces hostile input. It has a limit on pixels and on memory before it allocates, a fuzz target, and tests with files that are cut short and corrupt. A bad file gives an error and never a crash.
- The same pixels on each platform and in a WebAssembly build.
- A decoder of the platform or of the browser stays in ztk. This library has only portable code.
- Each source file starts with a `//!` comment that explains its algorithm, and an SPDX line for BSD-2-Clause.

## State

The project is new. It has no code yet. The first code is the simple formats (PNM, BMP, QOI, ICO), the PNG and GIF code that ztk has, and the metadata parsers.
