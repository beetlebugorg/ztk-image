# Contributing

<!-- shared: start -->
A contribution to ztk-image starts with an issue of a form.

1. Open an [issue](https://github.com/beetlebugorg/ztk-image/issues/new/choose) with the form **Bug**, **Idea**, or **Question**. For a bug, give the facts that [ISSUES.md](https://github.com/beetlebugorg/ztk-image/blob/main/ISSUES.md) asks for, with the smallest input that shows the fault. For an idea, give the use that you have for it.
2. A maintainer reads the issue and asks questions there. When the work is clear, the owner approves it and the issue goes into a milestone.
3. An AI agent of the project does the work of the issue: the code, the tests, and the pull request. A maintainer reviews the pull request and merges it.

Do not open a pull request yourself. An issue is the start of each change, so that the maintainer and you agree on the work before the agent starts it.

Report a security problem in private, as [SECURITY.md](SECURITY.md) says. Do not file a public issue for it.

Text and scripts that you post in an issue can go into the project under the MIT license. Do not post code copied from a project with a copyleft license.
<!-- shared: end -->

This repository has no pull requests. An agent puts a change on `main` after a review and a pass of the tests. Do not post code copied from another project, and do not post an image that is not yours.

## Rules for the work

These rules are for the agents and the maintainers.

1. Read [WRITING.md](WRITING.md) and [AGENTS.md](AGENTS.md).
2. Run `zig build test`. Each test must pass.
3. A commit goes to `main` only after a review and a pass of the tests. The CI then runs on `main`. The history of `main` has no merge commit.
