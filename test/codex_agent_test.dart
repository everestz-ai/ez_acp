import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ez_agent/agents.dart';
import 'package:ez_agent/src/codex_agent.dart';
import 'package:test/test.dart';

const _selection = AgentSelection(
  runtime: AgentRuntime.codex,
  model: 'account-model',
  effort: 'medium',
);

void main() {
  late _CodexProcess process;
  late List<_CodexProcess> servers;
  late CodexAgent agent;
  late List<AgentEvent> events;
  late StreamSubscription<AgentEvent> subscription;
  var starts = 0;

  setUp(() {
    process = _CodexProcess();
    servers = [process];
    starts = 0;
    agent = CodexAgent(
      root: 'shared-project',
      // Each start takes the next fake app-server; extra starts throw.
      startProcess: (executable, arguments, {workingDirectory}) =>
          servers[starts++].start(
            executable,
            arguments,
            workingDirectory: workingDirectory,
          ),
    );
    events = [];
    subscription = agent.events.listen(events.add);
  });

  tearDown(() async {
    await agent.dispose();
    await subscription.cancel();
  });

  test('initializes and discovers account models with pagination', () async {
    process.handle = (request) {
      if (request['method'] != 'model/list') return false;
      final cursor = _params(request)['cursor'];
      process.respond(request, {
        'data': [
          if (cursor == null)
            _model('account-model')
          else
            _model('second-model'),
        ],
        'nextCursor': cursor == null ? 'next-page' : null,
      });
      return true;
    };
    final catalog = await agent.catalog();

    expect(catalog.ready, isTrue);
    expect(catalog.runtime, AgentRuntime.codex);
    expect(catalog.models.map((m) => m.id), ['account-model', 'second-model']);
    expect(catalog.models.first.efforts, ['medium']);
    expect(process.executable, Platform.isWindows ? 'codex.exe' : 'codex');
    expect(process.arguments, ['app-server', '--listen', 'stdio://']);
    expect(process.workingDirectory, 'shared-project');
    expect(process.requests.take(3).map((r) => r['method']), [
      'initialize',
      'initialized',
      'account/read',
    ]);
    final capabilities =
        _params(process.requests.first)['capabilities']! as Map;
    expect(capabilities['requiredHumanApproval'], isTrue);
    expect(process.requests.where((r) => r['method'] == 'turn/start'), isEmpty);
  });

  test('rejects a non-.exe Codex executable on Windows', () {
    if (!Platform.isWindows) return;
    expect(
      () => CodexAgent(root: 'shared-project', executable: 'codex'),
      throwsArgumentError,
    );
  });

  test('signed-out catalog is not ready and cannot start a turn', () async {
    process.handle = (request) {
      if (request['method'] != 'account/read') return false;
      process.respond(request, {'requiresOpenaiAuth': true, 'account': null});
      return true;
    };

    expect((await agent.catalog()).ready, isFalse);
    await expectLater(agent.send('s', 'hello', _selection), throwsException);
    expect(process.requests.where((r) => r['method'] == 'model/list'), isEmpty);
    expect(
      process.requests.where((r) => r['method'] == 'thread/start'),
      isEmpty,
    );
    await _pump();
    expect(events.map((e) => e.type), ['error']);
  });

  test(
    'rejects undiscovered models and efforts before thread creation',
    () async {
      await expectLater(
        agent.send(
          's',
          'hello',
          const AgentSelection(runtime: AgentRuntime.codex, model: 'invented'),
        ),
        throwsException,
      );
      await expectLater(
        agent.send(
          's',
          'hello',
          const AgentSelection(
            runtime: AgentRuntime.codex,
            model: 'account-model',
            effort: 'invented',
          ),
        ),
        throwsException,
      );
      expect(
        process.requests.where((r) => r['method'] == 'thread/start'),
        isEmpty,
      );
    },
  );

  test(
    'reuses a ready catalog and rediscovers an uncovered selection',
    () async {
      Iterable<Object?> listed() =>
          process.requests.where((r) => r['method'] == 'model/list');
      await agent.send('a', 'hello', _selection);
      await agent.send('b', 'hello', _selection);
      expect(listed(), hasLength(1));
      expect(
        process.requests.where((r) => r['method'] == 'account/read'),
        hasLength(1),
      );

      await expectLater(
        agent.send(
          'c',
          'hello',
          const AgentSelection(runtime: AgentRuntime.codex, model: 'newer'),
        ),
        throwsException,
      );
      expect(listed(), hasLength(2));
    },
  );

  test(
    'maps access to thread policies without a first-turn override',
    () async {
      for (final (access, approval, sandbox) in [
        (AgentAccess.full, 'never', 'danger-full-access'),
        (AgentAccess.modified, 'on-request', 'workspace-write'),
        (AgentAccess.ask, 'untrusted', 'workspace-write'),
      ]) {
        await agent.send(access.name, 'hello', _selection, access: access);
        final thread = _params(
          process.requests.lastWhere((r) => r['method'] == 'thread/start'),
        );
        expect(thread['approvalPolicy'], approval, reason: access.name);
        expect(thread['sandbox'], sandbox, reason: access.name);
        final turn = _params(
          process.requests.lastWhere((r) => r['method'] == 'turn/start'),
        );
        expect(turn['approvalPolicy'], approval, reason: access.name);
        expect(turn, isNot(contains('sandboxPolicy')), reason: access.name);
      }
    },
  );

  test('sends exact Build and Plan payloads', () async {
    final plan = _selection.copyWith(mode: AgentMode.plan);
    await agent.send(
      'build',
      'hello',
      _selection,
      access: AgentAccess.modified,
    );
    await agent.send('plan', 'hello', plan, access: AgentAccess.full);

    expect(
      process.requests
          .where((r) => r['method'] == 'thread/start')
          .map(_params)
          .toList(),
      [
        {
          'model': 'account-model',
          'cwd': 'shared-project',
          'approvalPolicy': 'on-request',
          'sandbox': 'workspace-write',
        },
        {
          'model': 'account-model',
          'cwd': 'shared-project',
          'approvalPolicy': 'never',
          'sandbox': 'read-only',
        },
      ],
    );
    expect(
      process.requests
          .where((r) => r['method'] == 'turn/start')
          .map(_params)
          .toList(),
      [
        {
          'threadId': 'thread-1',
          'model': 'account-model',
          'effort': 'medium',
          'approvalPolicy': 'on-request',
          'collaborationMode': {
            'mode': 'default',
            'settings': {
              'model': 'account-model',
              'reasoning_effort': 'medium',
              'developer_instructions': null,
            },
          },
          'input': [
            {'type': 'text', 'text': 'hello', 'textElements': <Object?>[]},
          ],
        },
        {
          'threadId': 'thread-2',
          'model': 'account-model',
          'effort': 'medium',
          'approvalPolicy': 'never',
          'collaborationMode': {
            'mode': 'plan',
            'settings': {
              'model': 'account-model',
              'reasoning_effort': 'medium',
              'developer_instructions': null,
            },
          },
          'input': [
            {'type': 'text', 'text': 'hello', 'textElements': <Object?>[]},
          ],
        },
      ],
    );
  });

  test('Plan overrides every access level with read-only policies', () async {
    final plan = _selection.copyWith(mode: AgentMode.plan);
    for (final access in AgentAccess.values) {
      await agent.send(access.name, 'hello', plan, access: access);
      final thread = _params(
        process.requests.lastWhere((r) => r['method'] == 'thread/start'),
      );
      expect(thread['approvalPolicy'], 'never', reason: access.name);
      expect(thread['sandbox'], 'read-only', reason: access.name);
      final turn = _params(
        process.requests.lastWhere((r) => r['method'] == 'turn/start'),
      );
      expect(turn['approvalPolicy'], 'never', reason: access.name);
      expect(turn, isNot(contains('sandboxPolicy')), reason: access.name);
      expect(turn['collaborationMode'], {
        'mode': 'plan',
        'settings': {
          'model': 'account-model',
          'reasoning_effort': 'medium',
          'developer_instructions': null,
        },
      }, reason: access.name);
    }
  });

  test('switches Plan and Build on the same thread and process', () async {
    final plan = _selection.copyWith(mode: AgentMode.plan);
    await agent.send('s', 'build', _selection, access: AgentAccess.modified);
    process.finish();
    await _pump();

    await agent.send('s', 'plan', plan, access: AgentAccess.full);
    process.finish(turnId: 'turn-2');
    await _pump();

    await agent.send('s', 'build', _selection, access: AgentAccess.full);
    final turns = process.requests
        .where((r) => r['method'] == 'turn/start')
        .map(_params)
        .toList();
    expect(turns.map((turn) => turn['threadId']), [
      'thread-1',
      'thread-1',
      'thread-1',
    ]);
    expect(turns.map((turn) => turn['approvalPolicy']), [
      'on-request',
      'never',
      'never',
    ]);
    expect(turns.map((turn) => (turn['collaborationMode']! as Map)['mode']), [
      'default',
      'plan',
      'default',
    ]);
    expect(turns.map((turn) => turn['sandboxPolicy']), [
      null,
      {'type': 'readOnly'},
      {'type': 'dangerFullAccess'},
    ]);
    expect(starts, 1);
    expect(
      process.requests.where(
        (r) => r['method'] == 'thread/start' || r['method'] == 'thread/resume',
      ),
      hasLength(1),
    );
  });

  test('switches models on the same thread and process', () async {
    await agent.send('s', 'first', _selection);
    process.finish();
    await _pump();
    const custom = AgentSelection(
      runtime: AgentRuntime.codex,
      model: 'custom/gpt-next',
      custom: true,
    );
    await agent.send('s', 'second', custom);
    await _pump();

    expect(
      process.requests.where((request) => request['method'] == 'thread/start'),
      hasLength(1),
    );
    final turns = process.requests
        .where((request) => request['method'] == 'turn/start')
        .map(_params)
        .toList();
    expect(turns.map((turn) => turn['model']), [
      'account-model',
      'custom/gpt-next',
    ]);
    expect(turns.every((turn) => turn['threadId'] == 'thread-1'), isTrue);
  });

  test('resumes a thread in Plan with read-only policies', () async {
    final plan = _selection.copyWith(mode: AgentMode.plan);
    await agent.send(
      's',
      'hello',
      plan,
      resumeId: 'saved-thread',
      access: AgentAccess.full,
    );

    expect(
      _params(
        process.requests.singleWhere((r) => r['method'] == 'thread/resume'),
      ),
      {
        'threadId': 'saved-thread',
        'excludeTurns': true,
        'model': 'account-model',
        'cwd': 'shared-project',
        'approvalPolicy': 'never',
        'sandbox': 'read-only',
      },
    );
    final turn = _params(
      process.requests.singleWhere((r) => r['method'] == 'turn/start'),
    );
    expect(turn['approvalPolicy'], 'never');
    expect(turn, isNot(contains('sandboxPolicy')));
    expect(turn['collaborationMode'], {
      'mode': 'plan',
      'settings': {
        'model': 'account-model',
        'reasoning_effort': 'medium',
        'developer_instructions': null,
      },
    });
  });

  test('forwards existing and late thread names without extra turns', () async {
    process.threadName = '  Saved title  ';
    await agent.send('s', 'hello', _selection, resumeId: 'saved-thread');
    expect(events.map((event) => event.type), ['session', 'title']);
    expect(events.last.data, {'title': 'Saved title'});

    process
      ..finish(threadId: 'saved-thread')
      ..notify('thread/name/updated', {
        'threadId': 'saved-thread',
        'threadName': '  Renamed thread  ',
      })
      ..notify('thread/name/updated', {
        'threadId': 'saved-thread',
        'threadName': '   ',
      })
      ..notify('thread/name/updated', {
        'threadId': 'unknown-thread',
        'threadName': 'Ignored',
      });
    await _pump();

    expect(events.where((event) => event.type == 'title').map((e) => e.data), [
      {'title': 'Saved title'},
      {'title': 'Renamed thread'},
    ]);
    expect(
      process.requests.where((request) => request['method'] == 'turn/start'),
      hasLength(1),
    );
    expect(
      process.requests.where(
        (request) => request['method'] == 'thread/name/set',
      ),
      isEmpty,
    );
  });

  test('resends a rejected Plan sandbox override', () async {
    final plan = _selection.copyWith(mode: AgentMode.plan);
    await agent.send('s', 'build', _selection, access: AgentAccess.modified);
    process.finish();
    await _pump();
    var reject = true;
    process.handle = (request) {
      if (request['method'] != 'turn/start' || !reject) return false;
      reject = false;
      process.output.add(
        utf8.encode(
          '${jsonEncode({
            'id': request['id'],
            'error': {'code': -1, 'message': 'rejected'},
          })}\n',
        ),
      );
      return true;
    };

    await expectLater(
      agent.send('s', 'plan', plan, access: AgentAccess.full),
      throwsException,
    );
    await agent.send('s', 'plan', plan, access: AgentAccess.full);

    final turns = process.requests
        .where((r) => r['method'] == 'turn/start')
        .map(_params)
        .toList();
    expect(turns.map((turn) => turn['sandboxPolicy']), [
      null,
      {'type': 'readOnly'},
      {'type': 'readOnly'},
    ]);
    expect(turns.map((turn) => (turn['collaborationMode']! as Map)['mode']), [
      'default',
      'plan',
      'plan',
    ]);
    expect(turns.map((turn) => turn['approvalPolicy']), [
      'on-request',
      'never',
      'never',
    ]);
  });

  test('overrides the sandbox only when a thread enters or leaves full '
      'access', () async {
    await agent.send(
      's',
      'hello',
      _selection,
      resumeId: 'saved-thread',
      access: AgentAccess.modified,
    );
    final resume = _params(
      process.requests.singleWhere((r) => r['method'] == 'thread/resume'),
    );
    expect(resume['approvalPolicy'], 'on-request');
    expect(resume['sandbox'], 'workspace-write');
    var turns = 1;
    process.finish(threadId: 'saved-thread', turnId: 'turn-$turns');
    await _pump();

    for (final (access, approval, policy) in [
      (AgentAccess.ask, 'untrusted', null),
      (AgentAccess.modified, 'on-request', null),
      (AgentAccess.full, 'never', 'dangerFullAccess'),
      (AgentAccess.full, 'never', null),
      (AgentAccess.ask, 'untrusted', 'workspaceWrite'),
      (AgentAccess.modified, 'on-request', null),
    ]) {
      await agent.send('s', 'again', _selection, access: access);
      final turn = _params(
        process.requests.lastWhere((r) => r['method'] == 'turn/start'),
      );
      final reason = 'turn ${++turns}: ${access.name}';
      expect(turn['threadId'], 'saved-thread', reason: reason);
      expect(turn['approvalPolicy'], approval, reason: reason);
      if (policy == null) {
        expect(turn, isNot(contains('sandboxPolicy')), reason: reason);
      } else {
        expect(turn['sandboxPolicy'], {'type': policy}, reason: reason);
      }
      process.finish(threadId: 'saved-thread', turnId: 'turn-$turns');
      await _pump();
    }
    expect(
      process.requests.where(
        (r) => r['method'] == 'thread/start' || r['method'] == 'thread/resume',
      ),
      hasLength(1),
    );
  });

  test('resends a sandbox override that Codex rejected', () async {
    await agent.send('s', 'hello', _selection);
    process.finish();
    await _pump();
    var reject = true;
    process.handle = (request) {
      if (request['method'] != 'turn/start' || !reject) return false;
      reject = false;
      process.output.add(
        utf8.encode(
          '${jsonEncode({
            'id': request['id'],
            'error': {'code': -1, 'message': 'rejected'},
          })}\n',
        ),
      );
      return true;
    };
    await expectLater(
      agent.send('s', 'full', _selection, access: AgentAccess.full),
      throwsException,
    );
    await agent.send('s', 'full', _selection, access: AgentAccess.full);

    final turns = process.requests
        .where((r) => r['method'] == 'turn/start')
        .map(_params)
        .toList();
    expect(turns.map((turn) => turn['sandboxPolicy']), [
      null,
      {'type': 'dangerFullAccess'},
      {'type': 'dangerFullAccess'},
    ]);
  });

  test('passes a custom model through without catalog membership', () async {
    const custom = AgentSelection(
      runtime: AgentRuntime.codex,
      model: 'gpt-next',
      custom: true,
    );
    await agent.send('s', 'hello', custom);
    final thread = _params(
      process.requests.singleWhere((r) => r['method'] == 'thread/start'),
    );
    expect(thread['model'], 'gpt-next');
    final turn = _params(
      process.requests.singleWhere((r) => r['method'] == 'turn/start'),
    );
    expect(turn['model'], 'gpt-next');
    expect(turn, isNot(contains('effort')));
    expect(turn['collaborationMode'], {
      'mode': 'default',
      'settings': {
        'model': 'gpt-next',
        'reasoning_effort': null,
        'developer_instructions': null,
      },
    });

    await expectLater(
      agent.send(
        't',
        'hello',
        const AgentSelection(
          runtime: AgentRuntime.codex,
          model: 'gpt-next',
          effort: 'medium',
          custom: true,
        ),
      ),
      throwsException,
    );
    expect(
      process.requests.where((r) => r['method'] == 'thread/start'),
      hasLength(1),
    );
  });

  test('catalog discovery has an overall deadline', () async {
    await agent.dispose();
    agent = CodexAgent(
      root: 'shared-project',
      startProcess: process.start,
      discoveryTimeout: const Duration(milliseconds: 20),
    );
    process.handle = (request) => request['method'] == 'model/list';
    final result = await agent.catalog();

    expect(result.ready, isFalse);
    expect(result.message, contains('in time'));
    expect(
      process.requests.where((r) => r['method'] == 'model/list'),
      hasLength(1),
    );
  });

  test('streams UTF-8 and completes only on final turn status', () async {
    await agent.send('s', 'hello', _selection);
    await _pump();
    expect(events.map((e) => e.type), ['session']);
    expect(events.single.data, {'resumeId': 'thread-1'});
    final start = _params(
      process.requests.firstWhere((r) => r['method'] == 'thread/start'),
    );
    expect(start['cwd'], 'shared-project');
    expect(start['sandbox'], 'workspace-write');
    expect(start['approvalPolicy'], 'untrusted');
    final turn = _params(
      process.requests.firstWhere((r) => r['method'] == 'turn/start'),
    );
    expect(turn['model'], 'account-model');
    expect(turn['effort'], 'medium');

    process.notify('item/started', {
      'threadId': 'thread-1',
      'turnId': 'turn-1',
      'item': {'type': 'commandExecution', 'command': 'hidden command'},
    });
    final notification = {
      'method': 'item/agentMessage/delta',
      'params': {'threadId': 'thread-1', 'turnId': 'turn-1', 'delta': 'Hi 🌍'},
    };
    final delta = utf8.encode('${jsonEncode(notification)}\n');
    for (final byte in delta) {
      process.output.add([byte]);
    }
    process.notify('item/completed', {
      'threadId': 'thread-1',
      'turnId': 'turn-1',
      'item': {
        'type': 'agentMessage',
        'text': 'Hi 🌍',
        'phase': 'final_answer',
      },
    });
    await _pump();
    expect(events.map((e) => e.type), ['session', 'activity', 'text']);
    expect(events.last.data, {'delta': 'Hi 🌍'});
    process
      ..finish()
      ..finish();
    await _pump();
    expect(events.where((e) => e.type == 'complete'), hasLength(1));
  });

  test(
    'prefers totalTokens for active-turn usage without adding cache subsets',
    () async {
      await agent.send('s', 'hello', _selection);
      process
        ..notify('thread/tokenUsage/updated', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'tokenUsage': {
            'last': {
              'inputTokens': 1000,
              'cachedInputTokens': 400,
              'outputTokens': 50,
              'reasoningOutputTokens': 10,
              'totalTokens': 1200,
            },
            'modelContextWindow': 272000,
          },
        })
        ..notify('thread/tokenUsage/updated', {
          'threadId': 'thread-1',
          'turnId': 'old-turn',
          'tokenUsage': {
            'last': {'inputTokens': 999, 'outputTokens': 999},
            'modelContextWindow': 272000,
          },
        })
        ..notify('thread/tokenUsage/updated', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'tokenUsage': {
            'last': {'inputTokens': 'invalid', 'outputTokens': 10},
            'modelContextWindow': 272000,
          },
        })
        ..notify('thread/tokenUsage/updated', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'tokenUsage': {
            'last': {'inputTokens': 10, 'outputTokens': 5},
            'modelContextWindow': 'invalid',
          },
        });
      await _pump();

      expect(
        events
            .where((event) => event.type == 'usage')
            .map((event) => event.data),
        [
          {'usedTokens': 1200, 'contextWindow': 272000},
          {'usedTokens': 15},
        ],
      );

      process.finish();
      await _pump();
      expect(events.map((event) => event.type), [
        'session',
        'usage',
        'usage',
        'complete',
      ]);
    },
  );

  test('accepts token usage snapshots without an active turn', () async {
    await agent.send('s', 'hello', _selection, resumeId: 'saved-thread');
    process.finish(threadId: 'saved-thread');
    await _pump();
    events.clear();

    process.notify('thread/tokenUsage/updated', {
      'threadId': 'saved-thread',
      'tokenUsage': {
        'last': {'totalTokens': 321},
        'modelContextWindow': 272000,
      },
    });
    await _pump();

    expect(events.map((event) => event.type), ['usage']);
    expect(events.single.data, {'usedTokens': 321, 'contextWindow': 272000});
  });

  test(
    'handles completion before turn/start response without reviving turn',
    () async {
      process.handle = (request) {
        if (request['method'] != 'turn/start') return false;
        process
          ..notify('turn/started', {
            'threadId': 'thread-1',
            'turn': {'id': 'early-turn', 'status': 'inProgress'},
          })
          ..finish(turnId: 'early-turn')
          ..respond(request, {
            'turn': {'id': 'early-turn', 'status': 'inProgress'},
          });
        return true;
      };
      await agent.send('s', 'hello', _selection);
      await agent.send('s', 'again', _selection);
      await _pump();

      expect(events.where((e) => e.type == 'complete'), hasLength(2));
      expect(
        process.requests.where((r) => r['method'] == 'thread/start'),
        hasLength(1),
      );
    },
  );

  test(
    'routes concurrent threads and ignores late turn notifications',
    () async {
      await agent.send('a', 'hello', _selection);
      await agent.send('b', 'hello', _selection);
      await expectLater(
        agent.send('a', 'overlap', _selection),
        throwsStateError,
      );
      process.finish();
      await _pump();
      await agent.send('a', 'next', _selection);
      process
        ..finish()
        ..notify('item/agentMessage/delta', {
          'threadId': 'thread-2',
          'turnId': 'turn-2',
          'delta': 'second session',
        })
        ..finish(threadId: 'thread-2', turnId: 'turn-2');
      await _pump();

      expect(
        events.where((e) => e.type == 'complete').map((e) => e.sessionId),
        ['a', 'b'],
      );
      expect(events.singleWhere((e) => e.type == 'text').sessionId, 'b');
      process.finish(turnId: 'turn-3');
      await _pump();
      expect(events.where((e) => e.type == 'complete'), hasLength(3));
    },
  );

  test(
    'resumes with native thread id and closes without deleting history',
    () async {
      await agent.send('s', 'hello', _selection, resumeId: 'saved-thread');
      final resume = process.requests.singleWhere(
        (r) => r['method'] == 'thread/resume',
      );
      expect(_params(resume)['threadId'], 'saved-thread');
      expect(_params(resume)['excludeTurns'], isTrue);
      await agent.closeSession('s');
      expect(
        process.requests.where((r) => r['method'] == 'thread/unsubscribe'),
        hasLength(1),
      );
      expect(
        process.requests.where(
          (r) =>
              r['method'] == 'thread/delete' || r['method'] == 'thread/archive',
        ),
        isEmpty,
      );
    },
  );

  test(
    'approvals are session scoped, one-time and preserve RPC id types',
    () async {
      await agent.send('s', 'hello', _selection);
      process
        ..serverRequest(9, 'item/commandExecution/requestApproval', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'command': 'dart test',
          'kind': 'humanCommand',
        })
        ..serverRequest('9', 'item/fileChange/requestApproval', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'reason': 'Update a test.',
        });
      await _pump();
      final approvals = events.where((e) => e.type == 'approval').toList();
      expect(approvals, hasLength(2));
      expect(approvals.first.data['message'], contains('dart test'));
      await expectLater(
        agent.approve('wrong-session', 'n:9', allow: true),
        throwsStateError,
      );
      await agent.approve('s', 'n:9', allow: true);
      await agent.approve('s', 's:9', allow: false);
      await expectLater(
        agent.approve('s', 'n:9', allow: true),
        throwsStateError,
      );
      await _pump();
      final replies = process.requests.where((r) => r.containsKey('result'));
      expect(replies.map((r) => r['id']), [9, '9']);
      expect(replies.map((r) => r['result']), [
        {'decision': 'accept'},
        {'decision': 'decline'},
      ]);
    },
  );

  test(
    'answers Plan clarification requests without blocking the turn',
    () async {
      await agent.send('s', 'hello', _selection);
      process.serverRequest(89, 'item/tool/requestUserInput', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
      });
      await _pump();
      expect(process.requests.singleWhere((r) => r['id'] == 89)['result'], {
        'answers': <String, Object?>{},
      });
      expect(events.last.type, 'activity');
      expect(events.last.data['message'], contains('without clarification'));
    },
  );

  test(
    'denies unsupported permission escalation and rejects unknown requests',
    () async {
      await agent.send('s', 'hello', _selection);
      process
        ..serverRequest(90, 'item/permissions/requestApproval', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'permissions': {'network': true},
        })
        ..serverRequest(91, 'account/chatgptAuthTokens/refresh', {});
      await _pump();
      final permission = process.requests.singleWhere((r) => r['id'] == 90);
      expect(permission['result'], {
        'permissions': <String, Object?>{},
        'scope': 'turn',
      });
      final unsupported = process.requests.singleWhere((r) => r['id'] == 91);
      expect((unsupported['error']! as Map)['code'], -32601);
      expect(events.where((e) => e.type == 'approval'), isEmpty);
    },
  );

  test('interrupt acknowledgement is not a terminal event', () async {
    await agent.send('s', 'hello', _selection);
    await agent.interrupt('s');
    await _pump();
    expect(events.map((e) => e.type), ['session']);
    expect(
      _params(
        process.requests.singleWhere((r) => r['method'] == 'turn/interrupt'),
      ),
      {'threadId': 'thread-1', 'turnId': 'turn-1'},
    );
    process
      ..finish(status: 'interrupted')
      ..finish(status: 'interrupted');
    await _pump();
    expect(events.map((e) => e.type), ['session', 'interrupted']);
  });

  test(
    'interrupt during pending acceptance reaches the accepted turn',
    () async {
      final pending = Completer<Map<String, Object?>>();
      process.handle = (request) {
        if (request['method'] != 'turn/start') return false;
        pending.complete(request);
        return true;
      };
      final sending = agent.send('s', 'hello', _selection);
      final request = await pending.future;
      final stopping = agent.interrupt('s');
      process.respond(request, {
        'turn': {'id': 'pending-turn', 'status': 'inProgress'},
      });
      await sending;
      await stopping;
      expect(
        _params(
          process.requests.singleWhere((r) => r['method'] == 'turn/interrupt'),
        )['turnId'],
        'pending-turn',
      );
      process.finish(turnId: 'pending-turn', status: 'interrupted');
      await _pump();
      expect(events.last.type, 'interrupted');
    },
  );

  test(
    'retry notifications are activity; failed final status emits error',
    () async {
      await agent.send('s', 'hello', _selection);
      process.notify('error', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'willRetry': true,
        'error': {'message': r'C:\private\path secret-token'},
      });
      await _pump();
      expect(events.last.type, 'activity');
      process.finish(status: 'failed');
      await _pump();
      expect(events.last.type, 'error');
      expect(
        events.map((e) => e.toJson()).toString(),
        isNot(contains('secret-token')),
      );
      expect(events.where((e) => e.type == 'complete'), isEmpty);
    },
  );

  test(
    'RPC errors fail acceptance and omit private server diagnostics',
    () async {
      process.handle = (request) {
        if (request['method'] != 'turn/start') return false;
        process.output.add(
          utf8.encode(
            '${jsonEncode({
              'id': request['id'],
              'error': {'code': -1, 'message': r'C:\private secret-token'},
            })}\n',
          ),
        );
        return true;
      };
      await expectLater(
        agent.send('s', 'hello', _selection),
        throwsA(
          predicate<Object>((e) => !e.toString().contains('secret-token')),
        ),
      );
      await _pump();
      expect(events.last.type, 'error');
      expect(events.where((e) => e.type == 'complete'), isEmpty);
    },
  );

  test(
    'process failure fails all pending requests and active sessions',
    () async {
      await agent.send('active', 'hello', _selection);
      process.handle = (request) => request['method'] == 'account/read';
      final one = agent.catalog();
      final two = agent.catalog();
      await _pump();
      process.crash();

      expect((await one).ready, isFalse);
      expect((await two).ready, isFalse);
      await _pump();
      expect(events.last.type, 'error');
      expect(events.last.sessionId, 'active');
    },
  );

  test(
    'timeouts terminate the process rather than retry unknown outcomes',
    () async {
      await agent.dispose();
      agent = CodexAgent(
        root: 'shared-project',
        startProcess: process.start,
        rpcTimeout: const Duration(milliseconds: 20),
      );
      process.handle = (_) => true;
      final result = await agent.catalog();

      expect(result.ready, isFalse);
      expect(result.message, contains('timed out'));
      expect(process.kills, isNotEmpty);
      expect(process.requests, hasLength(1));
    },
  );

  for (final invalid in [
    utf8.encode('not-json\n'),
    <int>[0xff, 10],
    List<int>.filled(4 * 1024 * 1024 + 1, 65),
  ]) {
    test('malformed or oversized stdout fails pending requests', () async {
      process.handle = (_) => true;
      final pending = agent.catalog();
      await _pump();
      process.output.add(invalid);
      final result = await pending;

      expect(result.ready, isFalse);
      expect(result.message, contains('protocol data'));
      expect(process.kills, isNotEmpty);
    });
  }

  test('a catalog after an exit starts a fresh app-server', () async {
    final next = _CodexProcess();
    servers.add(next);
    expect((await agent.catalog()).ready, isTrue);
    process.crash();
    await pumpEventQueue();
    expect(starts, 1);
    expect(process.kills, isNotEmpty);

    expect((await agent.catalog()).ready, isTrue);
    expect(starts, 2);
    expect(next.requests.map((r) => r['method']), [
      'initialize',
      'initialized',
      'account/read',
      'model/list',
    ]);
  });

  test('a send after an exit resumes its thread on the new server', () async {
    final next = _CodexProcess();
    servers.add(next);
    await agent.send('s', 'hello', _selection);
    process.crash();
    await pumpEventQueue();
    expect(events.map((e) => e.type), ['session', 'error']);

    await agent.send('s', 'again', _selection, resumeId: 'thread-1');
    expect(starts, 2);
    final resume = next.requests.singleWhere(
      (r) => r['method'] == 'thread/resume',
    );
    expect(_params(resume)['threadId'], 'thread-1');
    expect(next.requests.where((r) => r['method'] == 'thread/start'), isEmpty);
    // The dead connection's catalog is not reused.
    expect(
      next.requests.where((r) => r['method'] == 'model/list'),
      hasLength(1),
    );
    final turn = next.requests.singleWhere((r) => r['method'] == 'turn/start');
    expect(_params(turn)['threadId'], 'thread-1');
    next.finish();
    await _pump();
    expect(events.skip(2).map((e) => e.type), ['session', 'complete']);
    expect(events[2].data, {'resumeId': 'thread-1'});
  });

  test('a failed start is reported and the next request retries', () async {
    await agent.dispose();
    var attempts = 0;
    agent = CodexAgent(
      root: 'shared-project',
      startProcess: (executable, arguments, {workingDirectory}) async {
        if (attempts++ == 0) throw const ProcessException('codex', []);
        return await process.start(
          executable,
          arguments,
          workingDirectory: workingDirectory,
        );
      },
    );
    final failed = await agent.catalog();
    expect(failed.ready, isFalse);
    expect(failed.message, contains('Could not start Codex'));
    expect(attempts, 1);

    expect((await agent.catalog()).ready, isTrue);
    expect(attempts, 2);
  });

  test('failure cleanup and dispose start no new app-server', () async {
    process.handle = (request) => request['method'] == 'turn/start';
    final sending = expectLater(
      agent.send('s', 'hello', _selection),
      throwsException,
    );
    await pumpEventQueue();
    final closing = agent.closeSession('s');
    process.crash();
    await sending;
    await closing;
    await agent.closeSession('s');
    await agent.dispose();

    expect(starts, 1);
    expect((await agent.catalog()).ready, isFalse);
    expect(starts, 1);
  });

  test('drains stderr and disposes a live process idempotently', () async {
    expect((await agent.catalog()).ready, isTrue);
    process.diagnostics.add(List<int>.filled(1024 * 1024, 65));
    await agent.dispose();
    await agent.dispose();
    expect(process.kills, hasLength(1));
    expect((await agent.catalog()).ready, isFalse);
  });
}

Map<String, Object?> _params(Map<String, Object?> request) =>
    (request['params']! as Map).cast<String, Object?>();

Map<String, Object?> _model(String id) => {
  'id': 'picker-$id',
  'model': id,
  'displayName': 'Model $id',
  'hidden': false,
  'supportedReasoningEfforts': [
    {'reasoningEffort': 'medium', 'description': 'Balanced'},
  ],
};

Future<void> _pump() => Future<void>.delayed(Duration.zero);

class _CodexProcess implements Process {
  new() {
    stdin = IOSink(_input.sink);
    _input.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          final request = (jsonDecode(line) as Map).cast<String, Object?>();
          requests.add(request);
          if (handle?.call(request) ?? false) return;
          final params = request['params'] as Map?;
          switch (request['method']) {
            case 'initialize':
              respond(request, {'userAgent': 'fixture'});
            case 'account/read':
              respond(request, {
                'account': {'type': 'chatgpt', 'email': 'fixture@example.test'},
                'requiresOpenaiAuth': true,
              });
            case 'model/list':
              respond(request, {
                'data': [_model('account-model')],
                'nextCursor': null,
              });
            case 'thread/start' || 'thread/resume':
              final id = params?['threadId'] ?? 'thread-${++_threadCount}';
              respond(request, {
                'thread': {
                  'id': id,
                  if (threadName != null) 'name': threadName,
                },
              });
            case 'turn/start':
              final turn = {
                'id': 'turn-${++_turnCount}',
                'status': 'inProgress',
              };
              notify('turn/started', {
                'threadId': params!['threadId'],
                'turn': turn,
              });
              respond(request, {'turn': turn});
            case 'turn/interrupt' || 'thread/unsubscribe':
              respond(request, {});
          }
        });
  }

  final _input = StreamController<List<int>>();
  final output = StreamController<List<int>>();
  final diagnostics = StreamController<List<int>>();
  final _exit = Completer<int>();
  final requests = <Map<String, Object?>>[];
  final kills = <ProcessSignal>[];
  bool Function(Map<String, Object?>)? handle;
  String? executable;
  List<String>? arguments;
  String? workingDirectory;
  int _threadCount = 0;
  int _turnCount = 0;
  String? threadName;

  Future<Process> start(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    this.executable = executable;
    this.arguments = arguments;
    this.workingDirectory = workingDirectory;
    return this;
  }

  void respond(Map<String, Object?> request, Map<String, Object?> result) {
    output.add(
      utf8.encode('${jsonEncode({'id': request['id'], 'result': result})}\n'),
    );
  }

  void notify(String method, Map<String, Object?> params) {
    output.add(
      utf8.encode('${jsonEncode({'method': method, 'params': params})}\n'),
    );
  }

  void serverRequest(Object id, String method, Map<String, Object?> params) {
    output.add(
      utf8.encode(
        '${jsonEncode({'id': id, 'method': method, 'params': params})}\n',
      ),
    );
  }

  void finish({
    String threadId = 'thread-1',
    String turnId = 'turn-1',
    String status = 'completed',
  }) {
    notify('turn/completed', {
      'threadId': threadId,
      'turn': {'id': turnId, 'status': status},
    });
  }

  void crash() {
    if (!_exit.isCompleted) _exit.complete(1);
    unawaited(output.close());
    unawaited(diagnostics.close());
  }

  @override
  late final IOSink stdin;

  @override
  Stream<List<int>> get stdout => output.stream;

  @override
  Stream<List<int>> get stderr => diagnostics.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  int get pid => 42;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills.add(signal);
    crash();
    return true;
  }
}
