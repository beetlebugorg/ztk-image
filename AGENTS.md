# Agent instructions

ztk-image is an image library in Zig: decoders, encoders, metadata, color conversion, and a pipeline of operations. It is built for ztk and has no dependency on it. It uses only the Zig standard library.

Read [WRITING.md](WRITING.md) before you write code comments, commits, or PRs. Read [PROCESS.md](PROCESS.md) for the work model. Read [docs/dev/design.md](docs/dev/design.md) before you add a format or an operation.

Put plans, task lists, reviews, and results in `docs/dev/`.

## Commands

Use Zig 0.17.0.

| Command | What it does |
|---|---|
| `zig build` | Builds the library in Debug, with every safety check. |
| `zig build test` | Runs the unit tests. |
| `zig fmt --check build.zig src` | Checks the format of the code. |

## Rules

1. Run `zig build test` and `zig fmt --check build.zig src` before each commit. The tests must pass.
2. Add no dependency. The code is our own. Copy no code from another project. Read the public description of a format, and credit it in `docs/references/`.
3. Each input is hostile. A decoder or a parser checks each size and each offset before it reads or allocates, and it takes a limit on pixels and on memory from its caller. A bad file gives an error. It never crashes, never reads outside its input, and never loops with no end.
4. Each decoder and each parser has tests with files that are cut short at each byte of the header, and with corrupt fields.
5. The same input gives the same pixels on each platform and in a WebAssembly build. A SIMD path and its scalar path give equal pixels, bit for bit.
6. The library does no input or output of its own: it reads bytes from the caller and gives bytes back. It starts no thread that the caller did not ask for.
7. Each public function has a doc comment. Each source file starts with a `//!` comment that explains its algorithm, and an SPDX line for MIT.
8. A test image in the repository is made by our own code or by hand, and it is small. Add no photo of another person.

## Commits and merges

- Follow the commit rules in WRITING.md.
- Add no attribution lines, co-author lines, or session links.
- Merge by rebase only.
