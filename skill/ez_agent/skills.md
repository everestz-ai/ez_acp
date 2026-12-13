---
name: ez_agent
description: Use whenever someone wants to add local Claude Code or Codex agents to a Dart or Flutter app, drive the official `claude`/`codex` CLIs from Dart, integrate `ez_agent` (ClaudeAgent, CodexAgent, LocalAgent, runAgentHost, AgentHost), choose AgentAccess or AgentMode, handle agent events/approvals/catalogs/model selection, or debug a runtime that reports "not ready". Use it even if the user only says "let my app talk to Claude locally" or "run Codex inside my app" without naming the package.
compatibility: Dart ^3.14.0 (>=3.14.0 <4.0.0); the official claude and/or codex CLI installed and signed in on the machine that runs the host. Host adapters require dart:io (desktop/CLI platforms, not web).
license: MIT
---

# ez_agent — Skills Guide

Guide for coding agents helping **application developers** integrate
`ez_agent` into their own Dart or Flutter app. Use it to choose an
integration pattern, write correct client/host code, and explain
behavior to the end user. Maintainer constraints for working *on*
`ez_agent` itself are in the appendix at the end.

## What ez_agent is (and is not)

`ez_agent` drives the official
[Claude Code](https://claude.com/product/claude-code) and
[Codex](https://openai.com/codex/) CLIs **already installed and signed
in on the user's machine**, over JSON-lines IPC or directly in-process,
using the user's own login.

- Authentication stays entirely inside the vendor CLIs. The package
  contains **no code that reads, copies, stores, or logs credentials**,
  and it has no notion of API keys — never ask end users for tokens.
- It does **not** bundle CLIs, models, or subscriptions. Users bring
  their own installed, signed-in CLIs.
- It is a **local** tool: the host speaks stdin/stdout to a trusted
  local caller. It is not a hosted API, a multi-user backend, or a web
  service, and the host adapters do not run on web.

## Prerequisites

- Dart `^3.14.0`. Add the dependency:

  ```yaml
  dependencies:
    ez_agent: ^0.1.0
  ```

  Until the first pub.dev release, use the git dependency instead:

  ```yaml
  dependencies:
    ez_agent:
      git:
        url: https://github.com/everestz-ai/ez_agent.git
  ```

- The official `claude` (Claude Code) and/or `codex` (Codex) CLI
  installed **and signed in** on the host machine
  (`claude` login / `codex login`). Verify readiness at runtime with
  `catalog()` (below) rather than assuming.
- Windows: native `claude.exe` / `codex.exe` binaries are required.
  Batch shims (`.cmd`/`.bat`, e.g. from some npm installs) are rejected
  with `ArgumentError`. If that error appears, point the adapter's
  `executable:` parameter at the native `.exe`.

## Pick the right entry point

| Import | Use for |
| --- | --- |
| `package:ez_agent/agents.dart` | IPC models only: `AgentRuntime`, `AgentModel`, `AgentCatalog`, `AgentSelection`, `AgentAccess`, `AgentMode`, `AgentEvent`, `ezAgentVersion`, `customModelId`. No I/O; safe to import in UI code (including Flutter) that never starts a CLI. Models are value objects with field-wise `==`/`hashCode`. |
| `package:ez_agent/host.dart` | Host runtime **on the machine that runs the CLIs**: `runAgentHost`, `AgentHost`, `LocalAgent`, `ClaudeAgent`, `CodexAgent`. Requires `dart:io`. |

The typical app split: UI/client code imports `agents.dart` and talks
IPC; a sidecar process (or the CLI app itself) imports `host.dart`.

## Pattern A — host subprocess (recommended for separate UI processes)

Write a small entrypoint that runs the host for one workspace root:

```dart
import 'dart:io';

import 'package:ez_agent/host.dart';

Future<void> main() async {
  exitCode = await runAgentHost(Directory.current.path);
}
```

(See `example/example.dart`.) `runAgentHost` returns `0` on clean stop
(stdin EOF / Ctrl-C) and `66` if the workspace directory cannot be
opened. Start this entrypoint as a subprocess with piped stdin/stdout,
then speak newline-delimited JSON:

- First frame in: `{"type":"ready"}` — wait for it before sending.
- Requests: `{"id": <int>, "method": …, "params": {…}}`. Responses echo
  the id: `{"type":"response","id":…,"result":{…}}` or `{"…","error":…}`.
- Events (unsolicited, interleaved): `{"type":"agent","sessionId":…,"event":…,"data":{…}}`.

| Method | Params | Notes |
| --- | --- | --- |
| `catalog` | optional `runtime` (`"codex"`/`"claude"`) | Omit `runtime` for both. Response: `{"catalogs":[AgentCatalog…]}`. |
| `send` | `sessionId`, `prompt`, `selection`, optional `access`, `resumeId` | Returns when the turn is **accepted**, not finished — completion arrives as an event. `selection` is an `AgentSelection` JSON. |
| `interrupt` | `sessionId` | Stops the active turn; an `interrupted` event follows. |
| `approve` | `sessionId`, `requestId`, `allow` (bool) | Answers one pending `approval` event. Each approval resolves exactly once. |
| `close` | `sessionId` | Ends the session; afterwards the session id is stale. |

Client-side rules to implement:

- Correlate responses by `id`; tolerate events arriving at any time.
- Ignore **unknown event types** — the protocol is additive-only
  (fields are added, never renamed/removed).
- One chat keeps one runtime: switching runtime mid-session is
  rejected ("Start a new chat…") — close and start a new session.
- Close sessions you no longer need; session and request counts are
  bounded, and excess is refused with an error.
- Store the `resumeId` from `session` events if you want to resume a
  conversation later. A `sessionId` you invent must match
  `^[A-Za-z0-9_-]{1,100}$`; prompts are limited to 256 KiB.

## Pattern B — embedded in-process

For a Dart CLI/desktop app, drive an adapter directly (see
`example/embedded.dart`). The `LocalAgent` interface is `events`,
`catalog()`, `send(...)` (returns once the turn is **accepted**),
`interrupt(...)`, `approve(...)`, `closeSession(...)`, `dispose()`.

```dart
import 'dart:async';
import 'dart:io';

import 'package:ez_agent/agents.dart';
import 'package:ez_agent/host.dart';

Future<void> main() async {
  final agent = ClaudeAgent(root: Directory.current.path); // or CodexAgent(...)
  final done = Completer<void>();
  // Subscribe BEFORE send(): events is broadcast with no replay.
  final subscription = agent.events.listen((event) {
    stdout.writeln('[${event.type}] ${event.data}');
    if (['complete', 'error', 'interrupted'].contains(event.type) &&
        !done.isCompleted) {
      done.complete();
    }
  });
  try {
    final catalog = await agent.catalog();
    if (!catalog.ready || catalog.models.isEmpty) {
      stdout.writeln('Claude Code is not ready: '
          '${catalog.message ?? 'no models available'}');
      return; // show catalog.message to the user; do not send()
    }
    final selection = AgentSelection(
      runtime: AgentRuntime.claude,
      model: catalog.models.first.id,
      // effort/mode/custom default sensibly; see below.
    );
    await agent.send('my-session', 'Say hello in one sentence.', selection);
    await done.future; // resolves on the terminal event for the turn
  } finally {
    await subscription.cancel();
    await agent.dispose(); // always dispose, even on error
  }
}
```

Notes:

- A second `send()` on a busy session throws `StateError`; wait for
  the terminal event first.
- Route events by `event.sessionId` — adapters serve many sessions.
- To support both runtimes, keep a `Map<AgentRuntime, LocalAgent>`
  (`codex: CodexAgent(...)`, `claude: ClaudeAgent(...)`), pick by
  `selection.runtime`, and dispose all of them.
- `interrupt(sessionId)` stops the active turn without replaying it.
  Side effects from tools that already ran may still have happened —
  say so in the UI instead of quietly retrying.
- `closeSession(sessionId)` frees the session; pending approvals are
  denied automatically when a session stops.

## Events reference

| `event.type` | `data` payload | Client behavior |
| --- | --- | --- |
| `text` | `delta` (String) | Append streamed assistant text. |
| `activity` | `message` (String) | Show a status line ("Claude is thinking.", "running a command"…). |
| `approval` | `id`, `message` | Ask the user; answer once via `approve(id, allow: …)`. |
| `usage` | `usedTokens` (int), optional `contextWindow` (int) | Update a context-usage meter. |
| `title` | `title` (String) | Set the chat/session title. |
| `session` | `resumeId` (String) | Persist to resume this conversation later. |
| `complete` | `message` | Terminal: turn finished OK. |
| `interrupted` | `message` | Terminal: user/host stopped the turn. |
| `error` | `message` | Terminal: turn failed; message is already sanitized. |

Unknown types: ignore them. Errors surfaced by this package never
contain CLI stderr, credentials, or account details — safe to display,
but still avoid logging whole event payloads (they can contain
assistant text and prompts).

## Catalog, models, and selection

- Call `catalog()` first. `ready == false` (with an actionable
  `message`: install/sign-in instructions) means **do not send** —
  surface the message to the user.
- Pick `model` from `catalog.models`; `effort` must be one of that
  model's `efforts` (or null for the runtime default). A stale
  selection fails with "Refresh and select an available model first"
  — re-run `catalog()` and let the user re-pick.
- Custom (hand-typed) model IDs: set `AgentSelection(custom: true)`,
  pass no `effort`, and ensure the ID matches `customModelId`
  (`^[A-Za-z0-9][A-Za-z0-9._:/@\[\]-]{0,159}$`). IDs are passed to the
  CLI as a single argument — they must never look like flags.
- `AgentSelection.copyWith(...)` replaces any field; pass
  `effort: null` to clear back to the runtime default.
- `AgentMode`: `build` (may edit/run) vs `plan` (inspect and propose
  only). `selection.mode.toggled` flips; `label` is the UI string.

## Access levels and approval UX

- `AgentAccess.ask` (default): ask before edits/commands.
  `modified`: edits auto-approved, riskier actions ask.
  `full`: **everything runs without asking, outside any sandbox.**
- Never default to `full`. Treat switching to `full` as a
  danger-level opt-in that needs an explicit warning dialog.
- There is no OS sandbox: a working directory is not containment.
  The trust boundary is whoever can instruct the host/agent.
- On an `approval` event, show its `message` and wait for the user's
  decision. Unanswered approvals expire and are **denied** (never
  implicitly approved); tell the user when that happens.

## Troubleshooting

| Symptom | Likely cause / fix |
| --- | --- |
| `catalog.ready == false` | CLI missing or not signed in. Show `catalog.message`; fix is outside the app (`claude` / `codex login`). |
| `ArgumentError` about native executable (Windows) | `.cmd`/`.bat` shim selected. Install the native CLI or pass `executable:` pointing at the `.exe`. |
| "Refresh and select an available model first" | Model/effort not in the current catalog, or runtime not ready. Re-run `catalog()`. |
| "Start a new chat to change the runtime" | Session is pinned to its first runtime. `close()` it and start fresh. |
| "This session is not running" | Session was closed or the connection dropped. Start a new session (resume via stored `resumeId` where supported). |
| "Too many … sessions/requests" | Close idle sessions; back off and retry sends. |
| Turn `error` mentioning timeouts | The turn exceeded its time bound. Tool side effects **may have occurred** — inform the user; don't blindly auto-retry. |
| No events after `send()` | You subscribed after sending, on the wrong session id, or filtered out unknown types. Subscribe first; route by `sessionId`. |

## Security checklist for your app

- Never request, store, or log Claude/Codex credentials, tokens, or
  account details in your app — login lives in the CLIs.
- Keep the host on local pipes only; never expose its stdin/stdout to
  a network or untrusted caller. Whoever writes to the host controls
  the workspace.
- Default to `AgentAccess.ask`; gate `full` behind explicit, alarming
  warnings and a deliberate user opt-in.
- Choose the workspace `root` deliberately: the CLI runs there with
  the permissions of the user running your app.
- Treat prompts and event payloads as private content: don't log them
  wholesale, and don't ship them to third-party analytics.

## Testing your integration

- Unit-test your UI/client logic against a **fake `LocalAgent`**
  (implement the interface, emit `AgentEvent`s) — never start real
  CLIs in automated tests/CI.
- Cover at least: catalog-not-ready path, text streaming, an
  approval round-trip, and a terminal `error` event.
- Manual smoke test locally (installed CLI, one hello prompt) is
  enough for end-to-end verification.

## Not affiliated

Independent project; not affiliated with Anthropic or OpenAI. Claude
Code and Codex are trademarks of their owners. Users bring their own
installed, signed-in CLIs and subscriptions.

---

## Appendix — for ez_agent maintainers (not end users)

Hard constraints when changing this package:

- Start vendor CLIs **without a shell** (`runInShell: false` explicit
  in both starters). Windows: native `.exe` only.
- Never read/copy/store/log credentials, account details, or prompt
  contents. Only readiness booleans may be inspected; CLI stderr is
  drained and discarded; forwarded errors are sanitized.
- Write only protocol frames to stdout. IPC is additive-only.
- Bounds must stay: line caps (1 MiB host/Claude, 4 MiB Codex RPC),
  session/request caps, startup/discovery/turn/approval timeouts
  (all Claude timeouts must be positive). Pending approvals are
  denied when a session stops.
- Codex `clientInfo` stays generic (`ez_agent` + `ezAgentVersion`,
  kept in sync with `pubspec.yaml` by a test).
- Tests inject fake starters (`ClaudeProcessStarter` /
  `CodexProcessStarter`) — never real CLIs, except the opt-in
  `EZ_AGENT_TEST_CLAUDE_CATALOG=1 dart test`. Keep the `secret-token`
  redaction tests.
- Verify before committing: `dart format .`, `dart analyze`,
  `dart test` (see `CONTRIBUTING.md`).
