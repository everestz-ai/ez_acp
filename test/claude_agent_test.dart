import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ez_agent/agents.dart';
import 'package:ez_agent/src/claude_agent.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _resumeId = '12345678-1234-4234-8234-123456789abc';
const _selection = AgentSelection(
  runtime: AgentRuntime.claude,
  model: 'fixture-model',
  effort: 'high',
);
const _planSelection = AgentSelection(
  runtime: AgentRuntime.claude,
  model: 'fixture-model',
  effort: 'high',
  mode: AgentMode.plan,
);

// Official Agent SDK initialize.response.models / can_use_tool wire fixtures.
const _initialization = <String, Object?>{
  'models': [
    {
      'value': 'fixture-model',
      'displayName': 'Discovered fixture model',
      'supportsEffort': true,
      'supportedEffortLevels': ['low', 'high'],
    },
    {'value': 'fixture-small', 'displayName': 'Small fixture model'},
  ],
};

void main() {
  late _Harness harness;
  late ClaudeAgent agent;
  late List<AgentEvent> events;
  late StreamSubscription<AgentEvent> subscription;

  setUp(() {
    harness = _Harness();
    agent = harness.agent();
    events = [];
    subscription = agent.events.listen(events.add);
  });

  tearDown(() async {
    await agent.dispose();
    await subscription.cancel();
    await harness.close();
  });

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  Future<_FakeProcess> send() async {
    await agent.send('chat', 'A fixture prompt', _selection);
    return harness.processes.last;
  }

  test(
    'discovers real model/effort schema without sending a user turn',
    () async {
      final catalog = await agent.catalog();

      expect(catalog.ready, isTrue);
      expect(catalog.runtime, AgentRuntime.claude);
      expect(catalog.models.map((model) => model.id), [
        'fixture-model',
        'fixture-small',
      ]);
      expect(catalog.models.first.efforts, ['low', 'high']);
      expect(catalog.models.last.efforts, isEmpty);
      expect(harness.launches.first.arguments, ['auth', 'status', '--json']);
      final launch = harness.launches.last;
      expect(launch.directory, p.normalize(p.absolute('.')));
      expect(
        launch.arguments,
        containsAll([
          '-p',
          '--input-format',
          'stream-json',
          '--output-format',
          '--verbose',
          '--include-partial-messages',
          '--permission-mode',
          'manual',
          '--permission-prompt-tool=stdio',
        ]),
      );
      expect(launch.arguments, isNot(contains('--bare')));
      expect(launch.arguments.join(' '), isNot(contains('skip-permissions')));
      expect(
        harness.processes
            .expand((process) => process.frames)
            .map((m) => m['type']),
        everyElement('control_request'),
      );
      await harness.exited();
      expect(events, isEmpty);
    },
  );

  test('starts authentication and initialization concurrently', () async {
    final auth = Completer<void>();
    harness.authGate = auth.future;
    final catalog = agent.catalog();
    await settle();

    expect(harness.launches.map((launch) => launch.arguments.first), [
      'auth',
      '-p',
    ]);
    expect(harness.processes.last.frames.single['request'], {
      'subtype': 'initialize',
    });
    auth.complete();
    expect((await catalog).ready, isTrue);
  });

  test('returns the catalog before the discovery pipe shuts down', () async {
    await agent.dispose();
    harness.lingering = true;
    agent = harness.agent(shutdownTimeout: const Duration(seconds: 5));
    final clock = Stopwatch()..start();
    expect((await agent.catalog()).ready, isTrue);
    expect(clock.elapsed, lessThan(const Duration(seconds: 1)));

    final pipe = harness.processes.last;
    await settle();
    expect(pipe.exited, isFalse);
    var disposed = false;
    final disposing = agent.dispose().then((_) => disposed = true);
    await settle();
    expect(disposed, isFalse);
    pipe.exit(0);
    await disposing;
  });

  test('discovery deadline is unavailable and stops its children', () async {
    await agent.dispose();
    harness
      ..authGate = Completer<void>().future
      ..answerInitialize = false;
    agent = harness.agent(discoveryTimeout: const Duration(milliseconds: 20));
    final catalog = await agent.catalog();

    expect(catalog.ready, isFalse);
    expect(catalog.models, isEmpty);
    expect(catalog.message, contains('in time'));
    expect(harness.processes, hasLength(2));
    await harness.exited();
  });

  test('coalesces concurrent catalog requests and permits a refresh', () async {
    final catalogs = await Future.wait([agent.catalog(), agent.catalog()]);
    expect(catalogs.every((catalog) => catalog.ready), isTrue);
    expect(harness.launches, hasLength(2));

    await agent.catalog();
    expect(harness.launches, hasLength(4));
  });

  test('reports missing authentication without inventing models', () async {
    harness.loggedIn = false;
    final catalog = await agent.catalog();

    expect(catalog.ready, isFalse);
    expect(catalog.models, isEmpty);
    expect(catalog.message, contains('Sign in'));
    expect(harness.launches, hasLength(2));
    await harness.exited();
    await expectLater(
      agent.send('chat', 'Hello', _selection),
      throwsStateError,
    );
    expect(harness.processes, hasLength(2));
    expect(
      harness.processes
          .expand((process) => process.frames)
          .where((frame) => frame['type'] == 'user'),
      isEmpty,
    );
  });

  test('failed installation is a truthful unavailable catalog', () async {
    harness.startError = const ProcessException('secret-host-path', []);
    final catalog = await agent.catalog();

    expect(catalog.ready, isFalse);
    expect(catalog.models, isEmpty);
    expect(catalog.message, isNot(contains('secret-host-path')));
  });

  test('accepts manual mode under its current name', () async {
    harness.reportedMode = 'default';
    expect((await agent.catalog()).ready, isTrue);
  });

  test('rejects unsupported model, effort and permission schemas', () async {
    harness.initialization = {'models': []};
    expect((await agent.catalog()).ready, isFalse);

    harness.initialization = _initialization;
    for (final mode in [
      'bypassPermissions',
      'acceptEdits',
      'auto',
      'dontAsk',
    ]) {
      harness.reportedMode = mode;
      expect((await agent.catalog()).ready, isFalse, reason: mode);
    }

    harness
      ..reportedMode = null
      ..initialization = {
        ..._initialization,
        'models': [
          {'id': 'invented', 'name': 'Not the official schema'},
        ],
      };
    expect((await agent.catalog()).ready, isFalse);
  });

  test('returns on acceptance and rejects overlapping turns', () async {
    final process = await send();
    final input = process.frames.last;

    expect(input, {
      'type': 'user',
      'message': {'role': 'user', 'content': 'A fixture prompt'},
      'parent_tool_use_id': null,
      'session_id': '',
    });
    expect(harness.launches.last.arguments, contains('--model=fixture-model'));
    expect(harness.launches.last.arguments, contains('--effort=high'));
    expect(events.where((event) => event.type == 'complete'), isEmpty);
    await expectLater(
      agent.send('chat', 'Another prompt', _selection),
      throwsStateError,
    );
    expect(
      process.frames.where((frame) => frame['type'] == 'user'),
      hasLength(1),
    );
  });

  test('rejects unknown selections before sending a model prompt', () async {
    await expectLater(
      agent.send(
        'chat',
        'Hello',
        const AgentSelection(runtime: AgentRuntime.claude, model: 'invented'),
      ),
      throwsArgumentError,
    );
    await expectLater(
      agent.send(
        'chat',
        'Hello',
        const AgentSelection(
          runtime: AgentRuntime.claude,
          model: 'fixture-model',
          effort: 'max',
        ),
      ),
      throwsArgumentError,
    );
    expect(
      harness.processes
          .expand((process) => process.frames)
          .where((frame) => frame['type'] == 'user'),
      isEmpty,
    );
  });

  test('launches each access with its permission mode', () async {
    for (final (access, mode) in [
      (AgentAccess.full, 'bypassPermissions'),
      (AgentAccess.modified, 'acceptEdits'),
      (AgentAccess.ask, 'manual'),
    ]) {
      await agent.send(
        access.name,
        'A fixture prompt',
        _selection,
        access: access,
      );
      final arguments = harness.launches.last.arguments;
      expect(arguments.where((argument) => argument == '--permission-mode'), [
        '--permission-mode',
      ]);
      expect(arguments[arguments.indexOf('--permission-mode') + 1], mode);
      expect(arguments, contains('--permission-prompt-tool=stdio'));
      expect(arguments.join(' '), isNot(contains('skip-permissions')));
      expect(harness.processes.last.frames.last['type'], 'user');
    }
  });

  test('launches fresh Plan turns in plan mode for every access', () async {
    for (final access in AgentAccess.values) {
      await agent.send(
        access.name,
        'A fixture prompt',
        _planSelection,
        access: access,
      );
      final arguments = harness.launches.last.arguments;
      expect(arguments[arguments.indexOf('--permission-mode') + 1], 'plan');
      expect(arguments, contains('--disallowedTools'));
      expect(
        arguments[arguments.indexOf('--disallowedTools') + 1],
        'EnterPlanMode',
      );
      expect(arguments, isNot(contains('--dangerously-skip-permissions')));
      expect(
        arguments.contains('--allow-dangerously-skip-permissions'),
        access == AgentAccess.full,
      );
      final process = harness.processes.last;
      expect(process.permissionModeRequests, [
        {'subtype': 'set_permission_mode', 'mode': 'plan'},
      ]);
      final types = process.frames.map((frame) => frame['type']).toList();
      expect(types.indexOf('control_request'), lessThan(types.indexOf('user')));
      expect(process.frames.last['type'], 'user');
    }
  });

  test('changes Build and Plan at runtime without restarting', () async {
    final process = await agent
        .send('chat', 'Build this', _selection, access: AgentAccess.full)
        .then((_) => harness.processes.last);
    process.completeTurn();
    await settle();
    await agent.send(
      'chat',
      'Plan this',
      _planSelection,
      access: AgentAccess.full,
    );
    expect(harness.processes.last, same(process));
    expect(process.exited, isFalse);
    expect(process.currentMode, 'plan');
    process.completeTurn();
    await settle();

    await agent.send(
      'chat',
      'Build this',
      _selection,
      access: AgentAccess.full,
    );
    expect(harness.processes.last, same(process));
    expect(process.currentMode, 'bypassPermissions');
    expect(process.permissionModeRequests, [
      {'subtype': 'set_permission_mode', 'mode': 'bypassPermissions'},
      {'subtype': 'set_permission_mode', 'mode': 'plan'},
      {'subtype': 'set_permission_mode', 'mode': 'bypassPermissions'},
    ]);
    expect(harness.launches, hasLength(3));
  });

  test(
    'waits for the permission-mode acknowledgement before prompting',
    () async {
      final gate = Completer<void>();
      harness.permissionModeGate = gate.future;
      var accepted = false;
      final sending = agent.send('chat', 'Plan this', _planSelection).then((_) {
        accepted = true;
      });
      await settle();
      await settle();

      final process = harness.processes.last;
      expect(process.permissionModeRequests, hasLength(1));
      expect(process.frames.where((frame) => frame['type'] == 'user'), isEmpty);
      expect(accepted, isFalse);
      gate.complete();
      await sending;
      expect(accepted, isTrue);
      expect(process.frames.last['type'], 'user');
    },
  );

  test(
    'fails closed when the permission-mode acknowledgement is invalid',
    () async {
      for (final (name, response, reject) in [
        ('rejected', null, true),
        ('missing', <String, Object?>{}, false),
        ('mismatch', {'current_permission_mode': 'acceptEdits'}, false),
      ]) {
        await agent.dispose();
        harness = _Harness()
          ..rejectPermissionMode = reject
          ..permissionModeResponse = response;
        agent = harness.agent();
        await subscription.cancel();
        subscription = agent.events.listen(events.add);
        events.clear();
        await agent.catalog();
        await expectLater(
          agent.send(name, 'Must not be delivered', _planSelection),
          throwsStateError,
        );
        await settle();
        final process = harness.processes.last;
        expect(process.permissionModeRequests, hasLength(1));
        expect(
          process.frames.where((frame) => frame['type'] == 'user'),
          isEmpty,
        );
        expect(events.where((event) => event.type == 'error'), hasLength(1));
        expect(process.exited, isTrue);
      }
    },
  );

  test(
    'fails closed when the permission-mode acknowledgement times out',
    () async {
      final process = await send();
      process.completeTurn();
      await settle();
      harness.permissionModeGate = Completer<void>().future;
      await expectLater(
        agent.send('chat', 'Must not be delivered', _planSelection),
        throwsA(isA<TimeoutException>()),
      );
      await settle();

      expect(process.permissionModeRequests, hasLength(2));
      expect(
        process.frames.where((frame) => frame['type'] == 'user'),
        hasLength(1),
      );
      expect(process.exited, isTrue);
      expect(events.where((event) => event.type == 'error'), hasLength(1));
    },
  );

  test('resumes in Plan mode and reasserts it before prompting', () async {
    await agent.send(
      'chat',
      'Resume fixture',
      _planSelection,
      resumeId: _resumeId,
      access: AgentAccess.full,
    );
    final arguments = harness.launches.last.arguments;
    expect(arguments, contains('--resume=$_resumeId'));
    expect(arguments[arguments.indexOf('--permission-mode') + 1], 'plan');
    expect(arguments, contains('--allow-dangerously-skip-permissions'));
    final process = harness.processes.last;
    expect(process.permissionModeRequests.single['mode'], 'plan');
    expect(process.frames.last['type'], 'user');
    expect(process.frames.last['session_id'], _resumeId);
  });

  test('fails a turn whose permission mode Claude does not confirm', () async {
    harness.reportedMode = 'default';
    await agent.send('ask', 'A fixture prompt', _selection);
    expect(harness.processes.last.frames.last['type'], 'user');

    for (final (access, label) in [
      (AgentAccess.full, 'full access'),
      (AgentAccess.modified, 'automatic edits'),
    ]) {
      await expectLater(
        agent.send(
          access.name,
          'Must not be delivered',
          _selection,
          access: access,
        ),
        throwsStateError,
      );
      final process = harness.processes.last;
      await process.exitCode.timeout(const Duration(seconds: 1));
      expect(process.frames.where((frame) => frame['type'] == 'user'), isEmpty);
      expect(
        events
            .where((event) => event.sessionId == access.name)
            .map((event) => event.toJson()),
        [
          AgentEvent(
            sessionId: access.name,
            type: 'error',
            data: {
              'message':
                  'Claude Code did not accept $label. '
                  'Check its permission settings.',
            },
          ).toJson(),
        ],
      );
    }
  });

  test('launches a custom model by ID without an effort', () async {
    const custom = AgentSelection(
      runtime: AgentRuntime.claude,
      model: 'claude-next[1m]',
      custom: true,
    );
    await agent.send('chat', 'A fixture prompt', custom);
    final arguments = harness.launches.last.arguments;
    expect(arguments, contains('--model=claude-next[1m]'));
    expect(
      arguments.where((argument) => argument.startsWith('--effort')),
      isEmpty,
    );

    for (final invalid in const [
      AgentSelection(
        runtime: AgentRuntime.claude,
        model: 'claude-next',
        effort: 'high',
        custom: true,
      ),
      AgentSelection(
        runtime: AgentRuntime.claude,
        model: '--bare',
        custom: true,
      ),
    ]) {
      await expectLater(
        agent.send('other', 'Hello', invalid),
        throwsArgumentError,
      );
    }
    expect(
      harness.processes
          .expand((process) => process.frames)
          .where((frame) => frame['type'] == 'user'),
      hasLength(1),
    );
  });

  test(
    'normalizes split UTF-8 JSONL, text, tool activity and completion',
    () async {
      final process = await send();
      process
        ..emit({'type': 'system', 'subtype': 'init', 'session_id': _resumeId})
        ..emit({
          'type': 'stream_event',
          'event': {
            'type': 'message_start',
            'message': {'id': 'm1'},
          },
        });
      final chunk = utf8.encode(
        '${jsonEncode({
          'type': 'stream_event',
          'event': {
            'type': 'content_block_delta',
            'delta': {'type': 'text_delta', 'text': 'Hello 🌄'},
          },
        })}\r\n',
      );
      for (final byte in chunk) {
        process.output.add([byte]);
      }
      process
        ..emit({
          'type': 'assistant',
          'message': {
            'id': 'm1',
            'content': [
              {'type': 'text', 'text': 'Hello 🌄'},
              {
                'type': 'tool_use',
                'name': 'Read',
                'input': {'file_path': 'private'},
              },
            ],
          },
        })
        ..completeTurn(result: 'Hello 🌄');
      await settle();

      expect(events.map((event) => event.type), [
        'session',
        'text',
        'activity',
        'complete',
      ]);
      expect(events.first.data, {'resumeId': _resumeId});
      expect(events[1].data, {'delta': 'Hello 🌄'});
      expect(events[2].data, {'message': 'Claude is using Read.'});
      expect(events.last.data['message'], isA<String>());

      await agent.send('chat', 'Follow-up', _selection);
      expect(harness.launches, hasLength(3));
      expect(process.frames.last['session_id'], _resumeId);
    },
  );

  test('maps custom session title changes', () async {
    final process = await send();
    process.emit({
      'type': 'system',
      'subtype': 'session_title_changed',
      'title': '  Login\u200B redirect  ',
    });
    await settle();
    expect(events.last.type, 'title');
    expect(events.last.data, {'title': 'Login redirect'});
  });

  test(
    'retrieves the native AI title once without another user turn',
    () async {
      harness
        ..titleSupported = true
        ..titleResponse = {'title': 'Login redirect loop'};
      final process = await send();
      process.completeTurn(result: 'Done');
      await settle();

      final request = process.frames
          .where((frame) => frame['type'] == 'control_request')
          .map((frame) => frame['request']! as Map)
          .singleWhere(
            (request) => request['subtype'] == 'generate_session_title',
          );
      expect(request, {
        'subtype': 'generate_session_title',
        'description': '',
        'persist': true,
      });
      expect(
        process.frames.where((frame) => frame['type'] == 'user'),
        hasLength(1),
      );
      expect(events.last.type, 'title');
      expect(events.last.data, {'title': 'Login redirect loop'});

      await agent.send('chat', 'Follow-up', _selection);
      process.completeTurn(result: 'Done again');
      await settle();
      expect(harness.titleRequests, 1);
    },
  );

  test('unsupported title retrieval does not fail the turn', () async {
    final process = await send();
    process.completeTurn(result: 'Done');
    await settle();
    expect(harness.titleRequests, 1);
    expect(events.last.type, 'complete');
    expect(events.where((event) => event.type == 'title'), isEmpty);
  });

  test('uses full assistant text and result fallback only once', () async {
    final process = await send();
    final assistant = <String, Object?>{
      'type': 'assistant',
      'message': {
        'id': 'm1',
        'content': [
          {'type': 'text', 'text': 'Full message'},
        ],
      },
    };
    process
      ..emit(assistant)
      ..emit(assistant)
      ..completeTurn(result: 'Full message')
      ..completeTurn(result: 'Full message');
    await settle();
    expect(events.where((event) => event.type == 'text'), hasLength(1));
    expect(events.where((event) => event.type == 'complete'), hasLength(1));

    await agent.send('chat', 'Follow-up', _selection);
    process.completeTurn(result: 'Fallback');
    await settle();
    expect(events.where((event) => event.type == 'text').last.data, {
      'delta': 'Fallback',
    });
  });

  test(
    'falls back to deduplicated assistant usage and caches the model window',
    () async {
      final process = await send();
      final assistant = <String, Object?>{
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'content': <Object?>[],
          'usage': {
            'input_tokens': 100,
            'cache_creation_input_tokens': 20,
            'cache_read_input_tokens': 30,
            'output_tokens': 10,
          },
        },
      };
      process
        ..emit(assistant)
        ..emit(assistant)
        ..emit({
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'usage': {
            'input_tokens': 150,
            'cache_creation_input_tokens': 25,
            'cache_read_input_tokens': 35,
            'output_tokens': 15,
          },
          'modelUsage': {
            'fixture-model': {'contextWindow': 200000},
            'other-model': {'contextWindow': 1000000},
          },
        });
      await settle();

      expect(events.map((event) => event.type), ['usage', 'complete']);
      expect(events.first.data, {'usedTokens': 160, 'contextWindow': 200000});

      await agent.send('chat', 'Follow-up', _selection);
      process.emit({
        'type': 'assistant',
        'message': {
          'id': 'm2',
          'content': <Object?>[],
          'usage': {
            'input_tokens': 1,
            'cache_creation_input_tokens': 2,
            'cache_read_input_tokens': 3,
            'output_tokens': 4,
          },
        },
      });
      await settle();
      expect(events.where((event) => event.type == 'usage').last.data, {
        'usedTokens': 10,
        'contextWindow': 200000,
      });
    },
  );

  test('treats missing cache token fields as zero', () async {
    final process = await send();
    process
      ..emit({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'content': <Object?>[],
          'usage': {
            'input_tokens': 11,
            'cache_read_input_tokens': 5,
            'output_tokens': 7,
          },
        },
      })
      ..emit({
        'type': 'result',
        'subtype': 'success',
        'is_error': false,
        'usage': {
          'input_tokens': 20,
          'cache_creation_input_tokens': 4,
          'output_tokens': 3,
        },
      });
    await settle();

    expect(events.map((event) => event.type), ['usage', 'complete']);
    expect(events.first.data, {'usedTokens': 23});
  });

  test('uses a sole resolved model usage entry for context window', () async {
    final process = await send();
    process.emit({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {
        'input_tokens': 10,
        'cache_creation_input_tokens': 20,
        'cache_read_input_tokens': 30,
        'output_tokens': 40,
      },
      'modelUsage': {
        'resolved-fixture-model': {'contextWindow': 196608},
      },
    });
    await settle();

    expect(events.map((event) => event.type), ['complete']);

    await agent.send('chat', 'Follow-up', _selection);
    process.emit({
      'type': 'assistant',
      'message': {
        'id': 'm1',
        'content': <Object?>[],
        'usage': {
          'input_tokens': 10,
          'cache_creation_input_tokens': 20,
          'cache_read_input_tokens': 30,
          'output_tokens': 40,
        },
      },
    });
    await settle();
    expect(events.last.type, 'usage');
    expect(events.last.data, {'usedTokens': 100, 'contextWindow': 196608});
  });

  test(
    'ignores ambiguous model usage entries without an exact match',
    () async {
      final process = await send();
      process.emit({
        'type': 'result',
        'subtype': 'success',
        'is_error': false,
        'usage': {
          'input_tokens': 10,
          'cache_creation_input_tokens': 20,
          'cache_read_input_tokens': 30,
          'output_tokens': 40,
        },
        'modelUsage': {
          'resolved-fixture-model': {'contextWindow': 196608},
          'other-resolved-model': {'contextWindow': 1000000},
        },
      });
      await settle();

      expect(events.map((event) => event.type), ['complete']);

      await agent.send('chat', 'Follow-up', _selection);
      process.emit({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'content': <Object?>[],
          'usage': {
            'input_tokens': 10,
            'cache_creation_input_tokens': 20,
            'cache_read_input_tokens': 30,
            'output_tokens': 40,
          },
        },
      });
      await settle();
      expect(events.last.type, 'usage');
      expect(events.last.data, {'usedTokens': 100});
    },
  );

  test(
    'requests context usage before an error and ignores aggregate usage',
    () async {
      harness
        ..contextUsageSupported = true
        ..contextUsageResponse = {
          'totalTokens': 77,
          'maxTokens': 128000,
          'rawMaxTokens': 131072,
          'percentage': 0.06,
          'model': 'fixture-model',
        };
      final process = await send();
      await settle();
      events.clear();
      process.emit({
        'type': 'result',
        'subtype': 'error_during_execution',
        'is_error': true,
        'usage': {
          'input_tokens': 10,
          'cache_creation_input_tokens': 20,
          'cache_read_input_tokens': 30,
          'output_tokens': 40,
        },
        'modelUsage': {
          'fixture-model': {'contextWindow': 128000},
        },
      });
      await settle();

      expect(events.map((event) => event.type), ['usage', 'error']);
      expect(events.first.data, {'usedTokens': 77, 'contextWindow': 128000});
      expect(harness.contextUsageRequests, 2);
    },
  );

  test('requests context usage at turn and compaction boundaries', () async {
    harness
      ..contextUsageSupported = true
      ..contextUsageResponse = {
        'totalTokens': 123,
        'maxTokens': 200000,
        'rawMaxTokens': 204800,
        'percentage': 0.06,
        'model': 'fixture-model',
      };
    final process = await send();
    await settle();
    expect(harness.contextUsageRequests, 1);
    final request = process.frames
        .where((frame) => frame['type'] == 'control_request')
        .map((frame) => frame['request']! as Map)
        .firstWhere((request) => request['subtype'] == 'get_context_usage');
    expect(request, {'subtype': 'get_context_usage', 'detail': 'summary'});
    events.clear();

    final assistant = <String, Object?>{
      'type': 'assistant',
      'message': {
        'id': 'm1',
        'content': <Object?>[],
        'usage': {
          'input_tokens': 999,
          'cache_creation_input_tokens': 0,
          'cache_read_input_tokens': 0,
          'output_tokens': 1,
        },
      },
    };
    process
      ..emit(assistant)
      ..emit(assistant);
    await settle();
    expect(harness.contextUsageRequests, 2);
    expect(events.map((event) => event.type), ['usage']);
    expect(events.single.data, {'usedTokens': 123, 'contextWindow': 200000});
    events.clear();

    process.emit({'type': 'system', 'subtype': 'compact_boundary'});
    await settle();
    expect(harness.contextUsageRequests, 3);
    expect(events.map((event) => event.type), ['usage']);
    events.clear();

    process.emit({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {
        'input_tokens': 10000,
        'cache_creation_input_tokens': 0,
        'cache_read_input_tokens': 0,
        'output_tokens': 1000,
      },
    });
    await settle();
    expect(harness.contextUsageRequests, 4);
    expect(events.map((event) => event.type), ['usage', 'complete']);
    expect(events.first.data, {'usedTokens': 123, 'contextWindow': 200000});
  });

  test(
    'keeps one context request in flight and ignores late closed usage',
    () async {
      final gate = Completer<void>();
      harness
        ..contextUsageSupported = true
        ..contextUsageResponse = {'totalTokens': 123, 'maxTokens': 200000}
        ..contextUsageGate = gate.future;
      final process = await send();
      process
        ..emit({
          'type': 'assistant',
          'message': {
            'id': 'm1',
            'content': <Object?>[],
            'usage': {
              'input_tokens': 10,
              'cache_creation_input_tokens': 0,
              'cache_read_input_tokens': 0,
              'output_tokens': 5,
            },
          },
        })
        ..emit({'type': 'system', 'subtype': 'compact_boundary'})
        ..completeTurn();
      await settle();
      expect(harness.contextUsageRequests, 1);
      expect(events.map((event) => event.type), ['session']);
      events.clear();

      await agent.closeSession('chat');
      gate.complete();
      await settle();
      expect(events.map((event) => event.type), ['interrupted']);
      expect(process.exited, isTrue);
    },
  );

  test(
    'ignores invalid required and malformed optional usage fields',
    () async {
      final process = await send();
      process
        ..emit({
          'type': 'assistant',
          'message': {
            'id': 'm1',
            'content': <Object?>[],
            'usage': {
              'input_tokens': 'invalid',
              'cache_creation_input_tokens': 20,
              'cache_read_input_tokens': 30,
              'output_tokens': 40,
            },
          },
        })
        ..emit({
          'type': 'assistant',
          'message': {
            'id': 'm2',
            'content': <Object?>[],
            'usage': {'input_tokens': 10},
          },
        })
        ..emit({
          'type': 'assistant',
          'message': {
            'id': 'm3',
            'content': <Object?>[],
            'usage': {
              'input_tokens': 10,
              'cache_creation_input_tokens': 'invalid',
              'output_tokens': 5,
            },
          },
        })
        ..emit({
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'usage': {
            'input_tokens': 10,
            'cache_creation_input_tokens': 20,
            'cache_read_input_tokens': 30,
            'output_tokens': -1,
          },
          'modelUsage': {
            'fixture-model': {'contextWindow': 'invalid'},
          },
        });
      await settle();

      expect(events.where((event) => event.type == 'usage'), isEmpty);
      expect(events.last.type, 'complete');
    },
  );

  test(
    'maps manual allow and deny to the exact SDK control envelope',
    () async {
      final process = await send();
      const input = <String, Object?>{
        'command': 'fixture command',
        'timeout': 10,
      };
      process.permission('allow-once', input: input);
      await settle();

      expect(events.last.type, 'approval');
      expect(events.last.data, {
        'id': 'allow-once',
        'message': 'Allow Claude to use Bash for this request?',
      });
      await agent.approve('chat', 'allow-once', allow: true);
      expect(process.frames.last, {
        'type': 'control_response',
        'response': {
          'subtype': 'success',
          'request_id': 'allow-once',
          'response': {'behavior': 'allow', 'updatedInput': input},
        },
      });
      expect(
        jsonEncode(process.frames.last),
        isNot(contains('updatedPermissions')),
      );

      process.permission('deny-once');
      await settle();
      await agent.approve('chat', 'deny-once', allow: false);
      final response = process.frames.last['response']! as Map;
      expect(response['request_id'], 'deny-once');
      expect((response['response']! as Map)['behavior'], 'deny');
      await expectLater(
        agent.approve('chat', 'allow-once', allow: true),
        throwsStateError,
      );
    },
  );

  test(
    'unknown controls, unsafe requests and input dialogs fail closed',
    () async {
      final process = await send();
      process
        ..emit({
          'type': 'control_request',
          'request_id': 'future-control',
          'request': {'subtype': 'future_approval_protocol'},
        })
        ..permission('question', tool: 'AskUserQuestion')
        ..permission('enter-plan', tool: 'EnterPlanMode')
        ..permission('exit-plan', tool: 'ExitPlanMode')
        ..permission('outside', blockedPath: 'private-host-path')
        ..permission('malformed', input: 'not-an-object');
      await settle();
      await settle();

      final responses = process.frames
          .where((frame) => frame['type'] == 'control_response')
          .toList();
      expect(responses, hasLength(6));
      expect((responses.first['response']! as Map)['subtype'], 'error');
      for (final frame in responses.skip(1)) {
        final response = frame['response']! as Map;
        expect((response['response']! as Map)['behavior'], 'deny');
      }
      expect(events.where((event) => event.type == 'approval'), isEmpty);
      expect(
        jsonEncode(events.map((event) => event.toJson()).toList()),
        isNot(contains('private-host-path')),
      );
    },
  );

  test('permission cancellation and replay are idempotent', () async {
    final process = await send();
    process
      ..permission('pending')
      ..permission('pending');
    await settle();
    expect(events.where((event) => event.type == 'approval'), hasLength(1));

    process.emit({'type': 'control_cancel_request', 'request_id': 'pending'});
    await settle();
    await expectLater(
      agent.approve('chat', 'pending', allow: true),
      throwsStateError,
    );
    expect(
      process.frames.where((frame) => frame['type'] == 'control_response'),
      isEmpty,
    );
  });

  test(
    'initialization wrapper replays pending permissions exactly once',
    () async {
      await agent.catalog();
      harness.pendingPermissions = [
        {
          'type': 'control_request',
          'request_id': 'replayed',
          'request': {
            'subtype': 'can_use_tool',
            'tool_name': 'Read',
            'input': {'file_path': 'fixture.txt'},
          },
        },
      ];
      final process = await send();
      await settle();

      expect(events.where((event) => event.type == 'approval'), hasLength(1));
      await agent.approve('chat', 'replayed', allow: false);
      expect(
        (process.frames.last['response']! as Map)['request_id'],
        'replayed',
      );
    },
  );

  test('expired approvals deny automatically', () async {
    await agent.dispose();
    agent = harness.agent(approvalTimeout: const Duration(milliseconds: 10));
    await subscription.cancel();
    subscription = agent.events.listen(events.add);
    final process = await send();
    process.permission('expired');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final response = process.frames.last['response']! as Map;
    expect(response['request_id'], 'expired');
    expect((response['response']! as Map)['behavior'], 'deny');
    await expectLater(
      agent.approve('chat', 'expired', allow: true),
      throwsStateError,
    );
  });

  test(
    'interrupt uses the control protocol and emits one terminal event',
    () async {
      final process = await send();
      await agent.interrupt('chat');
      await settle();

      expect(
        process.frames
            .where((frame) => frame['type'] == 'control_request')
            .last,
        {
          'type': 'control_request',
          'request_id': 'binary_4',
          'request': {'subtype': 'interrupt'},
        },
      );
      expect(
        events.where((event) => event.type == 'interrupted'),
        hasLength(1),
      );
      expect(events.where((event) => event.type == 'error'), isEmpty);
      expect(process.exited, isTrue);
    },
  );

  test('resume IDs are validated and passed as one bound argument', () async {
    await agent.send('chat', 'Resume fixture', _selection, resumeId: _resumeId);
    expect(harness.launches.last.arguments, contains('--resume=$_resumeId'));
    expect(harness.processes.last.frames.last['session_id'], _resumeId);
    await expectLater(
      agent.send('other', 'Hello', _selection, resumeId: '--bare'),
      throwsArgumentError,
    );
  });

  test(
    'process errors are sanitized and do not also emit completion',
    () async {
      final process = await send();
      process.emit({
        'type': 'result',
        'subtype': 'success',
        'is_error': true,
        'result': 'secret-token and private-host-path',
      });
      await settle();
      expect(events.last.type, 'error');
      expect(
        jsonEncode(events.map((event) => event.toJson()).toList()),
        isNot(contains('secret-token')),
      );
      expect(events.where((event) => event.type == 'complete'), isEmpty);
    },
  );

  test('malformed and oversized JSONL close the process safely', () async {
    var process = await send();
    process.output.add(utf8.encode('{broken}\n'));
    await settle();
    await settle();
    expect(events.where((event) => event.type == 'error'), hasLength(1));
    expect(process.exited, isTrue);

    await agent.dispose();
    agent = harness.agent(maxLineBytes: 1024);
    await subscription.cancel();
    subscription = agent.events.listen(events.add);
    process = await send();
    process.output.add(List<int>.filled(1025, 120));
    await settle();
    await settle();
    expect(process.exited, isTrue);
    expect(events.where((event) => event.type == 'error'), hasLength(2));
  });

  test('abrupt exit drains stderr and produces an error', () async {
    final process = await send();
    process.errors.add(List<int>.filled(128 * 1024, 120));
    process.exit(1);
    await settle();
    await settle();
    expect(events.where((event) => event.type == 'error'), hasLength(1));
    expect(events.where((event) => event.type == 'complete'), isEmpty);
  });

  test(
    'initialization timeout is unavailable and kills an unresponsive CLI',
    () async {
      await agent.dispose();
      harness.answerInitialize = false;
      agent = harness.agent(startupTimeout: const Duration(milliseconds: 10));
      final catalog = await agent.catalog();

      expect(catalog.ready, isFalse);
      expect(catalog.models, isEmpty);
      expect(catalog.message, contains('initialization'));
      await harness.exited();
    },
  );

  test(
    'close racing startup never writes a model prompt or leaks a child',
    () async {
      await agent.catalog();
      final gate = Completer<void>();
      harness.startGate = gate.future;
      final sending = agent.send('chat', 'Hello', _selection);
      final assertion = expectLater(sending, throwsStateError);
      await settle();
      await agent.closeSession('chat');
      gate.complete();
      await assertion;
      await settle();

      expect(harness.processes.last.exited, isTrue);
      expect(
        harness.processes.last.frames.where((frame) => frame['type'] == 'user'),
        isEmpty,
      );
      expect(
        events.where((event) => event.type == 'interrupted'),
        hasLength(1),
      );
    },
  );

  test('late startup after timeout is reaped', () async {
    await agent.dispose();
    agent = harness.agent(startupTimeout: const Duration(milliseconds: 10));
    final gate = Completer<void>();
    harness.startGate = gate.future;
    final catalog = await agent.catalog();
    expect(catalog.ready, isFalse);

    gate.complete();
    await settle();
    expect(harness.processes, hasLength(2));
    await harness.exited();
  });

  test('dispose is idempotent and refuses new work', () async {
    final process = await send();
    await Future.wait([agent.dispose(), agent.dispose()]);
    expect(process.exited, isTrue);
    expect(() => agent.catalog(), throwsStateError);
    await expectLater(
      agent.send('chat', 'Hello', _selection),
      throwsStateError,
    );
  });

  test(
    'switching models reserves the session before asynchronous shutdown',
    () async {
      final previous = await send();
      previous.completeTurn();
      await settle();
      final gate = Completer<void>();
      harness.startGate = gate.future;
      const selection = AgentSelection(
        runtime: AgentRuntime.claude,
        model: 'fixture-small',
      );

      final switching = agent.send('chat', 'Different model', selection);
      await expectLater(
        agent.send('chat', 'Concurrent turn', selection),
        throwsStateError,
      );
      gate.complete();
      await switching;

      expect(previous.exited, isTrue);
      expect(harness.launches.last.arguments, contains('--resume=$_resumeId'));
      expect(
        harness.launches.last.arguments,
        contains('--model=fixture-small'),
      );
      expect(harness.processes.last.frames.last['type'], 'user');
    },
  );

  test('changing access restarts the session with resume', () async {
    final previous = await send();
    previous.completeTurn();
    await settle();
    await agent.send('chat', 'Same access', _selection);
    expect(harness.processes.last, same(previous));
    previous.completeTurn();
    await settle();

    await agent.send(
      'chat',
      'Full access',
      _selection,
      access: AgentAccess.full,
    );
    expect(previous.exited, isTrue);
    final arguments = harness.launches.last.arguments;
    expect(arguments, contains('--resume=$_resumeId'));
    expect(
      arguments[arguments.indexOf('--permission-mode') + 1],
      'bypassPermissions',
    );
    expect(harness.processes.last.frames.last, {
      'type': 'user',
      'message': {'role': 'user', 'content': 'Full access'},
      'parent_tool_use_id': null,
      'session_id': _resumeId,
    });
  });

  test('changing effort restarts the session with resume', () async {
    final previous = await send();
    previous.completeTurn();
    await settle();
    const selection = AgentSelection(
      runtime: AgentRuntime.claude,
      model: 'fixture-model',
      effort: 'low',
    );
    await agent.send('chat', 'Different effort', selection);

    expect(previous.exited, isTrue);
    expect(harness.launches.last.arguments, contains('--resume=$_resumeId'));
    expect(harness.launches.last.arguments, contains('--effort=low'));
    expect(harness.processes.last.frames.last['type'], 'user');
  });

  test('accepts canonical default for Build manual acknowledgements', () async {
    harness.permissionModeResponse = {'current_permission_mode': 'default'};
    final process = await send();
    expect(process.permissionModeRequests.single['mode'], 'manual');
    expect(process.frames.last['type'], 'user');
  });

  test('rejects a Plan startup that does not confirm plan mode', () async {
    await agent.catalog();
    harness.reportedMode = 'acceptEdits';
    await expectLater(
      agent.send('chat', 'Must not be delivered', _planSelection),
      throwsStateError,
    );
    await settle();
    final process = harness.processes.last;
    expect(process.frames.where((frame) => frame['type'] == 'user'), isEmpty);
    expect(events.single.type, 'error');
    expect(events.single.data['message'], contains('Plan mode'));
    expect(process.exited, isTrue);
  });

  test(
    'interrupt during permission acknowledgement prevents prompting',
    () async {
      await agent.catalog();
      final gate = Completer<void>();
      harness.permissionModeGate = gate.future;
      final sending = agent.send(
        'chat',
        'Must not be delivered',
        _planSelection,
      );
      final assertion = expectLater(sending, throwsStateError);
      await settle();
      await settle();
      await agent.interrupt('chat');
      await assertion;
      gate.complete();
      await settle();

      expect(
        events.where((event) => event.type == 'interrupted'),
        hasLength(1),
      );
      expect(events.where((event) => event.type == 'error'), isEmpty);
      expect(
        harness.processes.last.frames.where((frame) => frame['type'] == 'user'),
        isEmpty,
      );
      expect(harness.processes.last.exited, isTrue);
    },
  );

  test('interrupt during initialization prevents prompt delivery', () async {
    await agent.catalog();
    harness.answerInitialize = false;
    final sending = agent.send('chat', 'Must not be delivered', _selection);
    final assertion = expectLater(sending, throwsStateError);
    await settle();
    await agent.interrupt('chat');
    await assertion;

    expect(events.where((event) => event.type == 'interrupted'), hasLength(1));
    expect(events.where((event) => event.type == 'error'), isEmpty);
    expect(
      harness.processes.last.frames.where((frame) => frame['type'] == 'user'),
      isEmpty,
    );
    expect(harness.processes.last.exited, isTrue);
  });

  test(
    'turn deadline terminates the process with an outcome warning',
    () async {
      await agent.dispose();
      agent = harness.agent(turnTimeout: const Duration(milliseconds: 20));
      await subscription.cancel();
      subscription = agent.events.listen(events.add);
      final process = await send();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(process.exited, isTrue);
      expect(events.where((event) => event.type == 'error'), hasLength(1));
      expect(events.last.data['message'], contains('side effects'));
    },
  );

  test('permission queue is bounded and overflow is denied', () async {
    final process = await send();
    for (var i = 0; i < 33; i++) {
      process.permission('request-$i');
    }
    await settle();
    await settle();

    expect(events.where((event) => event.type == 'approval'), hasLength(32));
    final response = process.frames.last['response']! as Map;
    expect(response['request_id'], 'request-32');
    expect((response['response']! as Map)['behavior'], 'deny');
  });

  test('live-session limit rejects new subprocesses', () async {
    await agent.dispose();
    agent = harness.agent(maxSessions: 1);
    final process = await send();
    await expectLater(
      agent.send('second-chat', 'Hello', _selection),
      throwsStateError,
    );
    expect(harness.processes.last, same(process));
  });

  test(
    'installed CLI catalog initializes without a billable user turn',
    () async {
      final installed = ClaudeAgent(root: Directory.current.path);
      try {
        final catalog = await installed.catalog();
        expect(catalog.ready, isTrue, reason: catalog.message);
        expect(catalog.models, isNotEmpty);
        expect(catalog.models.every((model) => model.id.isNotEmpty), isTrue);
      } finally {
        await installed.dispose();
      }
    },
    skip: Platform.environment['EZ_AGENT_TEST_CLAUDE_CATALOG'] != '1',
  );
}

class _Harness {
  bool loggedIn = true;
  bool answerInitialize = true;
  // Stream-json children ignore stdin EOF and wait to be killed.
  bool lingering = false;
  Exception? startError;
  Future<void>? startGate;
  Future<void>? authGate;
  Map<String, Object?> initialization = _initialization;
  // Reported instead of the launched --permission-mode when set.
  String? reportedMode;
  Future<void>? permissionModeGate;
  bool rejectPermissionMode = false;
  Map<String, Object?>? permissionModeResponse;
  int permissionModeRequests = 0;
  List<Map<String, Object?>> pendingPermissions = [];
  bool contextUsageSupported = false;
  Map<String, Object?>? contextUsageResponse;
  Future<void>? contextUsageGate;
  int contextUsageRequests = 0;
  bool titleSupported = false;
  Map<String, Object?>? titleResponse;
  Future<void>? titleGate;
  int titleRequests = 0;
  final launches = <({List<String> arguments, String directory})>[];
  final processes = <_FakeProcess>[];

  ClaudeAgent agent({
    Duration startupTimeout = const Duration(seconds: 1),
    Duration discoveryTimeout = const Duration(seconds: 5),
    Duration approvalTimeout = const Duration(seconds: 1),
    Duration turnTimeout = const Duration(minutes: 1),
    Duration shutdownTimeout = const Duration(milliseconds: 10),
    int maxLineBytes = 1024 * 1024,
    int maxSessions = 8,
  }) => ClaudeAgent(
    root: '.',
    starter: start,
    startupTimeout: startupTimeout,
    discoveryTimeout: discoveryTimeout,
    approvalTimeout: approvalTimeout,
    turnTimeout: turnTimeout,
    shutdownTimeout: shutdownTimeout,
    controlTimeout: const Duration(milliseconds: 100),
    maxLineBytes: maxLineBytes,
    maxSessions: maxSessions,
  );

  /// Completes once every started child has exited.
  Future<void> exited() =>
      Future.wait([for (final process in processes) process.exitCode])
          .timeout(const Duration(seconds: 1));

  Future<Process> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  }) async {
    if (startError != null) throw startError!;
    launches.add((arguments: arguments, directory: workingDirectory));
    await startGate;
    final auth = arguments.first == 'auth';
    final process = _FakeProcess(exitOnClose: !auth && !lingering);
    processes.add(process);
    if (auth) {
      void answer() {
        if (process.exited) return;
        process.output.add(utf8.encode(jsonEncode({'loggedIn': loggedIn})));
        process.exit(0);
      }

      if (authGate case final gate?) {
        unawaited(gate.then((_) => answer()));
      } else {
        answer();
      }
    } else {
      final mode = arguments[arguments.indexOf('--permission-mode') + 1];
      process
        ..currentMode = reportedMode ?? mode
        ..onFrame = (frame) {
          if (frame['type'] != 'control_request') return;
          final request = frame['request']! as Map;
          if (request['subtype'] == 'initialize' && !answerInitialize) return;
          if (request['subtype'] == 'set_permission_mode') {
            permissionModeRequests++;
            process.permissionModeRequests.add(request.cast<String, Object?>());
            void answer() {
              if (process.exited) return;
              if (rejectPermissionMode) {
                process.emit({
                  'type': 'control_response',
                  'response': {
                    'subtype': 'error',
                    'request_id': frame['request_id'],
                    'error': 'Permission mode change rejected.',
                  },
                });
                return;
              }
              final requested = request['mode'];
              if (requested is String) process.currentMode = requested;
              process.emit({
                'type': 'control_response',
                'response': {
                  'subtype': 'success',
                  'request_id': frame['request_id'],
                  'response':
                      permissionModeResponse ??
                      {'current_permission_mode': process.currentMode},
                },
              });
            }

            if (permissionModeGate case final gate?) {
              unawaited(gate.then((_) => answer()));
            } else {
              answer();
            }
            return;
          }
          if (request['subtype'] == 'generate_session_title') {
            titleRequests++;
            void answer() {
              if (process.exited) return;
              process.emit({
                'type': 'control_response',
                'response': {
                  'subtype': titleSupported ? 'success' : 'error',
                  'request_id': frame['request_id'],
                  if (titleSupported)
                    'response': titleResponse ?? const <String, Object?>{}
                  else
                    'error': 'Unsupported control request.',
                },
              });
            }

            if (titleGate case final gate?) {
              unawaited(gate.then((_) => answer()));
            } else {
              answer();
            }
            return;
          }
          if (request['subtype'] == 'get_context_usage') {
            contextUsageRequests++;
            void answer() {
              if (process.exited) return;
              process.emit({
                'type': 'control_response',
                'response': {
                  'subtype': contextUsageSupported ? 'success' : 'error',
                  'request_id': frame['request_id'],
                  if (contextUsageSupported)
                    'response':
                        contextUsageResponse ?? const <String, Object?>{}
                  else
                    'error': 'Unsupported control request.',
                },
              });
            }

            if (contextUsageGate case final gate?) {
              unawaited(gate.then((_) => answer()));
            } else {
              answer();
            }
            return;
          }
          process.emit({
            'type': 'control_response',
            'response': {
              'subtype': 'success',
              'request_id': frame['request_id'],
              'response': request['subtype'] == 'initialize'
                  ? {
                      ...initialization,
                      'current_permission_mode': reportedMode ?? mode,
                    }
                  : <String, Object?>{},
              if (request['subtype'] == 'initialize')
                'pending_permission_requests': pendingPermissions,
            },
          });
        };
    }
    return process;
  }

  Future<void> close() async {
    for (final process in processes) {
      process.exit(0);
      await process.inputSubscription.cancel();
      await process.input.close();
    }
  }
}

class _FakeProcess implements Process {
  new({required this.exitOnClose}) {
    stdin = IOSink(input.sink);
    inputSubscription = input.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            final frame = (jsonDecode(line) as Map).cast<String, Object?>();
            frames.add(frame);
            onFrame?.call(frame);
          },
          onDone: () {
            if (exitOnClose) exit(0);
          },
        );
  }

  final bool exitOnClose;
  final input = StreamController<List<int>>();
  final output = StreamController<List<int>>();
  final errors = StreamController<List<int>>();
  final _exit = Completer<int>();
  final frames = <Map<String, Object?>>[];
  final permissionModeRequests = <Map<String, Object?>>[];
  String? currentMode;
  void Function(Map<String, Object?>)? onFrame;
  // Cancelled by _Harness.close after every test, including failed assertions.
  // ignore: cancel_subscriptions
  late final StreamSubscription<String> inputSubscription;
  bool get exited => _exit.isCompleted;

  @override
  late final IOSink stdin;

  @override
  Stream<List<int>> get stdout => output.stream;

  @override
  Stream<List<int>> get stderr => errors.stream;

  @override
  int get pid => 1;

  @override
  Future<int> get exitCode => _exit.future;

  void emit(Map<String, Object?> frame) {
    if (!exited) output.add(utf8.encode('${jsonEncode(frame)}\n'));
  }

  void permission(
    String id, {
    String tool = 'Bash',
    Object input = const <String, Object?>{'command': 'fixture'},
    String? blockedPath,
  }) => emit({
    'type': 'control_request',
    'request_id': id,
    'request': {
      'subtype': 'can_use_tool',
      'tool_name': tool,
      'input': input,
      'blocked_path': ?blockedPath,
    },
  });

  void completeTurn({String result = ''}) => emit({
    'type': 'result',
    'subtype': 'success',
    'is_error': false,
    'result': result,
    'session_id': _resumeId,
  });

  void exit(int code) {
    if (exited) return;
    _exit.complete(code);
    unawaited(output.close());
    unawaited(errors.close());
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    exit(-1);
    return true;
  }
}
