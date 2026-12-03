# Development process

ztk-image has the work model of ztcl: one owner, one coordinator, and workers. Each of them but the owner is an AI session. [PROCESS.md of ztcl](https://github.com/beetlebugorg/ztcl/blob/main/PROCESS.md) has the roles, the pace, and the loop of test and merge. This page has only what differs.

## The owner

The owner gives the goals and the order of the work, and makes each decision that changes the design, the security rules, or the public text of the project.

## The workers

Small agents do most of the work, one work item each, in a sandbox with no network. A spec writer writes the item. A reviewer checks the change against the item. The coordinator does the last review, runs the tests outside the sandbox, and puts the commit on `main`. The work item gets a comment with the model and the cost of the run.

## The gate

Before each merge, the coordinator runs the gate on a tree with the open PRs that are ready:

1. `zig fmt --check build.zig src`.
2. `zig build test`, in Debug and in ReleaseSafe.
3. The build for WebAssembly and for each platform of the CI, by cross-compilation.
4. From the first fuzz target on: each fuzz target for a fixed time, with the saved inputs.
5. From the first benchmark on: the picture comparison and the speed check against the saved numbers.

A check that CI runs is also in the gate.

## Releases

A release has a tag `vX.Y.Z` and the notes from CHANGELOG.md. The coordinator makes the release when the owner asks.
