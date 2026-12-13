# Security policy

## Supported versions

Only the latest published `0.x` release line receives security fixes.
`0.1.x` is the current line.

## Reporting a vulnerability

Please report suspected vulnerabilities **privately** via GitHub Private
Vulnerability Reporting:
<https://github.com/everestz-ai/ez_agent/security/advisories/new>
(that link requires signing in to GitHub). Do not open a public issue for
a security report.

Never include real credentials, tokens, account details, or private
prompt contents in a report — minimal sanitized examples are enough.

You can expect an acknowledgement on a best-effort basis. There is no
guaranteed response timeline; this is a small open-source project.

## Security model

How the package is designed to be used safely:

- The official Claude Code and Codex CLIs are started **without a shell**,
  unmodified, as subprocesses. On Windows only native `.exe` binaries are
  accepted; batch shims are rejected.
- **This package never reads, copies, stores, or logs credentials.** There
  is no credential handling code at all — authentication stays inside the
  CLIs, and only readiness booleans are inspected. CLI stderr is drained
  and discarded; errors reaching embedders are sanitized.
- Only protocol frames are written to the host's stdout.
- Processes, sessions, input lines, and timeouts are bounded; pending
  permission approvals are denied when a session stops.
- `AgentAccess.full` runs tools **outside any sandbox**. A working
  directory and permission modes are not an OS sandbox — expose the host
  only to trusted local callers. The trust boundary is whoever can write
  to the host's stdin.

If your report shows this model can be bypassed (shell injection,
credential leakage, unbounded resource use, approval escalation), that is
in scope. Denial of service by the trusted local caller who already
controls stdin is not.
