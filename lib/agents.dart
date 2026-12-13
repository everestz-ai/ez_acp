/// Dependency-free IPC models for local coding runtimes.
///
/// This library performs no I/O and imports nothing, so host applications
/// can depend on it without pulling in `dart:io` or process adapters (see
/// `package:ez_agent/host.dart` for those). Authentication stays inside
/// the official Claude Code and Codex CLIs; nothing here handles
/// credentials.
///
/// Models are value objects with field-wise equality. Treat their
/// list/map fields as immutable after construction (adapters only hand
/// out unmodifiable or freshly decoded collections); mutating one would
/// desynchronize [Object.hashCode].
library;

// The models below are conceptually immutable (all fields final, const
// constructors); the analyzer cannot see that collection fields' contents
// are treated as immutable, so it warns on the equality overrides.
// ignore_for_file: avoid_equals_and_hash_code_on_mutable_classes

/// The ez_agent package version, reported to Codex during `initialize`.
/// Keep in sync with `version` in pubspec.yaml (enforced by a test).
const ezAgentVersion = '0.1.0';

/// The local coding-agent runtimes available through this package.
enum AgentRuntime {
  /// OpenAI's official Codex runtime.
  codex,

  /// Anthropic's unmodified Claude Code runtime.
  claude,
}

/// A model exposed by a local runtime.
class AgentModel {
  /// Describes a runtime-reported model and its optional reasoning levels.
  const new({required this.id, required this.name, this.efforts = const []});

  /// Decodes a model from local helper IPC.
  ///
  /// Throws a [FormatException] if required fields are missing or have
  /// unexpected types, so malformed IPC fails with a catchable error.
  factory fromJson(Map<String, Object?> json) => AgentModel(
    id: _requiredString(json, 'id', 'model'),
    name: _requiredString(json, 'name', 'model'),
    efforts: _stringList(json['efforts'], 'model efforts'),
  );

  /// The provider's opaque model identifier.
  final String id;

  /// The user-facing model label.
  final String name;

  /// The reasoning levels accepted by this model.
  final List<String> efforts;

  /// Encodes the model for local helper IPC.
  Map<String, Object?> toJson() => {'id': id, 'name': name, 'efforts': efforts};

  @override
  bool operator ==(Object other) =>
      other is AgentModel &&
      other.id == id &&
      other.name == name &&
      _listEquals(other.efforts, efforts);

  @override
  int get hashCode => Object.hash(id, name, Object.hashAll(efforts));

  @override
  String toString() => 'AgentModel(id: $id, name: $name, efforts: $efforts)';
}

/// Installation/authentication information and the runtime's actual catalog.
class AgentCatalog {
  /// Creates a snapshot of a runtime's availability.
  const new({
    required this.runtime,
    required this.models,
    required this.ready,
    this.message,
  });

  /// Decodes a local runtime snapshot.
  ///
  /// Throws a [FormatException] if required fields are missing, mistyped,
  /// or name an unknown runtime.
  factory fromJson(Map<String, Object?> json) => AgentCatalog(
    runtime: _runtimeFromName(
      _requiredString(json, 'runtime', 'catalog'),
      'catalog',
    ),
    models: [
      for (final model in _requiredList(json, 'models', 'catalog'))
        AgentModel.fromJson(_requiredMap(model, 'catalog model')),
    ],
    ready: _requiredBool(json, 'ready', 'catalog'),
    message: _optionalString(json['message'], 'catalog message'),
  );

  /// The runtime owning this catalog.
  final AgentRuntime runtime;

  /// The models discovered through that runtime.
  final List<AgentModel> models;

  /// Whether the runtime can accept a turn.
  final bool ready;

  /// The actionable availability notice, when needed.
  final String? message;

  /// Encodes this snapshot for local helper IPC.
  Map<String, Object?> toJson() => {
    'runtime': runtime.name,
    'models': models.map((model) => model.toJson()).toList(),
    'ready': ready,
    if (message != null) 'message': message,
  };

  @override
  bool operator ==(Object other) =>
      other is AgentCatalog &&
      other.runtime == runtime &&
      other.ready == ready &&
      other.message == message &&
      _listEquals(other.models, models);

  @override
  int get hashCode =>
      Object.hash(runtime, ready, message, Object.hashAll(models));

  @override
  String toString() =>
      'AgentCatalog(runtime: ${runtime.name}, ready: $ready, '
      'models: $models, message: $message)';
}

/// How freely a runtime acts on a turn before it asks the user.
enum AgentAccess {
  /// Runs every tool without asking, outside any sandbox.
  full,

  /// Edits workspace files without asking, and asks before anything riskier.
  modified,

  /// Asks before each edit and each command that is not read-only.
  ask,
}

/// Pattern a hand-added (custom) model ID must match: one bounded token,
/// never a flag. Used to validate [AgentSelection.model] when
/// [AgentSelection.custom] is true.
final customModelId = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:/@\[\]-]{0,159}$');

/// How much freedom the next agent turn has to change the workspace.
enum AgentMode {
  /// The turn may edit the workspace and run commands.
  build('Build'),

  /// The turn may inspect the workspace but must only produce a plan.
  plan('Plan');

  new(this.label);

  /// The label shown in the composer.
  final String label;

  /// The opposite mode.
  AgentMode get toggled => this == build ? plan : build;
}

AgentMode _parseAgentMode(Object? value) {
  if (value == null) return AgentMode.build;
  if (value is String) {
    final mode = AgentMode.values.asNameMap()[value];
    if (mode != null) return mode;
  }
  throw const FormatException('Invalid agent mode.');
}

/// The execution route selected in the composer.
class AgentSelection {
  /// Selects an execution route without holding any credentials.
  const new({
    required this.runtime,
    required this.model,
    this.effort,
    this.custom = false,
    this.mode = AgentMode.build,
  });

  /// Decodes a saved or transmitted execution selection.
  ///
  /// Missing optional fields default as documented on each field. Throws a
  /// [FormatException] if required fields are missing or mistyped, or name
  /// an unknown runtime or mode.
  factory fromJson(Map<String, Object?> json) => AgentSelection(
    runtime: _runtimeFromName(
      _requiredString(json, 'runtime', 'selection'),
      'selection',
    ),
    model: _requiredString(json, 'model', 'selection'),
    effort: _optionalString(json['effort'], 'selection effort'),
    custom: _optionalBool(json['custom'], 'selection custom'),
    mode: _parseAgentMode(json['mode']),
  );

  /// The process responsible for execution.
  final AgentRuntime runtime;

  /// The runtime's opaque model identifier.
  final String model;

  /// The selected reasoning level, or the runtime default.
  final String? effort;

  /// Whether the user added [model] by ID. The runtime's catalog does not
  /// list it, so it runs with the runtime's default reasoning level.
  final bool custom;

  /// Whether the next turn may edit the workspace or must only plan.
  final AgentMode mode;

  /// The stable connection/model key used by favorites.
  String get key => '${runtime.name}:$model';

  /// Returns a copy with the given fields replaced.
  ///
  /// Omit [effort] to keep the current value; pass `null` explicitly to
  /// clear it and fall back to the runtime default.
  AgentSelection copyWith({
    AgentRuntime? runtime,
    String? model,
    Object? effort = _unsetEffort,
    bool? custom,
    AgentMode? mode,
  }) => AgentSelection(
    runtime: runtime ?? this.runtime,
    model: model ?? this.model,
    effort: identical(effort, _unsetEffort) ? this.effort : effort as String?,
    custom: custom ?? this.custom,
    mode: mode ?? this.mode,
  );

  /// Encodes the selection without credentials.
  Map<String, Object?> toJson() => {
    'runtime': runtime.name,
    'model': model,
    if (effort != null) 'effort': effort,
    if (custom) 'custom': true,
    if (mode != AgentMode.build) 'mode': mode.name,
  };

  @override
  bool operator ==(Object other) =>
      other is AgentSelection &&
      other.runtime == runtime &&
      other.model == model &&
      other.effort == effort &&
      other.custom == custom &&
      other.mode == mode;

  @override
  int get hashCode => Object.hash(runtime, model, effort, custom, mode);

  @override
  String toString() =>
      'AgentSelection(runtime: ${runtime.name}, model: $model, '
      'effort: $effort, custom: $custom, mode: ${mode.name})';
}

/// Sentinel distinguishing "keep the current effort" from "clear it".
const _unsetEffort = Object();

/// A normalized event from a local coding session.
///
/// Known [type] values and their [data] payloads:
///
/// | Type | Payload |
/// | --- | --- |
/// | `text` | `delta` (String): streamed assistant text |
/// | `activity` | `message` (String): human-readable progress note |
/// | `approval` | `id` and `message` (Strings): resolve via `approve` |
/// | `usage` | `usedTokens` (int), optional `contextWindow` (int) |
/// | `title` | `title` (String) |
/// | `session` | `resumeId` (String): provider session to resume |
/// | `complete`, `interrupted`, `error` | `message` (String) |
///
/// Usage is the current context occupancy, including cached input and
/// output tokens. [type] is intentionally a plain [String]: unknown types
/// may be added over time and clients must ignore ones they do not know.
class AgentEvent {
  /// Creates a session-scoped runtime notification.
  const new({
    required this.sessionId,
    required this.type,
    this.data = const {},
  });

  /// Decodes a local helper notification.
  ///
  /// A missing `data` payload decodes as empty. Throws a [FormatException]
  /// if `sessionId`/`event` are missing or mistyped, or `data` is present
  /// but not a map.
  factory fromJson(Map<String, Object?> json) => AgentEvent(
    sessionId: _requiredString(json, 'sessionId', 'event'),
    type: _requiredString(json, 'event', 'event'),
    data: _requiredMap(json['data'] ?? const {}, 'event data'),
  );

  /// The application's local conversation identifier.
  final String sessionId;

  /// The normalized event discriminator. See the class docs for known
  /// values; unknown values must be ignored by clients.
  final String type;

  /// The event-specific payload. Keys depend on [type]; see class docs.
  final Map<String, Object?> data;

  /// Encodes this notification for local helper IPC.
  Map<String, Object?> toJson() => {
    'type': 'agent',
    'sessionId': sessionId,
    'event': type,
    'data': data,
  };

  @override
  bool operator ==(Object other) =>
      other is AgentEvent &&
      other.sessionId == sessionId &&
      other.type == type &&
      _mapEquals(other.data, data);

  @override
  int get hashCode => Object.hash(
    sessionId,
    type,
    Object.hashAllUnordered(
      data.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );

  /// Deliberately omits [data]: payloads can carry assistant text, which
  /// embedders should not leak into logs by accident.
  @override
  String toString() => 'AgentEvent(sessionId: $sessionId, type: $type)';
}

// ---------------------------------------------------------------------------
// JSON decoding helpers. IPC input is untrusted at the boundary, so every
// required field fails with a FormatException naming the context, never a
// raw TypeError from a cast.
// ---------------------------------------------------------------------------

String _requiredString(Map<String, Object?> json, String key, String context) {
  final value = json[key];
  if (value is String) return value;
  throw FormatException('Invalid $context: "$key" must be a string.');
}

bool _requiredBool(Map<String, Object?> json, String key, String context) {
  final value = json[key];
  if (value is bool) return value;
  throw FormatException('Invalid $context: "$key" must be a boolean.');
}

List<Object?> _requiredList(
  Map<String, Object?> json,
  String key,
  String context,
) {
  final value = json[key];
  if (value is List<Object?>) return value;
  if (value is List) return value.cast<Object?>();
  throw FormatException('Invalid $context: "$key" must be a list.');
}

Map<String, Object?> _requiredMap(Object? value, String context) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) return value.cast<String, Object?>();
  throw FormatException('Invalid $context: expected a JSON object.');
}

String? _optionalString(Object? value, String context) {
  if (value == null) return null;
  if (value is String) return value;
  throw FormatException('Invalid $context: expected a string or null.');
}

bool _optionalBool(Object? value, String context) {
  if (value == null) return false;
  if (value is bool) return value;
  throw FormatException('Invalid $context: expected a boolean or null.');
}

List<String> _stringList(Object? value, String context) {
  if (value == null) return const [];
  if (value is List<Object?> && value.every((item) => item is String)) {
    return List<String>.unmodifiable(value.cast<String>());
  }
  if (value is List && value.every((item) => item is String)) {
    return List<String>.unmodifiable(value.cast<String>());
  }
  throw FormatException('Invalid $context: expected a list of strings.');
}

AgentRuntime _runtimeFromName(String name, String context) {
  final runtime = AgentRuntime.values.asNameMap()[name];
  if (runtime == null) {
    throw FormatException('Invalid $context: unknown runtime "$name".');
  }
  return runtime;
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _mapEquals(Map<String, Object?> a, Map<String, Object?> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final key in a.keys) {
    if (!b.containsKey(key) || b[key] != a[key]) return false;
  }
  return true;
}
