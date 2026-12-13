/// Local coding runtimes. Authentication stays inside the official CLI.
library;

/// The ez_agent package version, reported to Codex during `initialize`.
/// Keep in sync with `version` in pubspec.yaml.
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
  factory fromJson(Map<String, Object?> json) => AgentModel(
    id: json['id']! as String,
    name: json['name']! as String,
    efforts: (json['efforts'] as List<Object?>? ?? const []).cast<String>(),
  );

  /// The provider's opaque model identifier.
  final String id;

  /// The user-facing model label.
  final String name;

  /// The reasoning levels accepted by this model.
  final List<String> efforts;

  /// Encodes the model for local helper IPC.
  Map<String, Object?> toJson() => {'id': id, 'name': name, 'efforts': efforts};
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
  factory fromJson(Map<String, Object?> json) => AgentCatalog(
    runtime: AgentRuntime.values.byName(json['runtime']! as String),
    models: [
      for (final model in json['models']! as List<Object?>)
        AgentModel.fromJson((model! as Map).cast<String, Object?>()),
    ],
    ready: json['ready']! as bool,
    message: json['message'] as String?,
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

/// A model ID the user may add by hand: one bounded token, never a flag.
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
  factory fromJson(Map<String, Object?> json) => AgentSelection(
    runtime: AgentRuntime.values.byName(json['runtime']! as String),
    model: json['model']! as String,
    effort: json['effort'] as String?,
    custom: json['custom'] == true,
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

  /// Returns a copy with a different mode for the next turn.
  AgentSelection copyWith({AgentMode? mode}) => AgentSelection(
    runtime: runtime,
    model: model,
    effort: effort,
    custom: custom,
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
}

/// A normalized event from a local coding session.
///
/// Types: text (delta), activity (message), approval (id, message), usage
/// (usedTokens, optional contextWindow), title (title), complete, interrupted,
/// error (message), and session (resumeId). Usage is the current context
/// occupancy, including cached input and output tokens. Unknown types may be
/// ignored by clients.
class AgentEvent {
  /// Creates a session-scoped runtime notification.
  const new({
    required this.sessionId,
    required this.type,
    this.data = const {},
  });

  /// Decodes a local helper notification.
  factory fromJson(Map<String, Object?> json) => AgentEvent(
    sessionId: json['sessionId']! as String,
    type: json['event']! as String,
    data: (json['data']! as Map).cast<String, Object?>(),
  );

  /// The application's local conversation identifier.
  final String sessionId;

  /// The normalized event discriminator.
  final String type;

  /// The event-specific payload.
  final Map<String, Object?> data;

  /// Encodes this notification for local helper IPC.
  Map<String, Object?> toJson() => {
    'type': 'agent',
    'sessionId': sessionId,
    'event': type,
    'data': data,
  };
}
