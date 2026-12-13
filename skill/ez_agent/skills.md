# ez_agent — Skills Guide

Guide for coding agents integrating or maintaining `ez_agent` (package in
this repo's root; folder may still be named `agents`).

## Purpose

Drive the official Claude Code and Codex CLIs on the user's machine over
JSON-lines IPC, using the user's own login. Authentication stays entirely
inside the vendor CLIs — this package has no credential handling.

## Requirements

- Dart `^3.14.0`.
- Official `claude` and/or `codex` CLI installed and signed in on the host
  machine (`claude` login / `codex login`). The package starts them as
  subprocesses; it never bundles them.
- Windows: native `claude.exe` / `codex.exe` only. Batch shims (`.bat`/`.cmd`)
  are rejected with `ArgumentError` (they would force a shell).

## Entry points

| Import | Use for |
| --- | --- |
| `package:ez_agent/agents.dart` | IPC models only: `AgentRuntime`, `AgentModel`, `AgentCatalog`, `AgentSelection`, `AgentAccess`, `AgentMode`, `AgentEvent`, `ezAgentVersion`. No I/O. |
| `package:ez_agent/host.dart` | Host runtime: `runAgentHost`, `AgentHost`, `LocalAgent`, `ClaudeAgent`, `CodexAgent`. |

## Canonical patterns

Host process (subprocess speaking JSON-lines on stdin/stdout) —
see `example/example.dart`:

```dart
import 'dart:io';
import 'package:ez_agent/host.dart';

Future<void> main() async {
  exitCode = await runAgentHost(Directory.current.path);
}
```

In-process (no host process) — see `example/embedded.dart`: construct
`ClaudeAgent(root: ...)` / `CodexAgent(root: ...)`, `await catalog()`,
pick a model, `await send(sessionId, prompt, selection)`, listen to
`agent.events`, then `dispose()`.

`LocalAgent` interface: `events`, `catalog()`, `send(...)` (returns when the
turn is accepted, not finished), `interrupt(...)`, `approve(...)` (resolve a
pending permission once), `closeSession(...)`, `dispose()`.

### Wire protocol (host process)

- First frame out: `{"type":"ready"}`.
- Requests: `{"id": …, "method": …, "params": …}` with methods `catalog`,
  `send`, `interrupt`, `approve`, `close`. Responses echo the request `id`.
- Events: `{"type":"agent","sessionId":…,"event":…,"data":{…}}` with types
  `text`, `activity`, `approval`, `usage`, `title`, `complete`,
  `interrupted`, `error`, `session`. Unknown types must be ignorable.
- Compatibility rule: **add fields, never rename/remove** IPC fields.

## Security rules (hard constraints)

- Start vendor CLIs **without a shell** (`runInShell: false` is explicit in
  both starters — keep it).
- Never read, copy, store, or log CLI credentials, account details, or
  prompt contents. Only readiness booleans (`loggedIn`, account presence)
  may be inspected; discard payloads. CLI stderr is drained and discarded;
  errors forwarded to embedders are sanitized.
- Write only protocol frames to stdout.
- `AgentAccess.full` runs tools outside any sandbox. Default to
  `AgentAccess.ask`. A working directory is not an OS sandbox — the trust
  boundary is whoever can write to the host's stdin.
- Bounds exist and must stay: line-size caps (1 MiB host/Claude, 4 MiB Codex
  RPC), session caps, startup/discovery/turn/approval timeouts. Pending
  approvals are denied when a session stops.
- Codex `clientInfo` must stay generic: name/title `ez_agent`, version from
  the `ezAgentVersion` const (kept in sync with `pubspec.yaml`).

## Testing

- Inject fake starters (`ClaudeProcessStarter` / `CodexProcessStarter`
  typedefs) — **never start real CLIs from tests**.
- The one real-CLI catalog test is opt-in:
  `EZ_AGENT_TEST_CLAUDE_CATALOG=1 dart test`.
- Redaction tests (`secret-token` strings) prove error sanitization — keep.

## Verify

```bash
dart pub get
dart format .
dart analyze
dart test
```

## Not affiliated

Independent project; not affiliated with Anthropic or OpenAI. Claude Code
and Codex are trademarks of their owners. Users bring their own installed,
signed-in CLIs and subscriptions.
