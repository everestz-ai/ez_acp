# Local agents

Drives the official Claude Code and Codex CLIs on the user's machine, with the user's own login. Keep this package independent of Flutter and of any host application.

## Layout

- `lib/agents.dart`: the IPC models (`AgentRuntime`, `AgentModel`, `AgentCatalog`, `AgentSelection`, `AgentEvent`). Host apps import only this file for the models.
- `lib/host.dart`: `runAgentHost`, `AgentHost`, and the adapters. Embedders use this file to run the JSON-lines host process.
- `lib/src/`: one file per adapter, kept flat.

## Boundaries

- Start the unmodified vendor CLIs without a shell. On Windows, require a native `.exe`.
- Never read, copy, store, or log CLI credentials, account details, or prompt contents. Authentication stays in the CLI.
- Write only protocol frames to stdout.
- Keep the IPC format backward compatible for embedders; add fields, don't rename them.
- Bound processes, sessions, lines, and timeouts. Deny pending approvals when a session stops.

## Checks

Run `dart format`, `dart analyze`, and `dart test` in this package. Use the injected process starters in tests; never start real CLIs from tests.
