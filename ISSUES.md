# Issues

<!-- shared: start -->
An issue is a request, and the owner approves each request before the work starts.

This page is for a person or an AI agent who opens a GitHub issue of ztk-image to report a bug, give an idea, or ask a question.

## Before you write

- Search the issues first. If your topic is there, add to it, or link it from yours.
- Give each issue one topic. Two bugs are two issues.
- Pick the form: **Bug**, **Idea**, or **Question**. Each form asks for the facts below.
- Do not report a security problem in an issue. Report it in private, as [SECURITY.md](SECURITY.md) says.

## How to write

- Follow [WRITING.md](WRITING.md): short sentences, one fact each.
- Give facts that a reader can check: a version, a command, an output. Leave out how you feel about the bug and what you did before it.
- Paste text as text.
- Leave out private data: names of people, user names, host names, paths of your home folder, tokens, and keys. Change them in the logs that you paste.
- Do not post code copied from a project with a copyleft license. Text and scripts of an issue can go into the project under the MIT license.
<!-- shared: end -->

## More rules

- Attach an image file only when the file is the subject, and only a file that is yours.
- State what you did not check.

## A bug

The coordinator of the project must run your input and see the fault. Give:

| Field | What to give |
|---|---|
| Version | The line of the version command of ztk-image. |
| System | The OS, its version, and the CPU, such as `Windows 11, x86_64` or `macOS 15, arm64`. |
| Install | Where the program came from: a release download, Homebrew, a package, or a build of a commit. |
| Input | The smallest input that shows the fault, which runs as it is, with no file of yours. |
| Command | The exact command line, with its flags. |
| Expected | The result that you expect, as text. |
| Got | The result that you got, as text: the output and the error message. |
| How often | Each time, or how many runs of how many. |
| File | The smallest image file that shows the fault, or the steps to make it. Say the format and the size. |
| Call | The function or the command that you called, with its options. |
| Result | What the library gave: the error, or how the pixels or the metadata are wrong. |

## An idea

The owner decides which ideas the project takes. Give the facts that help the decision:

| Field | What to give |
|---|---|
| The problem | Who needs it, and what they do today in its place. Start with the problem, not with the solution. |
| The surface | The commands, the options, or the keys that you propose, with one example. |
| What it must not break | The rules of [AGENTS.md](AGENTS.md) that the idea touches. Say how the idea keeps them. |
| Size | Your guess: a small change, a new command, or a new module. |
| Alternatives | What you tried, and why it does not solve the problem. |

<!-- shared: start -->
## A question

Say what you read first: the page of the docs, the reference, or the example. Then ask the question. The answer can become a change of that page.

## What happens next

1. The coordinator of the project reads the issue and gives it one label:
   - **needs-info**: a fact is missing. The coordinator asks for it in the issue.
   - **ready**: the issue has what the work needs.
   - **duplicate**: another issue has the topic. The coordinator links it and closes the issue.
   - **declined**: the project does not take it. The coordinator says why and closes the issue.
2. For an issue that is ready, the coordinator writes a summary for the queue: the scope, the checks that show the work is done, and the platforms.
3. The owner approves the summary or not. With the approval, the issue goes into a milestone.
4. An agent of the project does the work. The project gives no dates.
<!-- shared: end -->

In this project, the pages to read first are the README, the design page, or the reference.
