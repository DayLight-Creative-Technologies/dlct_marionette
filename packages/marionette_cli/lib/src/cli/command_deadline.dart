import 'package:args/args.dart';
import 'package:args/command_runner.dart';

/// The exit code of a command that ran out of its deadline, the one GNU
/// `timeout` uses, so a caller can tell "gave up waiting" from "failed".
const deadlineExitCode = 124;

/// How long any command may take unless `--deadline` says otherwise.
const defaultDeadlineSeconds = 60;

/// A command that is meant to run longer than the `--deadline` on some
/// inputs, such as a recording of a given length, says how long it may take.
///
/// Every other command gets the `--deadline` as it is
/// ([MarionetteCommandRunner] enforces it in one place, #1904).
abstract interface class LongRunningCommand {
  /// The deadline for this invocation, given its parsed [args] and the
  /// [requested] `--deadline`. Null means the command has no end of its own,
  /// like a server that runs until its client goes away, so it is ended by
  /// whoever started it rather than by a timer.
  Duration? deadlineFor(ArgResults args, Duration requested);
}

/// The `--deadline` the user asked for, read from the [global] options.
///
/// Throws a [UsageException] unless it is a positive whole number of
/// seconds: a command with no deadline is the hang this option exists to
/// prevent.
Duration requestedDeadline(ArgResults global, String usage) {
  final raw = global['deadline'] as String? ?? '$defaultDeadlineSeconds';
  final seconds = int.tryParse(raw);
  if (seconds == null || seconds <= 0) {
    throw UsageException(
      '--deadline must be a positive whole number of seconds, got "$raw".',
      usage,
    );
  }
  return Duration(seconds: seconds);
}

/// [requested] plus a whole number of milliseconds read from option [name]
/// of [args], for a command that waits that long on purpose. An option that
/// is absent or unreadable adds nothing: the command rejects it itself.
Duration plusMilliseconds(ArgResults args, String name, Duration requested) {
  final raw = args[name] as String?;
  final milliseconds = raw == null ? null : int.tryParse(raw);
  if (milliseconds == null || milliseconds <= 0) return requested;
  return requested + Duration(milliseconds: milliseconds);
}

/// The options the user actually passed to a command, by name, the input of
/// `describeStepSelector` for both the steps.md line and the timeout message.
Map<String, dynamic> passedOptions(ArgResults? args) => {
      for (final option in args?.options ?? const <String>[])
        if (args!.wasParsed(option)) option: args[option],
    };

/// The line a command that ran out of time prints, e.g.
/// `timed out: scroll-to text=Promo code after 60s`.
String timedOutMessage(String command, String selector, Duration deadline) {
  final what = selector.isEmpty ? command : '$command $selector';
  return 'timed out: $what after ${_seconds(deadline)}s';
}

String _seconds(Duration duration) => duration.inMilliseconds % 1000 == 0
    ? '${duration.inSeconds}'
    : (duration.inMilliseconds / 1000).toStringAsFixed(1);
