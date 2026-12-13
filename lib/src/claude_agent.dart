import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ez_agent/agents.dart';
import 'package:ez_agent/src/agent.dart';
import 'package:path/path.dart' as p;

/// Starts the official CLI with piped standard streams, without a shell.
typedef ClaudeProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
});

/// A root-scoped adapter for Claude Code's bidirectional stream-json protocol.
///
/// Authentication and permission rules remain with the installed CLI. A working
/// directory and permission modes are not an operating-system sandbox.
class ClaudeAgent implements LocalAgent {
  /// Creates an adapter without starting a model turn.
  ///
  /// [root] is the workspace the CLI runs in. [starter] exists for tests
  /// (inject a fake process); production code should leave it null.
  /// [executable] defaults to `claude.exe` on Windows and `claude`
  /// elsewhere. All timeouts must be positive.
  new({
    required String root,
    ClaudeProcessStarter? starter,
    String? executable,
    this.startupTimeout = const Duration(seconds: 45),
    this.discoveryTimeout = const Duration(seconds: 40),
    this.controlTimeout = const Duration(seconds: 10),
    this.turnTimeout = const Duration(minutes: 15),
    this.approvalTimeout = const Duration(minutes: 5),
    this.shutdownTimeout = const Duration(seconds: 2),
    this.maxLineBytes = 1024 * 1024,
    this.maxSessions = 8,
  }) : _root = p.normalize(p.absolute(root)),
       _starter = starter ?? _startProcess,
       _executable =
           executable ?? (Platform.isWindows ? 'claude.exe' : 'claude') {
    if (maxLineBytes < 256 || maxSessions < 1) {
      throw ArgumentError('Invalid Claude process limits.');
    }
    if ([
      startupTimeout,
      discoveryTimeout,
      controlTimeout,
      turnTimeout,
      approvalTimeout,
      shutdownTimeout,
    ].any((timeout) => timeout <= Duration.zero)) {
      throw ArgumentError('Claude timeouts must be positive.');
    }
    // Batch shims introduce cmd.exe expansion even with runInShell disabled.
    if (Platform.isWindows &&
        p.extension(_executable).toLowerCase() != '.exe') {
      throw ArgumentError('Claude requires a native executable on Windows.');
    }
  }

  /// Maximum time to start and initialize the CLI.
  final Duration startupTimeout;

  /// Maximum time to report authentication and the model catalog.
  final Duration discoveryTimeout;

  /// Maximum time to acknowledge a control request or flush a pipe write.
  final Duration controlTimeout;

  /// Maximum duration of a turn, including tool and permission waits.
  final Duration turnTimeout;

  /// Permission requests expire with a denial, never an implicit approval.
  final Duration approvalTimeout;

  /// Grace period before escalating subprocess termination.
  final Duration shutdownTimeout;

  /// Maximum size of one input or output JSONL record.
  final int maxLineBytes;

  /// Maximum simultaneous live sessions.
  final int maxSessions;

  final String _root;
  final String _executable;
  final ClaudeProcessStarter _starter;
  final _events = StreamController<AgentEvent>.broadcast();
  final _sessions = <String, _ClaudeSession>{};
  final _processes = <Process>{};
  final _pipes = <_ClaudePipe>{};
  AgentCatalog? _knownCatalog;
  Future<AgentCatalog>? _catalogFuture;
  Future<void>? _disposeFuture;
  bool _disposed = false;

  static final _uuid = RegExp(
    '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
    r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );
  static final _toolName = RegExp(r'^[a-zA-Z0-9_-]{1,160}$');
  static const _arguments = [
    '-p',
    '--input-format',
    'stream-json',
    '--output-format',
    'stream-json',
    '--verbose',
    '--include-partial-messages',
    '--permission-prompt-tool=stdio',
  ];

  @override
  Stream<AgentEvent> get events => _events.stream;

  @override
  Future<AgentCatalog> catalog() {
    _checkOpen();
    return _catalogFuture ??= _discover()
        .then((catalog) => _knownCatalog = catalog)
        .whenComplete(() {
          _catalogFuture = null;
        });
  }

  /// Reads login status and initializes stream-json concurrently. The
  /// discovery pipe shuts down in the background; dispose() still awaits it.
  Future<AgentCatalog> _discover() async {
    final auth = _spawn(['auth', 'status', '--json']);
    final opening = _openPipe(AgentAccess.ask);
    final initialized = opening.then(
      (pipe) =>
          pipe.request({'subtype': 'initialize'}, timeout: startupTimeout),
    )..ignore();
    try {
      return await _inspect(auth.then(_authenticated), initialized).timeout(
        discoveryTimeout,
        onTimeout: () {
          unawaited(auth.then(_stop, onError: (Object _) {}));
          return _unavailable(
            'Claude Code did not report its models in time. '
            'Check the official CLI installation and login.',
          );
        },
      );
    } finally {
      unawaited(opening.then(_release, onError: (Object _) {}));
    }
  }

  Future<AgentCatalog> _inspect(
    Future<bool> authenticated,
    Future<Map<String, Object?>> initialized,
  ) async {
    var failure =
        'Claude Code authentication status could not be read. '
        'Check the official CLI installation and login.';
    try {
      if (!await authenticated) {
        return _unavailable('Sign in with the official Claude Code CLI first.');
      }
      failure =
          'Claude Code stream-json initialization is unavailable. '
          'Check the installed CLI and its startup configuration.';
      final result = await initialized;
      failure = 'Claude Code did not confirm manual permissions.';
      if (!_confirms(result, AgentAccess.ask, AgentMode.build)) {
        throw StateError(failure);
      }
      failure = 'Claude Code returned an unsupported model catalog schema.';
      final models = _models(result['models']);
      if (models.isEmpty) {
        return _unavailable(
          'Claude Code did not expose a supported model list.',
        );
      }
      return AgentCatalog(
        runtime: AgentRuntime.claude,
        models: List.unmodifiable(models),
        ready: true,
      );
    } on Object {
      return _unavailable(failure);
    }
  }

  AgentCatalog _unavailable(String message) => AgentCatalog(
    runtime: AgentRuntime.claude,
    models: const [],
    ready: false,
    message: message,
  );

  List<AgentModel> _models(Object? value) {
    if (value is! List || value.length > 256) {
      throw const FormatException('Unsupported model catalog.');
    }
    final result = <AgentModel>[];
    final ids = <String>{};
    for (final entry in value) {
      final model = _object(entry);
      final id = model?['value'];
      final name = model?['displayName'];
      if (id is! String ||
          id.isEmpty ||
          id.length > 256 ||
          name is! String ||
          name.isEmpty ||
          name.length > 256 ||
          !ids.add(id)) {
        throw const FormatException('Unsupported model catalog.');
      }
      final levels = model!['supportedEffortLevels'];
      if (levels != null &&
          (levels is! List ||
              levels.length > 16 ||
              levels.any(
                (level) =>
                    level is! String ||
                    !const {
                      'low',
                      'medium',
                      'high',
                      'xhigh',
                      'max',
                    }.contains(level),
              ))) {
        throw const FormatException('Unsupported effort catalog.');
      }
      result.add(
        AgentModel(
          id: id,
          name: name,
          efforts: model['supportsEffort'] == true && levels is List
              ? List<String>.unmodifiable(levels.cast<String>())
              : const [],
        ),
      );
    }
    return result;
  }

  Future<bool> _authenticated(Process process) async {
    final bytes = BytesBuilder(copy: false);
    final done = Completer<bool>();
    final stderr = process.stderr.listen((_) {}, onError: (Object _) {});
    final stdout = process.stdout.listen(
      (chunk) {
        if (bytes.length + chunk.length > 64 * 1024) {
          if (!done.isCompleted) done.complete(false);
          process.kill();
        } else {
          bytes.add(chunk);
        }
      },
      onError: (Object _) {
        if (!done.isCompleted) done.complete(false);
      },
      onDone: () {
        if (done.isCompleted) return;
        try {
          done.complete(
            _object(jsonDecode(utf8.decode(bytes.takeBytes())))?['loggedIn'] ==
                true,
          );
        } on Object {
          done.complete(false);
        }
      },
    );
    try {
      await process.stdin.close().timeout(controlTimeout);
      final authenticated = await done.future.timeout(startupTimeout);
      final code = await process.exitCode.timeout(startupTimeout);
      return authenticated && code == 0;
    } finally {
      await _stop(process);
      await stdout.cancel();
      await stderr.cancel();
    }
  }

  @override
  Future<void> send(
    String sessionId,
    String prompt,
    AgentSelection selection, {
    String? resumeId,
    AgentAccess access = AgentAccess.ask,
  }) async {
    _checkOpen();
    if (sessionId.isEmpty ||
        sessionId.length > 256 ||
        prompt.trim().isEmpty ||
        utf8.encode(prompt).length > maxLineBytes ~/ 2 ||
        selection.runtime != AgentRuntime.claude ||
        (resumeId != null && !_uuid.hasMatch(resumeId))) {
      throw ArgumentError('Invalid Claude turn.');
    }
    var session = _sessions[sessionId];
    Future<void>? previousClose;
    if (session?.busy ?? false) {
      throw StateError('Claude already has an active turn for this session.');
    }
    if (session != null &&
        (session.selection.model != selection.model ||
            session.selection.effort != selection.effort ||
            session.access != access)) {
      resumeId ??= session.resumeId;
      if (resumeId == null) {
        throw StateError('Claude has not supplied a resumable session yet.');
      }
      previousClose = _close(session);
      session = null;
    }
    if (session != null && resumeId != null && session.resumeId != resumeId) {
      throw StateError(
        'Claude session does not match the requested resume ID.',
      );
    }
    if (session == null) {
      if (_sessions.length >= maxSessions) {
        throw StateError('Too many live Claude sessions.');
      }
      session = _ClaudeSession(sessionId, selection, access, resumeId);
      _sessions[sessionId] = session;
    }
    final current = session;
    current.turnGeneration++;
    current
      ..busy = true
      ..interrupting = false
      ..textSeen = false
      ..thinkingSeen = false
      ..partialText = false
      ..fallbackUsedTokens = null
      ..messageIds.clear()
      ..timer = Timer(turnTimeout, () {
        _fail(
          current,
          'Claude timed out; tool side effects may have occurred.',
        );
      });
    try {
      await previousClose;
      final catalog = _knownCatalog ?? await this.catalog();
      if (!catalog.ready) {
        throw StateError(catalog.message ?? 'Claude is not ready.');
      }
      final models = catalog.models.where((m) => m.id == selection.model);
      if (selection.custom
          ? selection.effort != null || !customModelId.hasMatch(selection.model)
          : models.isEmpty ||
                (selection.effort != null &&
                    !models.first.efforts.contains(selection.effort))) {
        throw ArgumentError('Claude model or effort is not available.');
      }
      _checkSession(current);
      if (current.pipe == null) {
        final pipe = await _openPipe(
          access,
          mode: selection.mode,
          extraArguments: [
            '--model=${selection.model}',
            if (selection.effort != null) '--effort=${selection.effort}',
            if (resumeId != null) '--resume=$resumeId',
            if (selection.mode == AgentMode.plan) ...[
              '--disallowedTools',
              'EnterPlanMode',
            ],
          ],
          onMessage: (message) => _message(current, message),
          onFailure: () => _fail(
            current,
            'Claude disconnected; tool side effects may have occurred.',
          ),
        );
        if (current.closed) {
          await pipe.close();
          _pipes.remove(pipe);
          throw StateError('Claude session was closed.');
        }
        current.pipe = pipe;
        final initialized = await pipe.request({
          'subtype': 'initialize',
        }, timeout: startupTimeout);
        if (!_confirms(initialized, access, selection.mode)) {
          final label = selection.mode == AgentMode.plan
              ? 'Plan mode'
              : switch (access) {
                  AgentAccess.full => 'full access',
                  AgentAccess.modified => 'automatic edits',
                  AgentAccess.ask => 'manual approvals',
                };
          _fail(
            current,
            'Claude Code did not accept $label. '
            'Check its permission settings.',
          );
          throw StateError('Claude did not confirm the permission mode.');
        }
      }
      _checkSession(current);
      final acknowledged = await current.pipe!.request({
        'subtype': 'set_permission_mode',
        'mode': _mode(access, selection.mode),
      });
      _checkSession(current);
      if (!_confirms(acknowledged, access, selection.mode)) {
        throw StateError('Claude did not confirm the permission mode.');
      }
      unawaited(_requestContextUsage(current));
      await current.pipe!.write({
        'type': 'user',
        'message': {'role': 'user', 'content': prompt},
        'parent_tool_use_id': null,
        'session_id': current.resumeId ?? '',
      });
      _checkSession(current);
    } on Object {
      _fail(current, 'Claude could not accept the turn.');
      rethrow;
    }
  }

  void _checkSession(_ClaudeSession session) {
    _checkOpen();
    if (session.closed || session.interrupting) {
      throw StateError('Claude session was closed or interrupted.');
    }
  }

  void _message(_ClaudeSession session, Map<String, Object?> message) {
    if (session.closed) return;
    final resumeId = message['session_id'];
    if (resumeId is String &&
        _uuid.hasMatch(resumeId) &&
        resumeId != session.resumeId) {
      session.resumeId = resumeId;
      _emit(session, 'session', {'resumeId': resumeId});
    }
    switch (message['type']) {
      case 'control_request':
        _permission(session, message);
      case 'control_cancel_request':
        session.permissions.remove(message['request_id'])?.timer.cancel();
      case 'stream_event':
        if (!session.busy || message['parent_tool_use_id'] != null) return;
        final event = _object(message['event']);
        if (event?['type'] == 'message_start') {
          session.partialText = false;
        }
        final delta = _object(event?['delta']);
        if (delta?['type'] == 'text_delta' && delta?['text'] is String) {
          session.partialText = true;
          _text(session, delta!['text']! as String);
        } else if (delta?['type'] == 'thinking_delta' &&
            !session.thinkingSeen) {
          session.thinkingSeen = true;
          _emit(session, 'activity', {'message': 'Claude is thinking.'});
        }
      case 'assistant':
        if (!session.busy || message['parent_tool_use_id'] != null) return;
        final assistant = _object(message['message']);
        final id = assistant?['id'];
        if (id is String) {
          if (!session.messageIds.add(id)) return;
          if (session.messageIds.length > 4096) {
            _fail(session, 'Claude exceeded the turn message limit.');
            return;
          }
        }
        final content = assistant?['content'];
        if (content is List) {
          for (final block in content) {
            final data = _object(block);
            if (data?['type'] == 'text' &&
                data?['text'] is String &&
                !session.partialText) {
              _text(session, data!['text']! as String);
            } else if (data?['type'] == 'tool_use') {
              _emit(session, 'activity', {
                'message': 'Claude is using ${_safeTool(data?['name'])}.',
              });
            }
          }
        }
        session
          ..partialText = false
          ..fallbackUsedTokens = _usedTokens(assistant?['usage']);
        unawaited(_requestContextUsage(session));
      case 'system':
        if (message['subtype'] == 'session_title_changed') {
          final title = _cleanTitle(message['title']);
          if (title != null) _emit(session, 'title', {'title': title});
        } else if (session.busy && message['subtype'] == 'compact_boundary') {
          session.fallbackUsedTokens = null;
          unawaited(_requestContextUsage(session));
        }
      case 'tool_progress':
        if (session.busy) {
          _emit(session, 'activity', {
            'message': 'Claude is using ${_safeTool(message['tool_name'])}.',
          });
        }
      case 'result':
        if (!session.busy) return;
        _cacheContextWindow(session, message['modelUsage']);
        unawaited(_finishResult(session, message));
    }
  }

  Future<void> _finishResult(
    _ClaudeSession session,
    Map<String, Object?> message,
  ) async {
    final turn = session.turnGeneration;
    final request = _requestContextUsage(session);
    if (request != null) await request;
    if (!_isCurrentContextTurn(session, turn)) return;
    if (session.interrupting) {
      _finish(session, 'interrupted', 'Claude was interrupted.');
    } else if (message['is_error'] == true || message['subtype'] != 'success') {
      _finish(
        session,
        'error',
        'Claude could not complete the turn. '
            'Check authentication and limits in the official CLI.',
      );
    } else {
      if (!session.textSeen && message['result'] is String) {
        _text(session, message['result']! as String);
      }
      _finish(session, 'complete', 'Claude completed the turn.');
    }
    unawaited(_requestTitle(session));
  }

  Future<void> _requestTitle(_ClaudeSession session) async {
    if (session.titleRequested || session.closed || session.pipe == null) {
      return;
    }
    session.titleRequested = true;
    try {
      final response = await session.pipe!.request({
        'subtype': 'generate_session_title',
        'description': '',
        'persist': true,
      });
      if (session.closed) return;
      final title = _cleanTitle(response['title']);
      if (title != null) {
        _emit(session, 'title', {'title': title});
      }
    } on Object {
      // Title retrieval is optional and must never fail the conversation turn.
    }
  }

  bool _isCurrentContextTurn(_ClaudeSession session, int turn) =>
      !session.closed && session.busy && session.turnGeneration == turn;

  Future<void>? _requestContextUsage(_ClaudeSession session) {
    if (!session.busy || session.closed) return null;
    final pending = session.contextUsageRequest;
    if (pending != null) return pending;
    final turn = session.turnGeneration;
    final request = _readContextUsage(session, turn);
    session.contextUsageRequest = request;
    unawaited(
      request.whenComplete(() {
        if (identical(session.contextUsageRequest, request)) {
          session.contextUsageRequest = null;
        }
      }),
    );
    return request;
  }

  Future<void> _readContextUsage(_ClaudeSession session, int turn) async {
    try {
      final response = await session.pipe!.request({
        'subtype': 'get_context_usage',
        'detail': 'summary',
      });
      if (!_isCurrentContextTurn(session, turn)) return;
      final totalTokens = _nonNegativeInt(response['totalTokens']);
      final maxTokens = _positiveInt(response['maxTokens']);
      if (totalTokens == null || maxTokens == null) {
        _emitFallbackUsage(session);
        return;
      }
      session
        ..contextWindow = maxTokens
        ..contextWindowFromControl = true
        ..fallbackUsedTokens = null;
      _emit(session, 'usage', {
        'usedTokens': totalTokens,
        'contextWindow': maxTokens,
      });
    } on Object {
      if (!_isCurrentContextTurn(session, turn)) return;
      _emitFallbackUsage(session);
    }
  }

  void _emitFallbackUsage(_ClaudeSession session) {
    final usedTokens = session.fallbackUsedTokens;
    if (usedTokens == null) return;
    session.fallbackUsedTokens = null;
    _emitUsage(session, usedTokens);
  }

  void _cacheContextWindow(_ClaudeSession session, Object? value) {
    if (session.contextWindowFromControl || !session.busy) return;
    final modelUsage = _object(value);
    if (modelUsage == null) return;
    final active = modelUsage.containsKey(session.selection.model)
        ? _object(modelUsage[session.selection.model])
        : modelUsage.length == 1
        ? _object(modelUsage.values.single)
        : null;
    final contextWindow = _positiveInt(active?['contextWindow']);
    if (contextWindow != null) session.contextWindow = contextWindow;
  }

  void _emitUsage(_ClaudeSession session, int? usedTokens) {
    if (usedTokens == null) return;
    _emit(session, 'usage', {
      'usedTokens': usedTokens,
      'contextWindow': ?session.contextWindow,
    });
  }

  void _text(_ClaudeSession session, String delta) {
    if (delta.isEmpty) return;
    session.textSeen = true;
    _emit(session, 'text', {'delta': delta});
  }

  String _safeTool(Object? name) =>
      name is String && _toolName.hasMatch(name) ? name : 'a tool';

  String? _cleanTitle(Object? value) {
    if (value is! String) return null;
    final cleaned = value
        .replaceAll(
          RegExp(
            r'[\x00-\x1F\x7F-\x9F\u200B-\u200F\u202A-\u202E\u2060-\u206F\uFEFF]',
          ),
          ' ',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return null;
    return String.fromCharCodes(cleaned.runes.take(200));
  }

  void _permission(_ClaudeSession session, Map<String, Object?> message) {
    final id = message['request_id'];
    if (id is! String || id.isEmpty || id.length > 256) {
      _fail(session, 'Claude sent an invalid control request.');
      return;
    }
    if (session.permissions.containsKey(id)) return;
    final request = _object(message['request']);
    final input = _object(request?['input']);
    final tool = request?['tool_name'];
    if (!session.busy ||
        session.interrupting ||
        request?['subtype'] != 'can_use_tool' ||
        input == null ||
        tool is! String ||
        !_toolName.hasMatch(tool) ||
        const {
          'AskUserQuestion',
          'EnterPlanMode',
          'ExitPlanMode',
          'EnterWorktree',
          'ExitWorktree',
        }.contains(tool) ||
        request?['blocked_path'] != null ||
        session.permissions.length >= 32) {
      _respond(
        session,
        id,
        request?['subtype'] == 'can_use_tool'
            ? {'behavior': 'deny', 'message': 'This request is not supported.'}
            : null,
      );
      return;
    }
    final timer = Timer(approvalTimeout, () {
      if (session.permissions.remove(id) == null) return;
      _respond(session, id, {
        'behavior': 'deny',
        'message': 'The permission request expired.',
      });
      _emit(session, 'activity', {
        'message': 'Claude permission request expired and was denied.',
      });
    });
    session.permissions[id] = _ClaudePermission(input, timer);
    _emit(session, 'approval', {
      'id': id,
      'message': 'Allow Claude to use $tool for this request?',
    });
  }

  void _respond(
    _ClaudeSession session,
    String id,
    Map<String, Object?>? response,
  ) {
    final pipe = session.pipe;
    if (pipe == null || session.closed) return;
    unawaited(
      pipe.respond(id, response).catchError((Object _) {
        _fail(session, 'Claude permission response could not be delivered.');
      }),
    );
  }

  @override
  Future<void> approve(
    String sessionId,
    String requestId, {
    required bool allow,
  }) async {
    _checkOpen();
    final session = _sessions[sessionId];
    final permission = session?.permissions.remove(requestId);
    if (session == null || permission == null || session.closed) {
      throw StateError('Claude permission request is no longer pending.');
    }
    permission.timer.cancel();
    try {
      await session.pipe!.respond(
        requestId,
        allow
            ? {'behavior': 'allow', 'updatedInput': permission.input}
            : {'behavior': 'deny', 'message': 'The user denied this request.'},
      );
    } on Object {
      _fail(session, 'Claude permission response could not be delivered.');
      rethrow;
    }
  }

  @override
  Future<void> interrupt(String sessionId) async {
    _checkOpen();
    final session = _sessions[sessionId];
    if (session == null || !session.busy || session.interrupting) return;
    session.interrupting = true;
    try {
      await session.pipe?.request({'subtype': 'interrupt'});
    } on Object {
      // A lost acknowledgement cannot establish whether tool effects occurred.
    } finally {
      _finish(
        session,
        'interrupted',
        'Claude was interrupted; tool side effects may have occurred.',
      );
      await _close(session);
    }
  }

  @override
  Future<void> closeSession(String sessionId) async {
    final session = _sessions[sessionId];
    if (session == null) return;
    _finish(
      session,
      'interrupted',
      'Claude session closed; tool side effects may have occurred.',
    );
    await _close(session);
  }

  void _finish(_ClaudeSession session, String type, String message) {
    if (!session.busy || session.closed) return;
    session
      ..busy = false
      ..timer?.cancel();
    for (final entry in session.permissions.entries) {
      entry.value.timer.cancel();
      _respond(session, entry.key, {
        'behavior': 'deny',
        'message': 'The turn has ended.',
      });
    }
    session.permissions.clear();
    _emit(session, type, {'message': message});
  }

  void _fail(_ClaudeSession session, String message) {
    _finish(session, 'error', message);
    unawaited(_close(session));
  }

  Future<void> _close(_ClaudeSession session) async {
    session
      ..closed = true
      ..timer?.cancel();
    for (final permission in session.permissions.values) {
      permission.timer.cancel();
    }
    session.permissions.clear();
    if (identical(_sessions[session.id], session)) {
      _sessions.remove(session.id);
    }
    await session.pipe?.close();
    _pipes.remove(session.pipe);
  }

  void _emit(_ClaudeSession session, String type, Map<String, Object?> data) {
    if (_disposed || _events.isClosed) return;
    _events.add(AgentEvent(sessionId: session.id, type: type, data: data));
  }

  void _checkOpen() {
    if (_disposed) throw StateError('Claude adapter is disposed.');
  }

  static String _mode(AgentAccess access, AgentMode mode) => switch (mode) {
    AgentMode.plan => 'plan',
    AgentMode.build => switch (access) {
      AgentAccess.full => 'bypassPermissions',
      AgentAccess.modified => 'acceptEdits',
      AgentAccess.ask => 'manual',
    },
  };

  /// `manual` is reported as `default` since Claude Code 2.1.302; both send
  /// every gated call to the permission prompt tool.
  static bool _confirms(
    Map<String, Object?> response,
    AgentAccess access,
    AgentMode mode,
  ) {
    final actual = response['current_permission_mode'] ?? response['mode'];
    return actual == _mode(access, mode) ||
        (mode == AgentMode.build &&
            access == AgentAccess.ask &&
            actual == 'default');
  }

  Future<Process> _spawn(List<String> arguments) async {
    _checkOpen();
    var expired = false;
    final pending =
        _starter(
          _executable,
          List.unmodifiable(arguments),
          workingDirectory: _root,
        ).then((process) {
          _processes.add(process);
          if (expired || _disposed) unawaited(_stop(process));
          return process;
        });
    try {
      final process = await pending.timeout(startupTimeout);
      _checkOpen();
      return process;
    } on Object {
      expired = true;
      throw StateError('Claude process could not be started.');
    }
  }

  Future<_ClaudePipe> _openPipe(
    AgentAccess access, {
    AgentMode mode = AgentMode.build,
    List<String> extraArguments = const [],
    void Function(Map<String, Object?>)? onMessage,
    void Function()? onFailure,
  }) async {
    final process = await _spawn([
      ..._arguments,
      '--permission-mode',
      _mode(access, mode),
      if (mode == AgentMode.plan && access == AgentAccess.full)
        '--allow-dangerously-skip-permissions',
      ...extraArguments,
    ]);
    final pipe = _ClaudePipe(
      process,
      maxLineBytes: maxLineBytes,
      timeout: controlTimeout,
      stop: () => _stop(process),
      onMessage: onMessage,
      onFailure: onFailure,
    );
    _pipes.add(pipe);
    return pipe;
  }

  void _release(_ClaudePipe pipe) => unawaited(
    pipe
        .close()
        .whenComplete(() => _pipes.remove(pipe))
        .catchError((Object _) {}),
  );

  Future<void> _stop(Process process) async {
    try {
      unawaited(process.stdin.close().catchError((Object _) {}));
      try {
        await process.exitCode.timeout(shutdownTimeout);
      } on TimeoutException {
        process.kill();
        try {
          await process.exitCode.timeout(shutdownTimeout);
        } on TimeoutException {
          process.kill(ProcessSignal.sigkill);
          await process.exitCode.timeout(shutdownTimeout);
        }
      }
    } on Object {
      process.kill();
    } finally {
      _processes.remove(process);
    }
  }

  @override
  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    await Future.wait([
      for (final session in _sessions.values.toList()) _close(session),
      for (final pipe in _pipes.toList()) pipe.close(),
      for (final process in _processes.toList()) _stop(process),
    ]);
    _pipes.clear();
    await _events.close();
  }

  static Future<Process> _startProcess(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  }) => Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    // Explicit: vendor CLIs must never run through a shell.
    // ignore: avoid_redundant_argument_values
    runInShell: false,
  );
}

Map<String, Object?>? _object(Object? value) =>
    value is Map<String, Object?> ? value : null;

int? _nonNegativeInt(Object? value) =>
    value is int && value >= 0 ? value : null;

int? _positiveInt(Object? value) => value is int && value > 0 ? value : null;

int? _usedTokens(Object? value) {
  final usage = _object(value);
  if (usage == null) return null;
  final input = _nonNegativeInt(usage['input_tokens']);
  final cacheCreation = usage['cache_creation_input_tokens'] == null
      ? 0
      : _nonNegativeInt(usage['cache_creation_input_tokens']);
  final cacheRead = usage['cache_read_input_tokens'] == null
      ? 0
      : _nonNegativeInt(usage['cache_read_input_tokens']);
  final output = _nonNegativeInt(usage['output_tokens']);
  if (input == null ||
      cacheCreation == null ||
      cacheRead == null ||
      output == null) {
    return null;
  }
  return input + cacheCreation + cacheRead + output;
}

class _ClaudeSession {
  new(this.id, this.selection, this.access, this.resumeId);

  final String id;
  final AgentSelection selection;
  final AgentAccess access;
  final permissions = <String, _ClaudePermission>{};
  final messageIds = <String>{};
  String? resumeId;
  int? contextWindow;
  bool contextWindowFromControl = false;
  bool titleRequested = false;
  int? fallbackUsedTokens;
  Future<void>? contextUsageRequest;
  int turnGeneration = 0;
  _ClaudePipe? pipe;
  Timer? timer;
  bool busy = false;
  bool closed = false;
  bool interrupting = false;
  bool textSeen = false;
  bool partialText = false;
  bool thinkingSeen = false;
}

class _ClaudePermission {
  new(this.input, this.timer);

  final Map<String, Object?> input;
  final Timer timer;
}

/// Wire schema follows the official Agent SDK's Query and subprocess transport.
/// supportedModels() reads initialize.response.models, not a separate RPC.
class _ClaudePipe {
  new(
    this.process, {
    required this.maxLineBytes,
    required this.timeout,
    required this.stop,
    this.onMessage,
    this.onFailure,
  }) {
    _stdout = process.stdout.listen(
      _bytes,
      onError: (Object _) => _fail(),
      onDone: () {
        if (_buffer.isNotEmpty) _fail();
        if (!_closed) _fail();
      },
    );
    _stderr = process.stderr.listen((_) {}, onError: (Object _) {});
    unawaited(
      process.stdin.done.then<void>((_) {}, onError: (Object _) => _fail()),
    );
    unawaited(
      process.exitCode.then<void>((_) {
        // stdout must drain before deciding which turn ended.
        if (!_closed) _eofTimer = Timer(timeout, _fail);
      }, onError: (Object _) => _fail()),
    );
  }

  final Process process;
  final int maxLineBytes;
  final Duration timeout;
  final Future<void> Function() stop;
  final void Function(Map<String, Object?>)? onMessage;
  final void Function()? onFailure;
  final _pending = <String, Completer<Map<String, Object?>>>{};
  final _buffer = <int>[];
  late final StreamSubscription<List<int>> _stdout;
  late final StreamSubscription<List<int>> _stderr;
  Future<void> _writes = Future.value();
  Future<void>? _closeFuture;
  Timer? _eofTimer;
  int _nextId = 0;
  int _queuedWrites = 0;
  bool _closed = false;

  void _bytes(List<int> bytes) {
    if (_closed) return;
    for (final byte in bytes) {
      if (byte == 10) {
        if (_buffer.isEmpty) continue;
        try {
          final message = _object(jsonDecode(utf8.decode(_buffer)));
          _buffer.clear();
          if (message == null) throw const FormatException();
          _message(message);
        } on Object {
          _fail();
        }
        if (_closed) return;
      } else {
        if (_buffer.length >= maxLineBytes) {
          _fail();
          return;
        }
        _buffer.add(byte);
      }
    }
  }

  void _message(Map<String, Object?> message) {
    if (message['type'] == 'control_response') {
      final response = _object(message['response']);
      final pending = _pending.remove(response?['request_id']);
      if (pending == null) return;
      final payload = _object(response?['response']);
      if (response?['subtype'] != 'success' ||
          (response?['response'] != null && payload == null)) {
        pending.completeError(StateError('Claude rejected a control request.'));
      } else {
        pending.complete(payload ?? const {});
        for (final field in const [
          'pending_permission_requests',
          'pending_user_dialog_requests',
          'pending_elicitation_requests',
        ]) {
          final requests = response?[field];
          if (requests is List) {
            if (requests.length > 32) {
              _fail();
              return;
            }
            for (final request in requests) {
              final object = _object(request);
              if (object == null) {
                _fail();
                return;
              }
              _message(object);
            }
          }
        }
      }
    } else if (message['type'] == 'control_request' && onMessage == null) {
      final id = message['request_id'];
      if (id is! String || id.isEmpty || id.length > 256) {
        _fail();
      } else {
        final permission =
            _object(message['request'])?['subtype'] == 'can_use_tool';
        unawaited(
          respond(
            id,
            permission
                ? {'behavior': 'deny', 'message': 'No turn is active.'}
                : null,
          ).catchError((Object _) => _fail()),
        );
      }
    } else {
      onMessage?.call(message);
    }
  }

  Future<Map<String, Object?>> request(
    Map<String, Object?> request, {
    Duration? timeout,
  }) async {
    if (_closed || _pending.length >= 8) {
      throw StateError('Claude control channel is unavailable.');
    }
    final id = 'binary_${++_nextId}';
    final completer = Completer<Map<String, Object?>>();
    _pending[id] = completer;
    // Attach the error handler before writing: the child can exit mid-flush.
    final response = completer.future.timeout(timeout ?? this.timeout);
    unawaited(
      write({'type': 'control_request', 'request_id': id, 'request': request})
          .catchError((Object _) {
            if (!completer.isCompleted) {
              completer.completeError(StateError('Claude pipe write failed.'));
            }
          }),
    );
    try {
      return await response;
    } finally {
      _pending.remove(id);
    }
  }

  Future<void> respond(String id, Map<String, Object?>? response) => write({
    'type': 'control_response',
    'response': {
      'subtype': response == null ? 'error' : 'success',
      'request_id': id,
      if (response == null)
        'error': 'Unsupported control request.'
      else
        'response': response,
    },
  });

  Future<void> write(Map<String, Object?> message) {
    if (_closed || _queuedWrites >= 64) {
      return Future.error(StateError('Claude input is unavailable.'));
    }
    final encoded = utf8.encode('${jsonEncode(message)}\n');
    if (encoded.length > maxLineBytes) {
      return Future.error(StateError('Claude input exceeded the JSONL limit.'));
    }
    _queuedWrites++;
    final next = _writes.then((_) async {
      if (_closed) throw StateError('Claude input is closed.');
      process.stdin.add(encoded);
      await process.stdin.flush().timeout(timeout);
    });
    _writes = next.then<void>((_) {}, onError: (Object _) => _fail());
    return next.whenComplete(() => _queuedWrites--);
  }

  void _fail() {
    if (_closed) return;
    onFailure?.call();
    unawaited(close());
  }

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closed = true;
    _eofTimer?.cancel();
    for (final pending in _pending.values) {
      if (!pending.isCompleted) {
        pending.completeError(StateError('Claude control channel closed.'));
      }
    }
    _pending.clear();
    _buffer.clear();
    await stop();
    await _stdout.cancel();
    await _stderr.cancel();
  }
}
