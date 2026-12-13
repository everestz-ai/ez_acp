import 'dart:io';

import 'package:ez_agent/host.dart';

/// Starts the JSON-lines agent host for the current directory.
///
/// Speaks newline-delimited JSON on stdin/stdout. Requires the official
/// `claude` and/or `codex` CLIs to be installed and signed in; this package
/// never handles credentials.
Future<void> main() async {
  exitCode = await runAgentHost(Directory.current.path);
}
