# Contributing to ez_agent

Thanks for your interest in contributing. This guide covers everything you
need to get a change merged.

## Ground rules

These are hard constraints of the project, not style preferences:

- **No credential handling, ever.** Never read, copy, store, or log CLI
  credentials, account details, or prompt contents. Authentication stays
  inside the official Claude Code / Codex CLIs. Do not paste real tokens,
  account data, or private prompts into issues, PRs, tests, or logs.
- **No shell.** Vendor CLIs are started unmodified and without a shell
  (`runInShell: false`). On Windows only native `.exe` binaries are
  accepted; batch shims are rejected.
- **Stdout is protocol-only.** The host process writes nothing but IPC
  frames to stdout.
- **IPC is backward compatible.** Add fields; never rename or remove
  existing ones. Unknown event types must remain ignorable by clients.
- **Stay bounded.** New processes, sessions, lines, and waits need caps
  and timeouts. Pending approvals are denied when a session stops.
- **No real CLIs in tests.** Tests inject fake process starters
  (`ClaudeProcessStarter` / `CodexProcessStarter`). The single opt-in
  real-CLI catalog test (`EZ_AGENT_TEST_CLAUDE_CATALOG=1`) is the only
  exception.
- Keep the package independent of Flutter and of any host application.
  `lib/agents.dart` must stay dependency-free and free of I/O.

## Setup

Requires Dart `^3.14.0` (see `pubspec.yaml`). You do **not** need the
official CLIs installed to work on this package — the test suite never
starts them.

```bash
dart pub get
```

## Before opening a PR

Run the same checks CI runs:

```bash
dart format .
dart analyze
dart test
dart pub publish --dry-run
```

- Add tests for behavior changes (including failure paths). The
  redaction tests using `secret-token` strings prove error sanitization —
  keep them passing and extend the pattern when you touch error paths.
- Add a `CHANGELOG.md` entry under `Unreleased`.
- If you bump the version, update **both** `version` in `pubspec.yaml`
  and `ezAgentVersion` in `lib/agents.dart` — a test enforces that they
  match.
- Keep the diff focused: one change per PR, no drive-by reformatting.

## Code style

- `dart format` with the default formatter; line width and style are
  enforced by CI (`--set-exit-if-changed`).
- Lint rules come from `very_good_analysis` (`analysis_options.yaml`).
  `dart analyze` must report no issues.
- Document every public member. Run `dart doc` to check for warnings.

## Reporting bugs

Open a GitHub issue with steps to reproduce, your OS, Dart version
(`dart --version`), and which runtime (Claude Code / Codex) is involved.
Remove anything sensitive first — see the credential rule above. For
security vulnerabilities, follow [SECURITY.md](SECURITY.md) instead of
filing a public issue.

## Code of conduct

This project follows the [Contributor Covenant Code of
Conduct](CODE_OF_CONDUCT.md). By participating you agree to abide by it.
