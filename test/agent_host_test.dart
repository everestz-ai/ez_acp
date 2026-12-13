import 'dart:async';
import 'dart:convert';

import 'package:ez_agent/agents.dart';
import 'package:ez_agent/src/agent.dart';
import 'package:ez_agent/src/agent_host.dart';
import 'package:test/test.dart';

void main() {
  late _Agent codex;
  late _Agent claude;
  late AgentHost host;
  var id = 0;

  Future<Map<String, Object?>> command(
    String method, [
    Map<String, Object?> params = const {},
  ]) =>
      host.handle(jsonEncode({'id': ++id, 'method': method, 'params': params}));

  Map<String, Object?> prompt({
    String runtime = 'codex',
    String model = 'test',
  }) => {
    'sessionId': 'session-1',
    'prompt': 'Explain this project',
    'selection': {'runtime': runtime, 'model': model, 'effort': 'low'},
  };

  setUp(() {
    codex = _Agent(AgentRuntime.codex);
    claude = _Agent(AgentRuntime.claude);
    host = AgentHost({AgentRuntime.codex: codex, AgentRuntime.claude: claude});
  });

  tearDown(() => host.dispose());

  test('agent mode is backward compatible and strictly validated', () {
    expect(
      AgentSelection.fromJson({'runtime': 'codex', 'model': 'test'}).mode,
      AgentMode.build,
    );
    const plan = AgentSelection(
      runtime: AgentRuntime.codex,
      model: 'test',
      mode: AgentMode.plan,
    );
    expect(plan.toJson(), {
      'runtime': 'codex',
      'model': 'test',
      'mode': 'plan',
    });
    expect(AgentSelection.fromJson(plan.toJson()).mode, AgentMode.plan);
    expect(
      () => AgentSelection.fromJson({
        'runtime': 'codex',
        'model': 'test',
        'mode': 'invalid',
      }),
      throwsFormatException,
    );
  });

  test(
    'discovers on first send and rejects unknown models without sending',
    () async {
      expect(await command('send', prompt(model: 'absent')), contains('error'));
      expect(codex.discoveries, 1);
      expect(codex.sent, isEmpty);
      expect(await command('send', prompt()), contains('result'));
      expect(codex.discoveries, 1);
      expect(codex.sent, ['session-1']);

      claude.ready = false;
      expect(
        await command('send', {
          ...prompt(runtime: 'claude'),
          'sessionId': 'session-2',
        }),
        contains('error'),
      );
      expect(claude.discoveries, 1);
      expect(claude.sent, isEmpty);
    },
  );

  test(
    'forwards Plan and permits mode-only changes on the same session',
    () async {
      final request = prompt()
        ..['selection'] = {
          ...prompt()['selection']! as Map<String, Object?>,
          'mode': 'plan',
        };
      expect(await command('send', request), contains('result'));
      expect(codex.selections.single.mode, AgentMode.plan);

      final build = prompt()
        ..['selection'] = {
          ...prompt()['selection']! as Map<String, Object?>,
          'mode': 'build',
        };
      expect(await command('send', build), contains('result'));
      expect(codex.selections.last.mode, AgentMode.build);
    },
  );

  test('allows same-runtime model and custom-provider changes', () async {
    expect(await command('send', prompt()), contains('result'));
    expect(
      await command('send', {
        'sessionId': 'session-1',
        'prompt': 'Continue with the custom model',
        'selection': {
          'runtime': 'codex',
          'model': 'custom/gpt-next',
          'custom': true,
        },
      }),
      contains('result'),
    );
    expect(codex.selections.last.model, 'custom/gpt-next');
    expect(codex.selections.last.custom, isTrue);
  });

  test('rediscovers a runtime after an unavailable catalog', () async {
    codex.ready = false;
    expect(await command('send', prompt()), contains('error'));
    codex.ready = true;
    expect(await command('send', prompt()), contains('result'));
    expect(codex.discoveries, 2);
  });

  test('rejects invalid agent modes without sending', () async {
    final request = prompt()
      ..['selection'] = {
        ...prompt()['selection']! as Map<String, Object?>,
        'mode': 'unsupported',
      };
    expect(await command('send', request), contains('error'));
    expect(codex.sent, isEmpty);
  });

  test('discovers only the requested runtime', () async {
    claude.gate = Completer<void>();
    final slow = command('catalog', {'runtime': 'claude'});
    final fast = await command('catalog', {'runtime': 'codex'});
    expect(((fast['result']! as Map)['catalogs']! as List).single, {
      'runtime': 'codex',
      'models': [
        {
          'id': 'test',
          'name': 'Test model',
          'efforts': ['low'],
        },
      ],
      'ready': true,
    });
    claude.gate!.complete();
    final catalogs = ((await slow)['result']! as Map)['catalogs']! as List;
    expect(catalogs.map((catalog) => (catalog as Map)['runtime']), ['claude']);
    expect([codex.discoveries, claude.discoveries], [1, 1]);

    for (final runtime in ['gemini', 1]) {
      expect(
        await command('catalog', {'runtime': runtime}),
        containsPair('error', 'Invalid runtime.'),
      );
    }
    expect([codex.discoveries, claude.discoveries], [1, 1]);
  });

  test('refuses requests beyond the pending limit and keeps serving', () async {
    codex.gate = Completer<void>();
    final replies = <Map<String, Object?>>[];
    String catalog(int id) => jsonEncode({
      'id': id,
      'method': 'catalog',
      'params': {'runtime': 'codex'},
    });
    for (var id = 1; id <= 16; id++) {
      host.submit(catalog(id), replies.add);
    }
    host
      ..submit(catalog(17), replies.add)
      ..submit('{"id": "18"}', replies.add)
      ..submit('not json', replies.add);
    const error = 'Too many local agent requests. Wait and try again.';
    expect(replies, [
      {'type': 'response', 'id': 17, 'error': error},
      {'type': 'response', 'id': null, 'error': error},
      {'type': 'response', 'id': null, 'error': error},
    ]);

    codex.gate!.complete();
    await pumpEventQueue();
    expect(
      replies.skip(3).map((reply) => reply['id']),
      unorderedEquals([for (var id = 1; id <= 16; id++) id]),
    );
    expect(replies.skip(3), everyElement(contains('result')));
    host.submit(catalog(19), replies.add);
    await pumpEventQueue();
    expect(replies.last, containsPair('id', 19));
    expect(replies.last, contains('result'));
  });

  test(
    'routes exact selection and prevents cross-runtime continuation',
    () async {
      await command('catalog');
      expect(await command('send', prompt()), contains('result'));
      expect(codex.sent, ['session-1']);
      expect(
        await command('send', prompt(runtime: 'claude')),
        contains('error'),
      );
      expect(claude.sent, isEmpty);
    },
  );

  test('passes access to the runtime and defaults to ask', () async {
    expect(await command('send', prompt()), contains('result'));
    expect(
      await command('send', {...prompt(), 'access': 'full'}),
      contains('result'),
    );
    expect(
      await command('send', {...prompt(), 'access': 'modified'}),
      contains('result'),
    );
    expect(
      await command('send', {...prompt(), 'access': null}),
      contains('result'),
    );
    expect(codex.accesses, [
      AgentAccess.ask,
      AgentAccess.full,
      AgentAccess.modified,
      AgentAccess.ask,
    ]);

    for (final access in ['root', 'Full', '', 1, true]) {
      expect(
        await command('send', {...prompt(), 'access': access}),
        containsPair('error', 'Invalid access mode.'),
        reason: '$access',
      );
    }
    expect(codex.sent, hasLength(4));
  });

  test('validates custom models without requiring catalog entries', () async {
    var sessions = 0;
    Future<Map<String, Object?>> custom(
      String model, {
      String runtime = 'codex',
      Object? custom = true,
      String? effort,
    }) => command('send', {
      ...prompt(),
      'sessionId': 'custom-${++sessions}',
      'selection': {
        'runtime': runtime,
        'model': model,
        'effort': ?effort,
        'custom': custom,
      },
    });

    expect(await custom('gpt-next/preview:2026@eu[1m]'), contains('result'));
    expect(codex.selections.single.model, 'gpt-next/preview:2026@eu[1m]');
    expect(codex.selections.single.custom, isTrue);

    const invalidId = 'Enter a valid custom model ID.';
    for (final model in [
      '',
      '-flag',
      '.hidden',
      'has space',
      'a"b',
      'a' * 161,
    ]) {
      expect(
        await custom(model),
        containsPair('error', invalidId),
        reason: model,
      );
    }
    expect(
      await custom('gpt-next', effort: 'low'),
      containsPair('error', invalidId),
    );
    for (final flag in ['yes', 1]) {
      expect(
        await custom('gpt-next', custom: flag),
        containsPair('error', 'Invalid prompt or model selection.'),
      );
    }
    const unavailable = 'Refresh and select an available model first.';
    expect(
      await custom('gpt-next', custom: false),
      containsPair('error', unavailable),
    );
    claude.ready = false;
    expect(
      await custom('claude-next', runtime: 'claude'),
      containsPair('error', unavailable),
    );
    expect(codex.sent, hasLength(1));
    expect(claude.sent, isEmpty);
  });

  test('rolls back failed initial acceptance', () async {
    await command('catalog');
    codex.fail = true;
    expect(await command('send', prompt()), contains('error'));
    expect(
      await command('send', prompt(runtime: 'claude')),
      contains('result'),
    );
  });

  test(
    'routes approvals, interrupt, close and refuses stale sessions',
    () async {
      await command('catalog');
      await command('send', prompt());
      await command('approve', {
        'sessionId': 'session-1',
        'requestId': 'approval-1',
        'allow': false,
      });
      expect(codex.approvals, ['approval-1:false']);
      await command('interrupt', {'sessionId': 'session-1'});
      expect(codex.interrupted, ['session-1']);
      await command('close', {'sessionId': 'session-1'});
      expect(codex.closed, ['session-1']);
      expect(
        await command('interrupt', {'sessionId': 'session-1'}),
        contains('error'),
      );
    },
  );

  test(
    'malformed input fails closed and does not expose raw exceptions',
    () async {
      expect(await host.handle('not json'), contains('error'));
      expect(
        await command('send', {'sessionId': '../outside'}),
        contains('error'),
      );
      expect(
        await command('send', {
          ...prompt(),
          'selection': {'runtime': 'unknown', 'model': 'test'},
        }),
        contains('error'),
      );
      await command('catalog');
      codex.fail = true;
      final response = await command('send', prompt());
      expect(jsonEncode(response), isNot(contains('secret')));
    },
  );

  test('forwards events with session identity and disposes once', () async {
    final next = host.events.first;
    codex.output.add(
      const AgentEvent(
        sessionId: 'session-1',
        type: 'text',
        data: {'delta': 'hello'},
      ),
    );
    expect((await next).sessionId, 'session-1');
    await host.dispose();
    await host.dispose();
    expect(codex.disposals, 1);
    expect(claude.disposals, 1);
  });
}

class _Agent implements LocalAgent {
  new(this.runtime);

  final AgentRuntime runtime;
  final output = StreamController<AgentEvent>.broadcast();
  final sent = <String>[];
  final selections = <AgentSelection>[];
  final accesses = <AgentAccess>[];
  final approvals = <String>[];
  final interrupted = <String>[];
  final closed = <String>[];
  Completer<void>? gate;
  bool fail = false;
  bool ready = true;
  int discoveries = 0;
  int disposals = 0;

  @override
  Stream<AgentEvent> get events => output.stream;

  @override
  Future<AgentCatalog> catalog() async {
    discoveries++;
    await gate?.future;
    return AgentCatalog(
      runtime: runtime,
      ready: ready,
      models: [
        if (ready)
          const AgentModel(id: 'test', name: 'Test model', efforts: ['low']),
      ],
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
    if (fail) throw const FormatException('secret');
    sent.add(sessionId);
    selections.add(selection);
    accesses.add(access);
  }

  @override
  Future<void> approve(
    String sessionId,
    String requestId, {
    required bool allow,
  }) async => approvals.add('$requestId:$allow');

  @override
  Future<void> interrupt(String sessionId) async => interrupted.add(sessionId);

  @override
  Future<void> closeSession(String sessionId) async => closed.add(sessionId);

  @override
  Future<void> dispose() async {
    disposals++;
    if (gate?.isCompleted == false) gate!.complete();
    await output.close();
  }
}
