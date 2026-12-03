# Contributing

A contribution to ztk-image starts in GitHub Discussions.

1. Start a [Discussion](https://github.com/beetlebugorg/ztk-image/discussions). For a bug, give the smallest file that shows it, what the library gives, and what you expect. For an idea, give the use that you have for it. [DISCUSSIONS.md](DISCUSSIONS.md) has the form of each.
2. A maintainer reads the Discussion and asks questions there. When the work is clear, the maintainer makes an issue from it.
3. An AI agent of the project does the work of the issue: the code, the tests, the docs, and the pull request. A maintainer reviews the pull request and merges it.

Do not open an issue or a pull request yourself. A Discussion is the start of each change, so that the maintainer and you agree on the work before the agent starts it.

Report a security problem in private, as [SECURITY.md](SECURITY.md) says. Do not use a Discussion for it.

## Rules for the work

These rules are for the agents and the maintainers.

1. Read [WRITING.md](WRITING.md) and [AGENTS.md](AGENTS.md).
2. Run `zig build test`. Each test must pass.
3. Open a PR that names its issue. PRs merge by rebase.

Text and files that you post in a Discussion can go into the project under the MIT license. Do not post code copied from another project, and do not post an image that is not yours.
