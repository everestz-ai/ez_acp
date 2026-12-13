import 'dart:io';

import 'package:ez_agent/agents.dart';
import 'package:ez_agent/host.dart';
import 'package:test/test.dart';

void main() {
  group('value equality', () {
    test('AgentModel compares by id, name, and efforts', () {
      const a = AgentModel(id: 'm', name: 'Model', efforts: ['low', 'high']);
      const b = AgentModel(id: 'm', name: 'Model', efforts: ['low', 'high']);
      const c = AgentModel(id: 'm', name: 'Model', efforts: ['low']);

      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(c));
      expect(a.toString(), contains('AgentModel(id: m'));
    });

    test('AgentCatalog compares models element-wise', () {
      AgentCatalog build() => const AgentCatalog(
        runtime: AgentRuntime.codex,
        ready: true,
        models: [AgentModel(id: 'm', name: 'Model')],
      );

      expect(build(), build());
      expect(build().hashCode, build().hashCode);
      expect(
        build(),
        isNot(
          const AgentCatalog(
            runtime: AgentRuntime.claude,
            ready: true,
            models: [AgentModel(id: 'm', name: 'Model')],
          ),
        ),
      );
    });

    test('AgentSelection compares every field', () {
      const a = AgentSelection(
        runtime: AgentRuntime.codex,
        model: 'm',
        effort: 'low',
        mode: AgentMode.plan,
      );
      const b = AgentSelection(
        runtime: AgentRuntime.codex,
        model: 'm',
        effort: 'low',
        mode: AgentMode.plan,
      );

      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(b.copyWith(mode: AgentMode.build)));
      expect(a, isNot(b.copyWith(effort: null)));
    });

    test('AgentEvent compares data deeply and hides it in toString', () {
      const a = AgentEvent(
        sessionId: 's1',
        type: 'text',
        data: {'delta': 'hello', 'n': 1},
      );
      const b = AgentEvent(
        sessionId: 's1',
        type: 'text',
        data: {'n': 1, 'delta': 'hello'},
      );

      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a.toString(), contains('AgentEvent(sessionId: s1, type: text)'));
      expect(a.toString(), isNot(contains('hello')));
    });
  });

  group('AgentSelection.copyWith', () {
    const base = AgentSelection(
      runtime: AgentRuntime.codex,
      model: 'm',
      effort: 'low',
    );

    test('replaces any field and keeps the rest', () {
      final copy = base.copyWith(
        runtime: AgentRuntime.claude,
        model: 'custom',
        effort: 'high',
        custom: true,
        mode: AgentMode.plan,
      );

      expect(copy.runtime, AgentRuntime.claude);
      expect(copy.model, 'custom');
      expect(copy.effort, 'high');
      expect(copy.custom, isTrue);
      expect(copy.mode, AgentMode.plan);
      expect(base.copyWith(), base);
    });

    test('omitting effort keeps it; passing null clears it', () {
      expect(base.copyWith(model: 'x').effort, 'low');
      expect(base.copyWith(effort: null).effort, isNull);
    });
  });

  group('robust fromJson', () {
    test('round-trips every model', () {
      const model = AgentModel(id: 'm', name: 'Model', efforts: ['low']);
      const catalog = AgentCatalog(
        runtime: AgentRuntime.claude,
        ready: true,
        message: 'ok',
        models: [model],
      );
      const selection = AgentSelection(
        runtime: AgentRuntime.codex,
        model: 'm',
        effort: 'low',
        custom: true,
        mode: AgentMode.plan,
      );

      expect(AgentModel.fromJson(model.toJson()), model);
      expect(AgentCatalog.fromJson(catalog.toJson()), catalog);
      expect(AgentSelection.fromJson(selection.toJson()), selection);
      expect(
        AgentEvent.fromJson(
          const AgentEvent(
            sessionId: 's',
            type: 'text',
            data: {'delta': 'hi'},
          ).toJson(),
        ),
        const AgentEvent(sessionId: 's', type: 'text', data: {'delta': 'hi'}),
      );
    });

    test('AgentEvent defaults a missing data payload to empty', () {
      final event = AgentEvent.fromJson({
        'sessionId': 's',
        'event': 'complete',
      });

      expect(event.data, isEmpty);
    });

    test('malformed input throws FormatException, never TypeError', () {
      final malformed = <String, void Function()>{
        'model id': () => AgentModel.fromJson({'id': 1, 'name': 'n'}),
        'model missing name': () => AgentModel.fromJson({'id': 'm'}),
        'model efforts': () => AgentModel.fromJson({
          'id': 'm',
          'name': 'n',
          'efforts': [1],
        }),
        'catalog runtime': () => AgentCatalog.fromJson({
          'runtime': 'gemini',
          'models': const [],
          'ready': true,
        }),
        'catalog ready': () => AgentCatalog.fromJson({
          'runtime': 'codex',
          'models': const [],
          'ready': 'yes',
        }),
        'catalog models': () => AgentCatalog.fromJson({
          'runtime': 'codex',
          'models': 'm',
          'ready': true,
        }),
        'selection runtime': () =>
            AgentSelection.fromJson({'runtime': 1, 'model': 'm'}),
        'selection custom': () => AgentSelection.fromJson({
          'runtime': 'codex',
          'model': 'm',
          'custom': 'yes',
        }),
        'selection effort': () => AgentSelection.fromJson({
          'runtime': 'codex',
          'model': 'm',
          'effort': 1,
        }),
        'event session': () =>
            AgentEvent.fromJson({'event': 'text', 'data': const {}}),
        'event data': () => AgentEvent.fromJson({
          'sessionId': 's',
          'event': 'text',
          'data': 'nope',
        }),
      };

      for (final entry in malformed.entries) {
        expect(entry.value, throwsFormatException, reason: entry.key);
      }
    });
  });

  test('ezAgentVersion matches pubspec.yaml', () {
    final pubspec = File('pubspec.yaml');
    if (!pubspec.existsSync()) return; // e.g. running from a published archive.
    final match = RegExp(
      r'^version:\s*(\S+)',
      multiLine: true,
    ).firstMatch(pubspec.readAsStringSync());
    expect(match, isNotNull);
    expect(match!.group(1), ezAgentVersion);
  });

  test('ClaudeAgent rejects non-positive timeouts', () {
    expect(
      () => ClaudeAgent(root: '.', turnTimeout: Duration.zero),
      throwsArgumentError,
    );
    expect(
      () => ClaudeAgent(root: '.', startupTimeout: -const Duration(days: 1)),
      throwsArgumentError,
    );
  });
}
