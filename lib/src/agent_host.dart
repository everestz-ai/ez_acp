import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ez_agent/agents.dart';
import 'package:ez_agent/src/agent.dart';
import 'package:ez_agent/src/claude_agent.dart';
import 'package:ez_agent/src/codex_agent.dart';

/// Local-only structured IPC. No socket, backend, or credential forwarding.
Future<int> runAgentHost(String root) async {
  final String directory;
  try {
    directory = await Directory(root).resolveSymbolicLinks();
  } on FileSystemException {
    stderr.writeln('Could not open the local agent workspace.');
    return 66;
  }
  final host = AgentHost({
    AgentRuntime.codex: CodexAgent(root: directory),
    AgentRuntime.claude: ClaudeAgent(root: directory),
  });
  final events = host.events.listen((event) {
    stdout.writeln(jsonEncode(event.toJson()));
  });
  final stopped = Completer<void>();
  final signals = [
    ProcessSignal.sigint.watch().listen((_) {
      if (!stopped.isCompleted) stopped.complete();
    }),
    if (!Platform.isWindows)
      ProcessSignal.sigterm.watch().listen((_) {
        if (!stopped.isCompleted) stopped.complete();
      }),
  ];
  StreamSubscription<String>? input;
  try {
    stdout.writeln(jsonEncode({'type': 'ready'}));
    input = stdin
        .transform(utf8.decoder)
        .transform(const _BoundedLines())
        .listen(
          (line) => host.submit(line, (response) {
            stdout.writeln(jsonEncode(response));
          }),
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
          onError: (Object error) {
            if (!stopped.isCompleted) stopped.complete();
          },
        );
    await stopped.future;
    return 0;
  } finally {
    await input?.cancel();
    for (final signal in signals) {
      await signal.cancel();
    }
    await host.dispose();
    await events.cancel();
    await stdout.flush();
  }
}

/// Dispatches local commands without exposing provider-specific protocols.
class AgentHost {
  /// Owns the supplied runtime adapters until disposal.
  new(this._agents) {
    for (final agent in _agents.values) {
      _subscriptions.add(agent.events.listen(_events.add));
    }
  }

  final Map<AgentRuntime, LocalAgent> _agents;
  final _events = StreamController<AgentEvent>.broadcast();
  final _subscriptions = <StreamSubscription<AgentEvent>>[];
  final _sessions = <String, AgentSelection>{};
  final _catalogs = <AgentRuntime, AgentCatalog>{};
  final _pending = <Future<void>>{};
  var _disposed = false;

  /// The combined, session-scoped runtime event stream.
  Stream<AgentEvent> get events => _events.stream;

  /// Handles [line] concurrently with earlier requests and passes the response
  /// to [reply]. Beyond 16 pending requests, [line] is refused immediately.
  void submit(String line, void Function(Map<String, Object?>) reply) {
    if (_pending.length >= 16) {
      reply({
        'type': 'response',
        'id': _requestId(line),
        'error': 'Too many local agent requests. Wait and try again.',
      });
      return;
    }
    final task = handle(line).then(reply);
    _pending.add(task);
    unawaited(task.whenComplete(() => _pending.remove(task)));
  }

  /// Validates and handles one local IPC request.
  Future<Map<String, Object?>> handle(String line) async {
    Object? id;
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map<String, Object?> ||
          decoded['id'] is! int ||
          decoded['method'] is! String) {
        throw const _RequestError('Invalid local agent request.');
      }
      id = decoded['id'];
      if (_disposed) throw const _RequestError('Local agents have stopped.');
      final params = decoded['params'] ?? const <String, Object?>{};
      if (params is! Map<String, Object?>) {
        throw const _RequestError('Invalid command parameters.');
      }
      final result = await _dispatch(decoded['method']! as String, params);
      return {'type': 'response', 'id': id, 'result': result};
    } on _RequestError catch (error) {
      return {'type': 'response', 'id': id, 'error': error.message};
    } on Object {
      return {
        'type': 'response',
        'id': id,
        'error': 'The local agent could not complete the request.',
      };
    }
  }

  Future<Map<String, Object?>> _dispatch(
    String method,
    Map<String, Object?> params,
  ) async {
    if (method == 'catalog') {
      final runtime = params['runtime'];
      final runtimes = runtime == null
          ? _agents.keys
          : [
              _agents.keys.firstWhere(
                (item) => item.name == runtime,
                orElse: () => throw const _RequestError('Invalid runtime.'),
              ),
            ];
      final catalogs = await Future.wait(runtimes.map(_discover));
      return {'catalogs': catalogs.map((item) => item.toJson()).toList()};
    }
    final sessionId = params['sessionId'];
    if (sessionId is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(sessionId)) {
      throw const _RequestError('Invalid local session ID.');
    }
    if (method == 'send') {
      final prompt = params['prompt'];
      final selectionJson = params['selection'];
      if (prompt is! String ||
          prompt.trim().isEmpty ||
          prompt.length > 256 * 1024 ||
          selectionJson is! Map<String, Object?> ||
          selectionJson['runtime'] is! String ||
          selectionJson['model'] is! String ||
          (selectionJson['effort'] != null &&
              selectionJson['effort'] is! String) ||
          (selectionJson['custom'] != null &&
              selectionJson['custom'] is! bool) ||
          (selectionJson['mode'] != null &&
              !AgentMode.values.any(
                (mode) => mode.name == selectionJson['mode'],
              )) ||
          !AgentRuntime.values.any(
            (runtime) => runtime.name == selectionJson['runtime'],
          )) {
        throw const _RequestError('Invalid prompt or model selection.');
      }
      final access = switch (params['access']) {
        null => AgentAccess.ask,
        final String name => AgentAccess.values.firstWhere(
          (access) => access.name == name,
          orElse: () => throw const _RequestError('Invalid access mode.'),
        ),
        _ => throw const _RequestError('Invalid access mode.'),
      };
      final resumeId = params['resumeId'];
      if (resumeId != null &&
          (resumeId is! String ||
              resumeId.isEmpty ||
              resumeId.length > 256 ||
              resumeId.contains(RegExp(r'[\x00-\x1f]')))) {
        throw const _RequestError('Invalid provider session ID.');
      }
      final selection = AgentSelection.fromJson(selectionJson);
      if (selection.custom &&
          (selection.effort != null ||
              !customModelId.hasMatch(selection.model))) {
        throw const _RequestError('Enter a valid custom model ID.');
      }
      final cached = _catalogs[selection.runtime];
      final catalog = cached != null && cached.ready
          ? cached
          : await _discover(selection.runtime);
      // Checked after discovery so concurrent sends cannot both claim a slot.
      if (_sessions.length >= 32 && !_sessions.containsKey(sessionId)) {
        throw const _RequestError(
          'Close an existing session before starting another.',
        );
      }
      final previous = _sessions[sessionId];
      if (previous != null && previous.runtime != selection.runtime) {
        throw const _RequestError('Start a new chat to change the runtime.');
      }
      final model = catalog.models
          .where((model) => model.id == selection.model)
          .firstOrNull;
      if (!catalog.ready ||
          (!selection.custom &&
              (model == null ||
                  (selection.effort != null &&
                      !model.efforts.contains(selection.effort))))) {
        throw const _RequestError(
          'Refresh and select an available model first.',
        );
      }
      _sessions[sessionId] = selection;
      try {
        await _agents[selection.runtime]!.send(
          sessionId,
          prompt,
          selection,
          resumeId: resumeId as String?,
          access: access,
        );
      } on Object {
        if (previous == null) {
          _sessions.remove(sessionId);
        } else {
          _sessions[sessionId] = previous;
        }
        rethrow;
      }
      return const {};
    }
    final selection = _sessions[sessionId];
    if (selection == null) {
      throw const _RequestError('This session is not running.');
    }
    final agent = _agents[selection.runtime]!;
    switch (method) {
      case 'interrupt':
        await agent.interrupt(sessionId);
      case 'approve':
        final requestId = params['requestId'];
        final allow = params['allow'];
        if (requestId is! String || allow is! bool) {
          throw const _RequestError('Invalid approval response.');
        }
        await agent.approve(sessionId, requestId, allow: allow);
      case 'close':
        await agent.closeSession(sessionId);
        _sessions.remove(sessionId);
      default:
        throw const _RequestError('Unknown local agent command.');
    }
    return const {};
  }

  Future<AgentCatalog> _discover(AgentRuntime runtime) async =>
      _catalogs[runtime] = await _agents[runtime]!.catalog();

  /// Stops all adapters, then waits for submitted requests and closes the
  /// outgoing event stream.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await Future.wait(_agents.values.map((agent) => agent.dispose()));
    await Future.wait(_pending);
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    await _events.close();
  }
}

Object? _requestId(String line) {
  try {
    return switch (jsonDecode(line)) {
      {'id': final int id} => id,
      _ => null,
    };
  } on FormatException {
    return null;
  }
}

class _RequestError implements Exception {
  const new(this.message);

  final String message;
}

class _BoundedLines extends StreamTransformerBase<String, String> {
  const new();

  @override
  Stream<String> bind(Stream<String> stream) async* {
    final buffer = StringBuffer();
    await for (final chunk in stream) {
      var start = 0;
      for (
        var end = chunk.indexOf('\n');
        end >= 0;
        end = chunk.indexOf('\n', start)
      ) {
        if (buffer.length + end - start > 1024 * 1024) {
          throw const FormatException('Local agent message is too large.');
        }
        buffer.write(chunk.substring(start, end));
        final line = buffer.toString().trim();
        buffer.clear();
        if (line.isNotEmpty) yield line;
        start = end + 1;
      }
      if (buffer.length + chunk.length - start > 1024 * 1024) {
        throw const FormatException('Local agent message is too large.');
      }
      buffer.write(chunk.substring(start));
    }
    if (buffer.toString().trim().isNotEmpty) {
      throw const FormatException('Incomplete local agent message.');
    }
  }
}
