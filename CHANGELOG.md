## Unreleased

* Models (`AgentModel`, `AgentCatalog`, `AgentSelection`, `AgentEvent`)
  now implement field-wise `==`/`hashCode` and informative `toString`s.
  `AgentEvent.toString()` deliberately omits the payload so assistant text
  cannot leak into logs by accident.
* `fromJson` on all models now throws `FormatException` with a named
  context on malformed IPC instead of a raw `TypeError` from a cast.
  A missing `AgentEvent` data payload decodes as empty.
* `AgentSelection.copyWith` can replace any field, including clearing
  `effort` by passing `null`.
* `ClaudeAgent` validates that all timeouts are positive, matching
  `CodexAgent`.
* Open-source readiness: repository metadata in `pubspec.yaml`, CI
  workflow (Linux/Windows/macOS + publish dry-run), `CONTRIBUTING.md`,
  `SECURITY.md`, `CODE_OF_CONDUCT.md`, and a `.pubignore` keeping
  maintainer-only files out of the pub archive.

## 0.1.0

* Initial open-source release of `ez_agent`.
* `package:ez_agent/agents.dart`: IPC models (`AgentRuntime`, `AgentModel`,
  `AgentCatalog`, `AgentSelection`, `AgentEvent`) with JSON encoding.
* `package:ez_agent/host.dart`: `runAgentHost` JSON-lines host plus the
  `ClaudeAgent` (stream-json) and `CodexAgent` (app-server) adapters.
  Vendor CLIs are started without a shell; credentials stay in the CLIs.
