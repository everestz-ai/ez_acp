import 'dart:async';
import 'dart:io';

import 'package:ez_agent/agents.dart';
import 'package:ez_agent/host.dart';

/// In-process usage: drive Claude Code directly, without the host process.
///
/// Requires the official `claude` CLI to be installed and signed in.
/// This package never handles credentials.
Future<void> main() async {
  final agent = ClaudeAgent(root: Directory.current.path);
  final done = Completer<void>();
  final subscription = agent.events.listen((event) {
    stdout.writeln('[${event.type}] ${event.data}');
    if (event.type == 'complete' && !done.isCompleted) {
      done.complete();
    }
  });
  try {
    final catalog = await agent.catalog();
    if (!catalog.ready || catalog.models.isEmpty) {
      stdout
        ..writeln('Claude Code is not ready: ${catalog.message ?? 'no models'}')
        ..writeln('Install and sign in with the official claude CLI.');
      return;
    }
    final selection = AgentSelection(
      runtime: AgentRuntime.claude,
      model: catalog.models.first.id,
    );
    await agent.send(
      'example-session',
      'Say hello in one sentence.',
      selection,
    );
    await done.future.timeout(const Duration(minutes: 2), onTimeout: () {});
  } finally {
    await subscription.cancel();
    await agent.dispose();
  }
}
