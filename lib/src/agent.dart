import 'package:ez_agent/agents.dart';

/// Structured interface to an unmodified, locally authenticated coding CLI.
///
/// Implementations are safe to drive from a single isolate. [events] is a
/// broadcast stream with no replay: subscribe before calling [send].
/// Methods throw [ArgumentError] for invalid arguments and [StateError]
/// when the runtime is busy, unavailable, or disposed. Errors never carry
/// CLI stderr, credentials, or account details.
abstract interface class LocalAgent {
  /// The session-scoped notifications from this runtime.
  ///
  /// Broadcast, without replay. Events for other sessions are not filtered
  /// out; route on [AgentEvent.sessionId].
  Stream<AgentEvent> get events;

  /// Discovers authentication readiness and available models.
  Future<AgentCatalog> catalog();

  /// Returns once a turn has been accepted, not when generation finishes.
  /// [AgentSelection.mode] and [access] apply from this turn on.
  Future<void> send(
    String sessionId,
    String prompt,
    AgentSelection selection, {
    String? resumeId,
    AgentAccess access = AgentAccess.ask,
  });

  /// Interrupts the active turn without replaying it.
  Future<void> interrupt(String sessionId);

  /// Resolves a pending permission request once.
  Future<void> approve(
    String sessionId,
    String requestId, {
    required bool allow,
  });

  /// Closes a runtime session and its process resources.
  Future<void> closeSession(String sessionId);

  /// Stops every owned process and releases event subscriptions.
  Future<void> dispose();
}
