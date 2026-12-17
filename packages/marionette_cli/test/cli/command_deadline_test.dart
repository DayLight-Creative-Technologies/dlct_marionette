import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:marionette_cli/src/cli/command_deadline.dart';
import 'package:marionette_cli/src/cli/marionette_command_runner.dart';
import 'package:test/test.dart';

/// Collects what a command writes to stdout or stderr.
class _CapturedOutput implements Stdout {
  final text = StringBuffer();

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A running app's VM service: it answers the connection handshake and the
/// configuration read, records every other service extension call in
/// [calls], and answers one only when
/// [answer] returns a result for it. A null answer leaves the call pending,
/// as an app that is crawling through a slow screen or is paused does.
class _FakeApp {
  _FakeApp._(this._server);

  final HttpServer _server;
  final calls = <Map<String, dynamic>>[];
  Map<String, dynamic>? Function(String method)? answer;

  String get uri => 'ws://127.0.0.1:${_server.port}/ws';

  static Future<_FakeApp> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final app = _FakeApp._(server);
    const isolateRef = {
      'type': '@Isolate',
      'id': 'isolates/1',
      'number': '1',
      'name': 'main',
      'isSystemIsolate': false,
    };
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((data) {
        final message = jsonDecode(data as String) as Map<String, dynamic>;
        final method = message['method'] as String;
        Map<String, dynamic>? result;
        if (method == 'ext.flutter.marionette.getConfiguration') {
          // Answered at once, so a command reaches its own call.
          result = {'type': '_extensionType', 'enableSessionReports': false};
        } else if (method.startsWith('ext.')) {
          app.calls.add(message);
          result = app.answer?.call(method);
          if (result == null) return;
        } else {
          result = switch (method) {
            'getVM' => {
                'type': 'VM',
                'isolates': [isolateRef],
              },
            'getIsolate' => {
                ...isolateRef,
                'type': 'Isolate',
                'libraries': <Object>[],
                'extensionRPCs': ['ext.flutter.marionette.getLogs'],
              },
            _ => {'type': 'Success'},
          };
        }
        socket.add(jsonEncode({
          'jsonrpc': '2.0',
          'id': message['id'],
          'result': result,
        }));
      });
    });
    return app;
  }

  Future<void> close() => _server.close(force: true);
}

Future<({int exitCode, String out, String err, Duration took})> _run(
  List<String> args,
) async {
  final out = _CapturedOutput();
  final err = _CapturedOutput();
  final took = Stopwatch()..start();
  final exitCode = await IOOverrides.runZoned(
    () => MarionetteCommandRunner().run(args),
    stdout: () => out,
    stderr: () => err,
  ).timeout(const Duration(seconds: 20));
  return (
    exitCode: exitCode,
    out: out.text.toString(),
    err: err.text.toString(),
    took: took.elapsed,
  );
}

void main() {
  late _FakeApp app;

  setUp(() async {
    app = await _FakeApp.start();
    addTearDown(app.close);
  });

  group('every command has a deadline (#1904)', () {
    test(
        'scroll-to on text that never turns up fails at the deadline with '
        'exit 124 and says what timed out', () async {
      final result = await _run([
        '--uri',
        app.uri,
        '--deadline',
        '2',
        'scroll-to',
        '--text',
        'Promo code',
      ]);

      expect(result.exitCode, 124);
      expect(
        result.err.trim(),
        'timed out: scroll-to text=Promo code after 2s',
      );
      expect(
        app.calls.map((call) => call['method']),
        ['ext.flutter.marionette.scrollTo'],
      );
      expect(result.took, lessThan(const Duration(seconds: 4)));
      expect(result.took, greaterThanOrEqualTo(const Duration(seconds: 2)));
    });

    test('a command that is not scroll-to is held to the deadline too',
        () async {
      final result = await _run(
        ['--uri', app.uri, '--deadline', '1', 'tap', '--key', 'save'],
      );

      expect(result.exitCode, 124);
      expect(result.err.trim(), 'timed out: tap key=save after 1s');
      expect(
        app.calls.map((call) => call['method']),
        ['ext.flutter.marionette.tap'],
      );
    });

    test('scroll-to hands the app the deadline, so it stops dragging too',
        () async {
      await _run([
        '--uri',
        app.uri,
        '--deadline',
        '1',
        'scroll-to',
        '--text',
        'Promo code',
      ]);

      final scrollTo = app.calls.singleWhere(
        (call) => call['method'] == 'ext.flutter.marionette.scrollTo',
      );
      expect((scrollTo['params'] as Map)['timeoutMs'], '1000');
    });

    test('an answer inside the deadline passes through unchanged', () async {
      app.answer = (method) => {
            'type': '_extensionType',
            'message': 'Scrolled to element matching: {text: Promo code}',
          };

      final result = await _run([
        '--uri',
        app.uri,
        '--deadline',
        '5',
        'scroll-to',
        '--text',
        'Promo code',
      ]);

      expect(result.exitCode, 0);
      expect(
        result.out.trim(),
        'Scrolled to element matching: {text: Promo code}',
      );
      expect(result.err, isEmpty);
    });

    test('the deadline defaults to 60 seconds', () {
      final runner = MarionetteCommandRunner();
      expect(runner.argParser.options['deadline']!.defaultsTo, '60');
    });

    for (final bad in ['0', '-3', 'soon']) {
      test('--deadline $bad is refused as a usage error', () async {
        final result = await _run(
          ['--uri', app.uri, '--deadline', bad, 'tap', '--key', 'save'],
        );

        expect(result.exitCode, 64);
        expect(
          result.err,
          startsWith('--deadline must be a positive whole number of seconds, '
              'got "$bad".'),
        );
        expect(app.calls, isEmpty);
      });
    }
  });

  group('commands that wait on purpose get their wait on top', () {
    const requested = Duration(seconds: 5);

    Duration? deadlineOf(List<String> args) {
      final runner = MarionetteCommandRunner();
      final commandArgs = runner.parse(args).command!;
      final command = runner.commands[commandArgs.name]! as LongRunningCommand;
      return command.deadlineFor(commandArgs, requested);
    }

    test('long-press adds its --duration', () {
      expect(
        deadlineOf(['long-press', '--key', 'k', '--duration', '3000']),
        const Duration(seconds: 8),
      );
    });

    test('swipe adds its --hold-duration', () {
      expect(
        deadlineOf([
          'swipe', '--key', 'k', '--direction', 'up', //
          '--hold-duration', '2500',
        ]),
        const Duration(milliseconds: 7500),
      );
    });

    test('native-wait-for adds its --timeout-ms', () {
      expect(
        deadlineOf(
            ['native-wait-for', '--text', 'Allow', '--timeout-ms', '20000']),
        const Duration(seconds: 25),
      );
    });

    test('record-video adds its --duration, and has none without one', () {
      expect(
        deadlineOf(['record-video', '--output', 'a.mp4', '--duration', '10']),
        const Duration(seconds: 15),
      );
      expect(deadlineOf(['record-video', '--output', 'a.mp4']), isNull);
    });

    test('the mcp server has none: its client ends it', () {
      expect(deadlineOf(['mcp']), isNull);
    });

    test('a command that does not wait on purpose is not long-running', () {
      final runner = MarionetteCommandRunner();
      expect(runner.commands['scroll-to'], isNot(isA<LongRunningCommand>()));
      expect(runner.commands['tap'], isNot(isA<LongRunningCommand>()));
    });
  });
}
