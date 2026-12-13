import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ez_agent/agents.dart';
import 'package:ez_agent/src/agent.dart';
import 'package:path/path.dart' as p;

/// Starts the official CLI with piped standard streams, without a shell.
typedef CodexProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
});

/// A local Codex app-server client. Credentials remain owned by Codex.
class CodexAgent({
  required String root,
  String? executable,
  CodexProcessStarter? startProcess,
  Duration rpcTimeout = const Duration(seconds: 30),
  Duration discoveryTimeout = const Duration(seconds: 40),
}) implements LocalAgent {
  /// Creates a client without starting a model turn.
  ///
  /// [root] is the workspace the CLI runs in. [executable] defaults to
  /// `codex.exe` on Windows and `codex` elsewhere. [startProcess] exists
  /// for tests (inject a fake process); production code should leave it
  /// null. Both timeouts must be positive.
  this {
    if (rpcTimeout <= Duration.zero || discoveryTimeout <= Duration.zero) {
      throw ArgumentError('Codex timeouts must be positive.');
    }
    // Batch shims introduce cmd.exe expansion even with runInShell disabled.
    if (Platform.isWindows &&
        p.extension(_executable).toLowerCase() != '.exe') {
      throw ArgumentError('Codex requires a native executable on Windows.');
    }
  }

  final String _root = root;
  final String _executable =
      executable ?? (Platform.isWindows ? 'codex.exe' : 'codex');
  final Duration _timeout = rpcTimeout;
  final Duration _discoveryTimeout = discoveryTimeout;
  final CodexProcessStarter _startProcess = startProcess ?? _startCodex;
  final _events = StreamController<AgentEvent>.broadcast();
  final _sessions = <String, _CodexSession>{};
  final _threads = <String, _CodexSession>{};
  final _stopping = <Future<void>>{};
  Future<_CodexRpc>? _opening;
  _CodexRpc? _rpc;
  AgentCatalog? _catalog;
  bool _disposed = false;

  @override
  Stream<AgentEvent> get events => _events.stream;

  /// Keeps the last ready result for turns until its connection fails.
  @override
  Future<AgentCatalog> catalog() async {
    final clock = Stopwatch()..start();
    try {
      final (catalog, rpc) = await _discover(clock)
          .timeout(_discoveryTimeout, onTimeout: () => throw _lateCatalog);
      _catalog = catalog.ready && identical(_rpc, rpc) ? catalog : null;
      return catalog;
    } on Object catch (error) {
      _catalog = null;
      return AgentCatalog(
        runtime: AgentRuntime.codex,
        models: const [],
        ready: false,
        message: _message(error),
      );
    }
  }

  Future<(AgentCatalog, _CodexRpc)> _discover(Stopwatch clock) async {
    final rpc = await _connect();
    final account = await rpc.request('account/read', {'refreshToken': false});
    if (account['requiresOpenaiAuth'] != false && account['account'] == null) {
      return (
        const AgentCatalog(
          runtime: AgentRuntime.codex,
          models: [],
          ready: false,
          message: 'Sign in with codex login, then refresh.',
        ),
        rpc,
      );
    }
    final models = <AgentModel>[];
    final cursors = <String>{};
    String? cursor;
    do {
      // Stop paging once the caller has been answered.
      if (clock.elapsed >= _discoveryTimeout) throw _lateCatalog;
      final page = await rpc.request('model/list', {
        'limit': 100,
        'includeHidden': false,
        'cursor': ?cursor,
      });
      final data = page['data'];
      if (data is! List || data.length > 100) throw const FormatException();
      for (final value in data) {
        final model = _object(value);
        if (model['hidden'] == true) continue;
        final efforts = model['supportedReasoningEfforts'];
        if (efforts is! List) throw const FormatException();
        models.add(
          AgentModel(
            id: _string(model['model']),
            name: _string(model['displayName']),
            efforts: [
              for (final effort in efforts)
                _string(_object(effort)['reasoningEffort']),
            ],
          ),
        );
      }
      cursor = page['nextCursor'] as String?;
      if (cursor != null && (!cursors.add(cursor) || cursors.length >= 20)) {
        throw const FormatException();
      }
    } while (cursor != null);
    return (
      AgentCatalog(
        runtime: AgentRuntime.codex,
        models: List.unmodifiable(models),
        ready: models.isNotEmpty,
        message: models.isEmpty ? 'Codex returned no available models.' : null,
      ),
      rpc,
    );
  }

  @override
  Future<void> send(
    String sessionId,
    String prompt,
    AgentSelection selection, {
    String? resumeId,
    AgentAccess access = AgentAccess.ask,
  }) async {
    if (_disposed) throw StateError('Codex is disposed.');
    if (selection.runtime != AgentRuntime.codex ||
        sessionId.isEmpty ||
        sessionId.length > 200 ||
        prompt.length > 256 * 1024 ||
        prompt.trim().isEmpty ||
        utf8.encode(prompt).length > 256 * 1024 ||
        (resumeId != null &&
            !RegExp(r'^[A-Za-z0-9_-]{1,200}$').hasMatch(resumeId))) {
      throw ArgumentError('Invalid Codex request.');
    }
    if (!_sessions.containsKey(sessionId) && _sessions.length >= 64) {
      throw StateError('Too many Codex sessions.');
    }
    final session = _sessions.putIfAbsent(
      sessionId,
      () => _CodexSession(sessionId),
    );
    if (session.turn != null || session.closing != null) {
      throw StateError('Codex session is busy.');
    }
    if (resumeId != null &&
        session.threadId != null &&
        resumeId != session.threadId) {
      throw StateError('Codex session already has a different thread.');
    }
    final turn = _CodexTurn();
    session.turn = turn;
    try {
      var available = _catalog;
      if (available == null || !_offers(available, selection)) {
        available = await catalog();
      }
      if (!available.ready) {
        throw _CodexFailure(available.message ?? 'Codex is unavailable.');
      }
      if (!_offers(available, selection)) {
        throw const _CodexFailure(
          'Select an available Codex model and effort.',
        );
      }
      final rpc = await _connect();
      if (turn.cancelled) {
        _finish(session, turn, 'interrupted');
        return;
      }
      final plan = selection.mode == AgentMode.plan;
      final sandbox = plan
          ? 'read-only'
          : access == AgentAccess.full
          ? 'danger-full-access'
          : 'workspace-write';
      final approvalPolicy = plan ? 'never' : _approvalPolicy(access);
      if (session.threadId == null) {
        final result = await rpc.request(
          resumeId == null ? 'thread/start' : 'thread/resume',
          {
            'threadId': ?resumeId,
            if (resumeId != null) 'excludeTurns': true,
            'model': selection.model,
            'cwd': _root,
            'approvalPolicy': approvalPolicy,
            'sandbox': sandbox,
          },
        );
        final thread = _object(result['thread']);
        final threadId = _string(thread['id']);
        if (_threads.containsKey(threadId)) {
          throw const _CodexFailure('Codex thread is already open.');
        }
        session
          ..threadId = threadId
          ..sandbox = sandbox;
        _threads[threadId] = session;
        _emit(session, 'session', {'resumeId': threadId});
        final title = _threadName(thread['name']);
        if (title != null) _emit(session, 'title', {'title': title});
      }
      if (turn.cancelled) {
        _finish(session, turn, 'interrupted');
        return;
      }
      final result = await rpc.request('turn/start', {
        'threadId': session.threadId,
        'model': selection.model,
        if (selection.effort != null) 'effort': selection.effort,
        // Codex retains both settings across turns. Always send the mode so
        // returning to Build clears Plan. Sandbox overrides are sent on change.
        'approvalPolicy': approvalPolicy,
        'collaborationMode': {
          'mode': plan ? 'plan' : 'default',
          'settings': {
            'model': selection.model,
            'reasoning_effort': selection.effort,
            'developer_instructions': null,
          },
        },
        if (session.sandbox != sandbox)
          'sandboxPolicy': {'type': _sandboxPolicyType(sandbox)},
        'input': [
          {'type': 'text', 'text': prompt, 'textElements': <Object?>[]},
        ],
      });
      final accepted = _object(result['turn']);
      final id = _string(accepted['id']);
      if (turn.id != null && turn.id != id) {
        throw const _CodexFailure('Codex returned an inconsistent turn.');
      }
      turn.id = id;
      session.sandbox = sandbox;
      _terminal(session, turn, accepted);
    } on Object catch (error) {
      _finish(session, turn, 'error', _message(error));
      throw _CodexFailure(_message(error));
    } finally {
      turn.accepted.complete();
    }
  }

  @override
  Future<void> interrupt(String sessionId) async {
    final session = _sessions[sessionId];
    final turn = session?.turn;
    if (session == null || turn == null) return;
    turn.cancelled = true;
    await turn.accepted.future;
    if (session.turn != turn || turn.id == null) return;
    await (await _connect()).request('turn/interrupt', {
      'threadId': session.threadId,
      'turnId': turn.id,
    });
  }

  @override
  Future<void> approve(
    String sessionId,
    String requestId, {
    required bool allow,
  }) async {
    final session = _sessions[sessionId];
    final approval =
        session?.closing == null && session?.turn?.cancelled == false
        ? session?.approvals.remove(requestId)
        : null;
    if (approval == null) {
      throw StateError('Codex approval is no longer pending.');
    }
    _rpc!.reply(approval, {'decision': allow ? 'accept' : 'decline'});
  }

  @override
  Future<void> closeSession(String sessionId) async {
    final session = _sessions[sessionId];
    if (session == null) return;
    await (session.closing ??= _closeSession(session));
  }

  Future<void> _closeSession(_CodexSession session) async {
    try {
      await interrupt(session.id);
      _declineApprovals(session);
      // A failed connection dropped this thread; don't reconnect to close it.
      if (identical(_threads[session.threadId], session)) {
        await (await _connect()).request('thread/unsubscribe', {
          'threadId': session.threadId,
        });
      }
    } finally {
      if (identical(_threads[session.threadId], session)) {
        _threads.remove(session.threadId);
      }
      if (identical(_sessions[session.id], session)) {
        _sessions.remove(session.id);
      }
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final opening = _opening;
    // Closing the transport also cancels pending starts and unknown outcomes.
    await _rpc?.close();
    if (opening != null) {
      try {
        await (await opening).close();
      } on Object {
        // Startup failures are already reported without native diagnostics.
      }
    }
    await Future.wait(_stopping);
    _sessions.clear();
    _threads.clear();
    await _events.close();
  }

  /// Starts an app-server on demand. A failed start is reported to its caller
  /// only; the next request tries once more.
  Future<_CodexRpc> _connect() {
    if (_disposed) throw const _CodexFailure('Codex is disposed.');
    if (_opening case final opening?) return opening;
    final opening = _opening = _open();
    unawaited(
      opening.then<void>(
        (_) {},
        onError: (Object _) {
          if (identical(_opening, opening)) _opening = null;
        },
      ),
    );
    return opening;
  }

  Future<_CodexRpc> _open() async {
    var expired = false;
    final Process process;
    try {
      process =
          await _startProcess(_executable, [
                'app-server',
                '--listen',
                'stdio://',
              ], workingDirectory: _root)
              .then((process) {
                if (expired || _disposed) process.kill(ProcessSignal.sigkill);
                return process;
              })
              .timeout(_timeout);
    } on Object {
      expired = true;
      throw const _CodexFailure(
        'Could not start Codex. Install it and sign in with codex login.',
      );
    }
    final rpc = _rpc = _CodexRpc(process, _timeout, _notification, _failed);
    if (_disposed) {
      await rpc.close();
      throw const _CodexFailure('Codex is disposed.');
    }
    try {
      await rpc.request('initialize', {
        'clientInfo': {
          'name': 'ez_agent',
          'title': 'ez_agent',
          'version': ezAgentVersion,
        },
        'capabilities': {
          'experimentalApi': true,
          'requiredHumanApproval': true,
        },
      });
      rpc.notify('initialized', const {});
      return rpc;
    } on Object {
      await rpc.close();
      rethrow;
    }
  }

  void _notification(Map<String, Object?> message) {
    final method = message['method'];
    final params = _object(message['params']);
    final session = _threads[params['threadId']];
    final turn = session?.turn;
    final requestId = message['id'];
    if (requestId != null) {
      if (requestId is! String && requestId is! int) {
        throw const FormatException();
      }
      if (method == 'item/tool/requestUserInput') {
        _rpc!.reply(requestId, {'answers': <String, Object?>{}});
        if (session != null && turn != null) {
          _emit(session, 'activity', {
            'message': 'Codex continued without clarification.',
          });
        }
        return;
      }
      if (method == 'item/permissions/requestApproval') {
        // A boolean UI cannot safely describe arbitrary permission profiles.
        _rpc!.reply(requestId, {
          'permissions': <String, Object?>{},
          'scope': 'turn',
        });
        return;
      }
      if (session != null &&
          turn != null &&
          turn.id == params['turnId'] &&
          !turn.cancelled &&
          (method == 'item/commandExecution/requestApproval' ||
              method == 'item/fileChange/requestApproval') &&
          session.approvals.length < 32) {
        final id = '${requestId is int ? 'n' : 's'}:$requestId';
        if (session.approvals.containsKey(id)) return;
        session.approvals[id] = requestId;
        final command = params['command'];
        final reason = params['reason'];
        _emit(session, 'approval', {
          'id': id,
          'message': [
            if (method == 'item/fileChange/requestApproval')
              'Codex requests permission to apply file changes.'
            else
              'Codex requests permission to run a command.',
            if (command is String) command,
            if (reason is String) reason,
          ].join('\n'),
        });
      } else if (method == 'item/commandExecution/requestApproval' ||
          method == 'item/fileChange/requestApproval') {
        _rpc!.reply(requestId, {'decision': 'decline'});
      } else {
        _rpc!.reject(requestId);
      }
      return;
    }
    if (method == 'thread/name/updated') {
      final title = _threadName(params['threadName']);
      if (session != null && title != null) {
        _emit(session, 'title', {'title': title});
      }
      return;
    }
    if (method == 'thread/tokenUsage/updated') {
      _tokenUsage(session, turn, params);
      return;
    }
    if (session == null || turn == null) return;
    if (method == 'turn/started') {
      final started = _object(params['turn']);
      turn.id ??= _string(started['id']);
      return;
    }
    final turnId = method == 'turn/completed'
        ? _object(params['turn'])['id']
        : params['turnId'];
    if (turn.id == null || turnId != turn.id) return;
    switch (method) {
      case 'turn/completed':
        _terminal(session, turn, _object(params['turn']));
      case 'item/agentMessage/delta':
        _emit(session, 'text', {
          'delta': _string(params['delta'], empty: true),
        });
      case 'item/started':
        final type = _object(params['item'])['type'];
        final activity = switch (type) {
          'commandExecution' => 'Codex is running a command.',
          'fileChange' => 'Codex is changing files.',
          'mcpToolCall' || 'dynamicToolCall' => 'Codex is using a tool.',
          'webSearch' => 'Codex is searching the web.',
          _ => null,
        };
        if (activity != null) _emit(session, 'activity', {'message': activity});
      case 'error':
        _emit(session, 'activity', {
          'message': params['willRetry'] == true
              ? 'Codex encountered an error and is retrying.'
              : 'Codex reported an error; waiting for final turn status.',
        });
    }
  }

  void _tokenUsage(
    _CodexSession? session,
    _CodexTurn? turn,
    Map<String, Object?> params,
  ) {
    if (session == null) return;
    final activeTurnId = turn?.id;
    if (activeTurnId != null && params['turnId'] != activeTurnId) return;
    final tokenUsage = params['tokenUsage'];
    if (tokenUsage is! Map<String, Object?>) return;
    final last = tokenUsage['last'];
    if (last is! Map<String, Object?>) return;
    final totalTokens = last['totalTokens'];
    final int usedTokens;
    if (totalTokens == null) {
      final inputTokens = last['inputTokens'];
      final outputTokens = last['outputTokens'];
      if (inputTokens is! int ||
          inputTokens < 0 ||
          outputTokens is! int ||
          outputTokens < 0) {
        return;
      }
      usedTokens = inputTokens + outputTokens;
    } else {
      if (totalTokens is! int || totalTokens < 0) return;
      usedTokens = totalTokens;
    }
    final contextWindow = tokenUsage['modelContextWindow'];
    _emit(session, 'usage', {
      'usedTokens': usedTokens,
      if (contextWindow is int && contextWindow > 0)
        'contextWindow': contextWindow,
    });
  }

  void _terminal(
    _CodexSession session,
    _CodexTurn turn,
    Map<String, Object?> result,
  ) {
    switch (result['status']) {
      case 'completed':
        _finish(session, turn, 'complete');
      case 'interrupted':
        _finish(session, turn, 'interrupted');
      case 'failed':
        _finish(session, turn, 'error', 'Codex could not complete the turn.');
    }
  }

  void _finish(
    _CodexSession session,
    _CodexTurn turn,
    String type, [
    String? message,
  ]) {
    if (session.turn != turn) return;
    session.turn = null;
    _declineApprovals(session);
    _emit(session, type, {'message': ?message});
  }

  void _declineApprovals(_CodexSession session) {
    final approvals = session.approvals.values.toList();
    session.approvals.clear();
    for (final id in approvals) {
      _rpc?.reply(id, {'decision': 'decline'});
    }
  }

  /// Forgets a dead app-server and its threads; the app resumes them by ID.
  void _failed(_CodexRpc rpc, _CodexFailure error) {
    if (!identical(_rpc, rpc)) return;
    _rpc = null;
    _opening = null;
    _catalog = null;
    for (final session in _sessions.values) {
      final turn = session.turn;
      if (turn != null) _finish(session, turn, 'error', error.message);
    }
    _sessions.clear();
    _threads.clear();
    final stopping = rpc._stop();
    _stopping.add(stopping);
    unawaited(stopping.whenComplete(() => _stopping.remove(stopping)));
  }

  void _emit(
    _CodexSession session,
    String type, [
    Map<String, Object?> data = const {},
  ]) {
    if (!_events.isClosed) {
      _events.add(AgentEvent(sessionId: session.id, type: type, data: data));
    }
  }
}

Future<Process> _startCodex(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
}) => Process.start(
  executable,
  arguments,
  workingDirectory: workingDirectory,
  // Explicit: vendor CLIs must never run through a shell.
  // ignore: avoid_redundant_argument_values
  runInShell: false,
);

class _CodexSession(final String id) {
  String? threadId;

  /// The thread's current sandbox mode.
  String? sandbox;
  _CodexTurn? turn;
  Future<void>? closing;
  final approvals = <String, Object>{};
}

class _CodexTurn {
  String? id;
  bool cancelled = false;
  final accepted = Completer<void>();
}

class const _CodexFailure(final String message) implements Exception {
  @override
  String toString() => message;
}

const _lateCatalog = _CodexFailure(
  'Codex did not list its models in time. Try again.',
);

String _approvalPolicy(AgentAccess access) => switch (access) {
  AgentAccess.full => 'never',
  AgentAccess.modified => 'on-request',
  AgentAccess.ask => 'untrusted',
};

String _sandboxPolicyType(String sandbox) => switch (sandbox) {
  'read-only' => 'readOnly',
  'workspace-write' => 'workspaceWrite',
  'danger-full-access' => 'dangerFullAccess',
  _ => throw ArgumentError.value(sandbox, 'sandbox'),
};

bool _offers(AgentCatalog catalog, AgentSelection selection) {
  if (selection.custom) {
    return catalog.ready &&
        selection.effort == null &&
        customModelId.hasMatch(selection.model);
  }
  final model = catalog.models
      .where((model) => model.id == selection.model)
      .firstOrNull;
  return model != null &&
      (selection.effort == null || model.efforts.contains(selection.effort));
}

String _message(Object error) => error is _CodexFailure
    ? error.message
    : 'Codex is unavailable. Check the local CLI and try again.';

Map<String, Object?> _object(Object? value) {
  if (value is! Map<String, Object?>) throw const FormatException();
  return value;
}

String _string(Object? value, {bool empty = false}) {
  if (value is! String || (!empty && value.isEmpty)) {
    throw const FormatException();
  }
  return value;
}

String? _threadName(Object? value) {
  if (value is! String) return null;
  final name = value.trim();
  return name.isEmpty ? null : name;
}

class _CodexRpc(
  final Process process,
  final Duration timeout,
  final void Function(Map<String, Object?>) onMessage,
  final void Function(_CodexRpc, _CodexFailure) onFailure,
) {
  this {
    _stdout = process.stdout.listen(
      _bytes,
      onError: (Object error) => _fail('Codex output failed.'),
      onDone: () => _fail('Codex disconnected; the turn outcome is unknown.'),
    );
    _stderr = process.stderr.listen(
      (_) {},
      onError: (Object error) => _fail('Codex diagnostics stream failed.'),
    );
    unawaited(
      process.stdin.done.then<void>(
        (_) {},
        onError: (Object error) => _fail('Codex input failed.'),
      ),
    );
    unawaited(
      process.exitCode.then<void>(
        (_) => _fail('Codex exited; the turn outcome is unknown.'),
        onError: (Object error) => _fail('Codex process failed.'),
      ),
    );
  }

  static const int _maxLine = 4 * 1024 * 1024;
  final _pending = <int, _CodexPending>{};
  final _line = BytesBuilder(copy: false);
  late final StreamSubscription<List<int>> _stdout;
  late final StreamSubscription<List<int>> _stderr;
  int _nextId = 0;
  _CodexFailure? _failure;
  Future<void>? _closing;

  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params,
  ) {
    if (_failure case final error?) return Future.error(error);
    if (_pending.length >= 128) {
      return Future.error(const _CodexFailure('Codex has too many requests.'));
    }
    final id = ++_nextId;
    final result = Completer<Map<String, Object?>>();
    final timer = Timer(
      timeout,
      () => _fail('Codex request timed out; the outcome is unknown.'),
    );
    _pending[id] = _CodexPending(method, result, timer);
    _write({'id': id, 'method': method, 'params': params});
    return result.future;
  }

  void notify(String method, Map<String, Object?> params) =>
      _write({'method': method, 'params': params});

  void reply(Object id, Map<String, Object?> result) =>
      _write({'id': id, 'result': result});

  void reject(Object id) => _write({
    'id': id,
    'error': {'code': -32601, 'message': 'Unsupported client request.'},
  });

  void _write(Map<String, Object?> message) {
    if (_failure != null) return;
    try {
      final bytes = utf8.encode('${jsonEncode(message)}\n');
      if (bytes.length > _maxLine) throw const FormatException();
      process.stdin.add(bytes);
    } on Object {
      _fail('Could not write to Codex; the turn outcome is unknown.');
    }
  }

  void _bytes(List<int> bytes) {
    if (_failure != null) return;
    try {
      var start = 0;
      for (var i = 0; i <= bytes.length; i++) {
        if (i != bytes.length && bytes[i] != 10) continue;
        if (_line.length + i - start > _maxLine) {
          throw const FormatException();
        }
        if (i > start) _line.add(Uint8List.fromList(bytes.sublist(start, i)));
        start = i + 1;
        if (i == bytes.length) break;
        final line = _line.takeBytes();
        if (line.isEmpty) continue;
        final message = _object(jsonDecode(utf8.decode(line)));
        if (message['method'] is String) {
          onMessage(message);
        } else {
          final pending = _pending.remove(message['id']);
          if (pending == null) continue;
          pending.timer.cancel();
          if (message['error'] != null) {
            pending.result.completeError(
              _CodexFailure('Codex rejected ${pending.method}.'),
            );
          } else {
            try {
              pending.result.complete(_object(message['result']));
            } on Object {
              pending.result.completeError(
                const _CodexFailure('Codex returned an invalid response.'),
              );
              rethrow;
            }
          }
        }
        if (_failure != null) return;
      }
    } on Object {
      _fail('Codex returned invalid or oversized protocol data.');
    }
  }

  void _fail(String message) {
    if (_failure != null) return;
    final failure = _failure = _CodexFailure(message);
    for (final pending in _pending.values) {
      pending.timer.cancel();
      pending.result.completeError(failure);
    }
    _pending.clear();
    _line.clear();
    onFailure(this, failure);
    unawaited(_stop());
  }

  Future<void> close() {
    _fail('Codex connection closed; the turn outcome is unknown.');
    return _stop();
  }

  Future<void> _stop() => _closing ??= _stopProcess();

  Future<void> _stopProcess() async {
    try {
      process.kill();
      try {
        await process.exitCode.timeout(const Duration(seconds: 2));
      } on Object {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode.timeout(const Duration(seconds: 1));
      }
    } on Object {
      // Cleanup must not surface native process diagnostics.
    }
    await _stdout.cancel();
    await _stderr.cancel();
    try {
      await process.stdin.close().timeout(const Duration(seconds: 1));
    } on Object {
      // A dead process may reject buffered input.
    }
  }
}

class _CodexPending(
  final String method,
  final Completer<Map<String, Object?>> result,
  final Timer timer,
);
