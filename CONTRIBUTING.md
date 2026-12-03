# Contributing

A contribution to ztk-image starts in GitHub Discussions.

1. Start a [Discussion](https://github.com/beetlebugorg/ztk-image/discussions). For a bug, give the smallest file that shows it, what the library gives, and what you expect. For an idea, give the use that you have for it. [DISCUSSIONS.md](DISCUSSIONS.md) has the form of each.
2. A maintainer reads the Discussion and asks questions there. When the work is clear, the maintainer makes a work item from it. The work items of this project are issues of the [ztk repository](https://github.com/beetlebugorg/ztk/issues?q=label%3Aztk-image) with the label `ztk-image`.
3. An AI agent of the project does the work of the item: the code, the tests, and the docs. A maintainer reviews the change and puts it on `main`.

This repository has no issues and no pull requests. A Discussion is the start of each change, so that the maintainer and you agree on the work before the agent starts it.

Report a security problem in private, as [SECURITY.md](SECURITY.md) says. Do not use a Discussion for it.

## Rules for the work

These rules are for the agents and the maintainers.

1. Read [WRITING.md](WRITING.md) and [AGENTS.md](AGENTS.md).
2. Run `zig build test`. Each test must pass.
3. A commit goes to `main` only after a review and a pass of the tests. The CI then runs on `main`. The history of `main` has no merge commit.

Text and files that you post in a Discussion can go into the project under the MIT license. Do not post code copied from another project, and do not post an image that is not yours.
