/// Host-side adapters that drive the official Claude Code and Codex CLIs.
///
/// Embedders typically use this library in one of two ways:
///
/// - Run `runAgentHost` in a subprocess and speak newline-delimited JSON
///   on stdin/stdout (see `example/example.dart`).
/// - Construct `ClaudeAgent` or `CodexAgent` and drive them in-process
///   (see `example/embedded.dart`).
///
/// Import `package:ez_agent/agents.dart` instead if you only need the
/// dependency-free IPC models and never start a CLI. This library requires
/// a platform with `dart:io` process support (not web).
library;

export 'src/agent.dart' show LocalAgent;
export 'src/agent_host.dart' show AgentHost, runAgentHost;
export 'src/claude_agent.dart' show ClaudeAgent;
export 'src/codex_agent.dart' show CodexAgent;
