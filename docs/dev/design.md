# Design

This page has the parts of the library and the rules of their layers. It grows with the code.

## Parts

| Part | Folder | What it has |
|---|---|---|
| Core | `src/core/` | The image type, the pixel formats, the limits, and the errors. |
| Formats | `src/formats/` | One file or folder for each format: detect, read the header, decode, encode. |
| Metadata | `src/meta/` | EXIF, XMP, IPTC, ICC, and the text of each format, with no decode of the pixels. |
| Color | `src/color/` | Transfer functions, profiles, and the conversion to sRGB. |
| Operations | `src/ops/` | Resize, crop, rotate, flip, sharpen, and composite. |
| Pipeline | `src/pipeline/` | A plan of operations, and its run by rows with a memory limit. |

## Layers

- Core imports only the standard library.
- Formats, Metadata, Color, and Operations import Core. They do not import each other, except that a format calls Metadata for its own chunks.
- Pipeline imports all of them. Nothing imports Pipeline.

## The image type

An image has a width, a height, a pixel format, a row stride, and the bytes. The first pixel formats are gray 8, gray with alpha 8, RGB 8, and RGBA 8, with straight alpha. More formats (16 bits, float, premultiplied alpha) come with the code that needs them.

## Limits

Each function that decodes or allocates takes a `Limits` value: the maximum of pixels, of width and height, and of bytes. A function checks the header against the limits before it allocates. The default limits are safe for input from the internet.

## Errors

A decoder returns an error of a small set: not this format, cut short, corrupt, not supported, over the limit, and out of memory. It gives no partial image as a success.

## Resize: the speed and memory goals

Resize is the operation that a service runs most. The goal is the fastest resize that still gives correct pixels, with the least memory. Each item below has a benchmark before it is called done.

- **Do less work first.** A plan that makes an image smaller decodes at a smaller scale where the format permits (a JPEG at 1/2, 1/4, or 1/8 in the inverse transform), and crops before it decodes the rows that it does not need.
- **Two passes, by rows.** Resize is a horizontal pass and a vertical pass with a table of filter weights for each output position, made one time. The vertical pass keeps only the rows that the filter touches, in a ring. Memory is a few rows, not the image.
- **Stream from decoder to encoder.** The decoder gives rows, resize takes and gives rows, and the encoder takes rows. A plan with no operation that needs the whole image never holds the whole image.
- **Fixed point where it is exact enough.** 8-bit data runs in 16-bit fixed point with weights that sum to one. The result differs from the float path by at most one level, and a test states that bound.
- **Linear light with tables.** The conversion to linear light and back uses tables, and the plan skips it when the scale and the filter make the difference too small to see only if the caller asks for speed over exactness.
- **SIMD for each inner loop,** written with the vector types of Zig so that one source serves x86-64, ARM, and WebAssembly, with a scalar path that gives equal pixels.
- **Threads over bands** of rows for one large image, with no lock in the inner loop, and one plan for each thread for many small images. The caller gives the threads.
- **No allocation in a loop.** A plan computes its memory before it runs, allocates one time from the allocator of the caller, and fails before it starts if the limit is too low.
- **Numbers.** The benchmark has a set of real sizes (a 12 megapixel photo to a 200 pixel thumbnail, a 4K frame to 1080p, small icons up and down). It records the time, the peak memory, and the difference from a reference resize in exact arithmetic. The numbers of known tools are in the same table, as a reference only.
