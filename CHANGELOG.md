## 0.1.0

* Initial open-source release of `ez_agent`.
* `package:ez_agent/agents.dart`: IPC models (`AgentRuntime`, `AgentModel`,
  `AgentCatalog`, `AgentSelection`, `AgentEvent`) with JSON encoding.
* `package:ez_agent/host.dart`: `runAgentHost` JSON-lines host plus the
  `ClaudeAgent` (stream-json) and `CodexAgent` (app-server) adapters.
  Vendor CLIs are started without a shell; credentials stay in the CLIs.
