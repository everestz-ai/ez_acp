# ez_agent

Drive the official [Claude Code](https://claude.com/product/claude-code) and
[Codex](https://openai.com/codex/) CLIs on the user's machine over JSON-lines
IPC — with the user's own login, kept entirely inside those CLIs.

> **Not affiliated.** `ez_agent` is an independent project and is not
> affiliated with, sponsored, or endorsed by Anthropic or OpenAI. Claude Code
> and Codex are trademarks of Anthropic and OpenAI respectively. You install
> and sign in to the official CLIs yourself; this package only starts them.

## Installation

```yaml
dependencies:
  ez_agent: ^0.1.0
```

Requires Dart `^3.14.0`.

## Entry points

| Import | Contents |
| --- | --- |
| `package:ez_agent/agents.dart` | Dependency-free IPC models: `AgentRuntime`, `AgentModel`, `AgentCatalog`, `AgentSelection`, `AgentAccess`, `AgentMode`, `AgentEvent`. |
| `package:ez_agent/host.dart` | `runAgentHost`, `AgentHost`, and the `ClaudeAgent` / `CodexAgent` adapters behind the `LocalAgent` interface. |

## Requirements

- The official `claude` (Claude Code) and/or `codex` (Codex) CLI installed and
  signed in on the machine running the host. On Windows the native `claude.exe`
  / `codex.exe` binaries are required; batch shims are rejected.
- **This package never reads, copies, stores, or logs credentials.** There is
  no credential handling code at all — authentication stays inside the CLIs.

## Quick start

Run the JSON-lines host process for a workspace root (see
`example/example.dart`):

```dart
import 'dart:io';

import 'package:ez_agent/host.dart';

Future<void> main() async {
  exitCode = await runAgentHost(Directory.current.path);
}
```

Or embed the host in-process: construct `ClaudeAgent` / `CodexAgent`, call
`catalog()` to discover readiness and models, then `send(...)` turns.

### Wire protocol

The host writes only protocol frames to stdout:

- `{"type":"ready"}` once listening.
- Requests: `{"id": …, "method": …, "params": …}` with methods `catalog`,
  `send`, `interrupt`, `approve`, and `close`. Responses echo the request `id`.
- Events: `{"type":"agent","sessionId":…,"event":…,"data":{…}}` — types
  include `text`, `activity`, `approval`, `usage`, `title`, `complete`,
  `interrupted`, `error`, and `session`. Unknown event types may be ignored.

The IPC format is backward compatible for embedders: fields are added, never
renamed or removed.

## Security model

- Vendor CLIs are started **without a shell**, unmodified, as subprocesses.
- Only protocol frames are written to stdout; CLI stderr is drained and
  discarded, and errors are sanitized before they reach embedders.
- Processes, sessions, input lines, and timeouts are bounded; pending
  approvals are denied when a session stops.
- `AgentAccess.full` runs tools **outside any sandbox**. A working directory
  and permission modes are not an OS sandbox — expose the host only to trusted
  local callers. The trust boundary is whoever can write to the host's stdin.

## Development

```bash
dart format .
dart analyze
dart test
```

Tests inject fake process starters and never start real CLIs.

## License

MIT. See [LICENSE](LICENSE).
