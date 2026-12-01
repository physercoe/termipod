import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
// dartssh2 exposes the callback but does not re-export its request types.
// ignore: implementation_imports
import 'package:dartssh2/src/ssh_userauth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termipod/services/ssh/ssh_client.dart';

class _Socket implements SSHSocket {
  int destroys = 0;
  @override
  void destroy() {
    destroys++;
  }

  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Transport implements SSHClient {
  String? commandOutput;
  final ended = Completer<void>();
  Completer<void>? pong;
  int pings = 0;
  int commands = 0;
  int closes = 0;
  Object? closeError;
  Completer<void>? auth;
  Completer<SSHForwardChannel>? forwarding;
  final forwarded = _ForwardSocket();
  int forwardCalls = 0;
  String? lastForwardHost;
  int? lastForwardPort;
  String? lastForwardLocalHost;
  final executedCommands = <String>[];
  @override
  bool isClosed = false;
  @override
  Future<void> get authenticated async {
    await auth?.future;
  }

  @override
  Future<SSHForwardChannel> forwardLocal(
    String host,
    int port, {
    String localHost = 'localhost',
    int localPort = 0,
  }) async {
    forwardCalls++;
    lastForwardHost = host;
    lastForwardPort = port;
    lastForwardLocalHost = localHost;
    return await (forwarding?.future ?? Future.value(forwarded));
  }

  @override
  Future<void> get done => ended.future;
  @override
  Future<void> ping() async {
    pings++;
    await pong?.future;
  }

  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    Map<String, String>? environment,
  }) async {
    commands++;
    executedCommands.add(command);
    if (commandOutput != null && command != '/bin/sh') {
      return _OutputSession(commandOutput!);
    }
    throw StateError('Shell startup unavailable');
  }

  @override
  void close() {
    closes++;
    isClosed = true;
    if (!ended.isCompleted) ended.complete();
    if (closeError != null) throw closeError!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ForwardSocket extends _Socket implements SSHForwardChannel {}

class _OutputSession extends Fake implements SSHSession {
  _OutputSession(this.output);
  final String output;
  @override
  Stream<Uint8List> get stdout => Stream.value(utf8.encode(output));
  @override
  Stream<Uint8List> get stderr => const Stream.empty();
  @override
  int get exitCode => 0;
  @override
  void close() {}
}

class _TestStopwatch extends Fake implements Stopwatch {
  _TestStopwatch(this.now);
  final DateTime Function() now;
  late DateTime started;
  @override
  void start() => started = now();
  @override
  void stop() {}
  @override
  Duration get elapsed => now().difference(started);
}

Future<SshClient> connect(_Transport transport) async {
  final client = SshClient(
    socketConnector: (_, _, _) async => _Socket(),
    transportFactory: (_, _, _) => transport,
  );
  await client.connect(
    host: 'host',
    port: 22,
    username: 'user',
    options: const SshConnectOptions(password: 'test'),
  );
  return client;
}

void main() {
  test('only one hidden password prompt receives a stored password', () async {
    final handler = passwordChallengeHandler('secret');
    Future<List<String>?> answer(List<SSHUserInfoPrompt> prompts) async =>
        handler(SSHUserInfoRequest('', '', prompts));
    expect(await answer([]), isEmpty);
    final hidden = SSHUserInfoPrompt(' Password: ', false);
    for (final prompts in [
      [SSHUserInfoPrompt('Password:', true)],
      [SSHUserInfoPrompt('Verification code:', false)],
      [SSHUserInfoPrompt('New password:', false)],
      [hidden, SSHUserInfoPrompt('OTP:', false)],
    ]) {
      expect(await answer(prompts), isNull);
    }
    expect(await answer([hidden]), ['secret']);
    expect(await answer([hidden]), isNull);
  });

  test('rejected shells back off while one-shot polls keep succeeding', () async {
    var now = DateTime.utc(2026);
    final transport = _Transport()..commandOutput = 'ok';
    final client = SshClient(
      stopwatchFactory: () => _TestStopwatch(() => now),
      socketConnector: (_, _, _) async => _Socket(),
      transportFactory: (_, _, _) => transport,
    );
    await client.connect(host: 'host', port: 22, username: 'user',
        options: const SshConnectOptions(password: 'test'));
    await client.prepareTerminal();
    int attempts() => transport.executedCommands.where((c) => c == '/bin/sh').length;
    expect(attempts(), 1);
    for (var i = 0; i < 3; i++) {
      expect(await client.execPersistent('echo ok'), 'ok');
    }
    expect(attempts(), 1);
    now = now.add(const Duration(seconds: 30));
    expect(await client.execPersistent('echo ok'), 'ok');
    expect(await client.execPersistent('echo ok'), 'ok');
    expect(attempts(), 2);
    await client.dispose();
  });

  test('discovered tmux path is quoted once in commands and fallback polls', () async {
    final transport = _Transport()..commandOutput = "/home/Ann O'Brien/bin/tmux";
    final client = await connect(transport);
    await client.prepareTerminal();
    const exe = r"'/home/Ann O'\''Brien/bin/tmux'";
    await client.execTerminal('tmux list-sessions');
    expect(transport.executedCommands.last, '$exe list-sessions');
    await client.execPersistent('tmux capture-pane; tmux display-message');
    expect(transport.executedCommands.last, '$exe capture-pane; $exe display-message');
    await client.dispose();
  });

  testWidgets('jump key and target password get independent login budgets', (
    tester,
  ) async {
    final jump = _Transport()..auth = Completer<void>();
    final target = _Transport()..auth = Completer<void>();
    final client = SshClient(
      stopwatchFactory: () => _TestStopwatch(tester.binding.clock.now),
      socketConnector: (_, _, _) async => _Socket(),
      jumpTransportFactory: (_, _, options) {
        expectSync(options.privateKey, 'jump-key-fixture');
        expectSync(options.password, isNull);
        return jump;
      },
      transportFactory: (_, _, options) {
        expectSync(options.password, 'target-password');
        expectSync(options.privateKey, isNull);
        return target;
      },
    );
    var connected = false;
    final opening = client
        .connect(
          host: 'target',
          port: 22,
          username: 'user',
          options: const SshConnectOptions(
            password: 'target-password',
            jumpHost: 'jump',
            jumpPrivateKey: 'jump-key-fixture',
          ),
        )
        .then((_) => connected = true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 22));
    jump.auth!.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 11));
    expect(connected, isFalse);
    expect(target.closes, 0);
    target.auth!.complete();
    await tester.pump();
    await opening;
    expect(client.isConnected, isTrue);
    await client.dispose();
  });

  for (final phase in ['socket', 'jump auth', 'forwarding', 'target auth']) {
    testWidgets('$phase timeout is bounded and releases late resources', (
      tester,
    ) async {
      final socket = _Socket();
      final dial = Completer<SSHSocket>();
      final jump = _Transport()..auth = Completer<void>();
      final target = _Transport()..auth = Completer<void>();
      jump.forwarding = Completer<SSHForwardChannel>();
      final client = SshClient(
        stopwatchFactory: () => _TestStopwatch(tester.binding.clock.now),
        socketConnector: (_, _, _) => dial.future,
        jumpTransportFactory: (_, _, _) => jump,
        transportFactory: (_, _, _) => target,
      );
      final opening = client.connect(
        host: 'target',
        port: 22,
        username: 'user',
        options: const SshConnectOptions(
          password: 'private-password',
          jumpHost: 'jump',
          jumpPassword: 'jump-secret',
        ),
      );
      final failure = expectLater(
        opening,
        throwsA(
          isA<SshConnectionError>().having(
            (e) => e.cause,
            'cause',
            isA<TimeoutException>(),
          ),
        ),
      );
      if (phase != 'socket') dial.complete(socket);
      await tester.pump();
      if (phase == 'forwarding' || phase == 'target auth') {
        await tester.pump(const Duration(seconds: 22));
        jump.auth!.complete();
        await tester.pump();
      }
      if (phase == 'target auth') {
        await tester.pump(const Duration(seconds: 9));
        jump.forwarding!.complete(jump.forwarded);
        await tester.pump();
      }
      await tester.pump(Duration(seconds: phase == 'forwarding' ? 10 : 30));
      await failure;
      expect(client.isConnected, isFalse);
      expect(client.lastError, contains('SSH wait timed out'));
      expect(client.lastError, contains('overall limit 70.0s'));
      expect(client.lastError, isNot(contains('Future not completed')));
      expect(client.lastError, isNot(contains('private-password')));
      expect(client.lastError, isNot(contains('jump-secret')));
      if (phase == 'target auth') {
        expect(client.lastError, contains('phase 30.0s, total 61.0s'));
        expect(client.lastError, contains('jump-host authentication 22.0s'));
        expect(target.closes, 1);
      }
      if (phase == 'socket') dial.complete(socket);
      if (!jump.auth!.isCompleted) jump.auth!.complete();
      if (!jump.forwarding!.isCompleted) {
        jump.forwarding!.complete(jump.forwarded);
      }
      target.auth!.complete();
      await tester.pump();
      expect(socket.destroys, 1);
      if (phase == 'forwarding' || phase == 'target auth') {
        expect(jump.forwarded.destroys, 1);
      }
      await client.dispose();
    });
  }

  testWidgets('cancel target login after the old 30-second deadline', (
    tester,
  ) async {
    final jump = _Transport()..auth = Completer<void>();
    final target = _Transport()..auth = Completer<void>();
    final client = SshClient(
      stopwatchFactory: () => _TestStopwatch(tester.binding.clock.now),
      socketConnector: (_, _, _) async => _Socket(),
      jumpTransportFactory: (_, _, _) => jump,
      transportFactory: (_, _, _) => target,
    );
    final completion = expectLater(
      client.connect(
        host: 'target',
        port: 22,
        username: 'user',
        options: const SshConnectOptions(
          password: 'test',
          jumpHost: 'jump',
          jumpPassword: 'test',
        ),
      ),
      throwsA(
        isA<SshConnectionError>().having(
          (e) => e.message,
          'reason',
          contains('cancelled'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 22));
    jump.auth!.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 11));
    await client.dispose();
    await completion;
    expect(target.closes, 1);
    expect(jump.closes, 1);
    expect(jump.forwarded.destroys, 1);
    target.auth!.complete();
    await tester.pump();
    expect(client.state, SshConnectionState.disconnected);
  });

  testWidgets('custom hop budgets also bound forwarding and the entire chain', (
    tester,
  ) async {
    final jump = _Transport()..auth = Completer<void>();
    jump.forwarding = Completer<SSHForwardChannel>();
    final client = SshClient(
      stopwatchFactory: () => _TestStopwatch(tester.binding.clock.now),
      socketConnector: (_, _, _) async => _Socket(),
      jumpTransportFactory: (_, _, _) => jump,
      transportFactory: (_, _, _) => throw StateError('must not reach target'),
    );
    final failure = expectLater(
      client.connect(
        host: 'target',
        port: 22,
        username: 'user',
        options: const SshConnectOptions(
          password: 'test',
          jumpHost: 'jump',
          jumpPassword: 'test',
          timeout: 2,
        ),
      ),
      throwsA(isA<SshConnectionError>()),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    jump.auth!.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await failure;
    expect(client.lastError, contains('jump-host forwarding'));
    expect(client.lastError, contains('overall limit 6.0s'));
    jump.forwarding!.complete(jump.forwarded);
    await tester.pump();
    expect(jump.forwarded.destroys, 1);
    await client.dispose();
  });

  testWidgets('direct socket and authentication still share 30 seconds', (
    tester,
  ) async {
    final dial = Completer<SSHSocket>();
    final transport = _Transport()..auth = Completer<void>();
    final client = SshClient(
      stopwatchFactory: () => _TestStopwatch(tester.binding.clock.now),
      socketConnector: (_, _, _) => dial.future,
      transportFactory: (_, _, _) => transport,
    );
    final failure = expectLater(
      client.connect(
        host: 'host',
        port: 22,
        username: 'user',
        options: const SshConnectOptions(password: 'test'),
      ),
      throwsA(isA<SshConnectionError>()),
    );
    await tester.pump(const Duration(seconds: 22));
    dial.complete(_Socket());
    await tester.pump();
    await tester.pump(const Duration(seconds: 8));
    await failure;
    expect(client.lastError, contains('phase 8.0s, total 30.0s'));
    expect(transport.closes, 1);
    transport.auth!.complete();
    await tester.pump();
    await client.dispose();
  });

  test(
    'a channel-close error cannot prevent releasing the other SSH hop',
    () async {
      final initialSocket = _Socket();
      final jump = _Transport()
        ..closeError = StateError('jump transport closed');
      final target = _Transport()
        ..closeError = StateError('target transport closed');
      final client = SshClient(
        socketConnector: (_, _, _) async => initialSocket,
        jumpTransportFactory: (_, _, _) => jump,
        transportFactory: (_, _, _) => target,
      );
      await client.connect(
        host: 'target',
        port: 22,
        username: 'user',
        options: const SshConnectOptions(
          password: 'secret',
          jumpHost: 'jump',
          jumpPassword: 'secret',
        ),
      );
      await client.dispose();
      expect(target.closes, 1);
      expect(jump.closes, 1);
      expect(jump.forwarded.destroys, 1);
      expect(initialSocket.destroys, 1);
      await client.dispose();
      expect(initialSocket.destroys, 1,
          reason: 'outer socket ownership is detached');
      expect(client.state, SshConnectionState.disconnected);
    },
  );

  test('jump-host authentication rejection remains non-retryable', () async {
    final jump = _Transport()..auth = Completer<void>();
    final client = SshClient(
      socketConnector: (_, _, _) async => _Socket(),
      jumpTransportFactory: (_, _, _) => jump,
      transportFactory: (_, _, _) =>
          throw StateError('target must not be opened'),
    );
    final opening = client.connect(
      host: 'target',
      port: 22,
      username: 'user',
      options: const SshConnectOptions(
        password: 'secret',
        jumpHost: 'jump',
        jumpPassword: 'secret',
      ),
    );
    final failure = expectLater(
      opening,
      throwsA(
        isA<SshAuthenticationError>().having(
          (e) => e.message,
          'phase',
          contains('jump-host authentication'),
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    jump.auth!.completeError(SSHAuthFailError('Permission denied'));
    await failure;
    expect(jump.closes, 1);
    await client.dispose();
  });

  for (final phase in [
    'socket',
    'jump auth',
    'forwarding',
    'target auth',
    'connected',
  ]) {
    test(
      'disconnect cancels jump-host $phase and releases both hops',
      () async {
        final socket = _Socket();
        final socketGate = Completer<SSHSocket>();
        final jump = _Transport();
        final target = _Transport();
        if (phase == 'jump auth') jump.auth = Completer<void>();
        if (phase == 'forwarding')
          jump.forwarding = Completer<SSHForwardChannel>();
        if (phase == 'target auth') target.auth = Completer<void>();
        var targetCreations = 0;
        final client = SshClient(
          socketConnector: (_, _, _) =>
              phase == 'socket' ? socketGate.future : Future.value(socket),
          jumpTransportFactory: (_, username, options) {
            expect(username, 'jumper');
            expect(options.password, 'jump secret');
            return jump;
          },
          transportFactory: (_, _, _) {
            targetCreations++;
            return target;
          },
        );
        final opening = client.connect(
          host: 'target',
          port: 22,
          username: 'user',
          options: const SshConnectOptions(
            password: 'target secret',
            jumpHost: 'jump',
            jumpUsername: 'jumper',
            jumpPassword: 'jump secret',
          ),
        );
        final completion = phase == 'connected'
            ? opening
            : expectLater(
                opening,
                throwsA(
                  isA<SshConnectionError>().having(
                    (e) => e.message,
                    'reason',
                    contains('cancelled'),
                  ),
                ),
              );
        await Future<void>.delayed(Duration.zero);
        if (phase == 'connected') await opening;
        await client.dispose();
        await completion;
        expect(client.state, SshConnectionState.disconnected);
        expect(target.closes, targetCreations);
        expect(jump.closes, phase == 'socket' ? 0 : 1);
        final lateForward = _ForwardSocket();
        if (phase == 'socket') socketGate.complete(socket);
        jump.auth?.complete();
        jump.forwarding?.complete(lateForward);
        target.auth?.complete();
        await Future<void>.delayed(Duration.zero);
        expect(
          targetCreations,
          ['target auth', 'connected'].contains(phase) ? 1 : 0,
        );
        if (phase == 'socket' ||
            phase == 'jump auth' ||
            phase == 'forwarding') {
          expect(socket.destroys, 1);
        }
        if (phase == 'forwarding') expect(lateForward.destroys, 1);
        if (targetCreations == 1) expect(jump.forwarded.destroys, 1);
        await client.dispose();
        expect(
          jump.closes,
          phase == 'socket' ? 0 : 1,
          reason: 'dispose is idempotent',
        );
      },
    );
  }

  for (final phase in [
    'jump-host authentication',
    'jump-host forwarding',
    'target SSH authentication',
  ]) {
    test(
      'quick $phase failure keeps its stage and closes the jump host',
      () async {
        final jump = _Transport();
        final target = _Transport();
        if (phase == 'jump-host authentication') jump.auth = Completer<void>();
        if (phase == 'jump-host forwarding')
          jump.forwarding = Completer<SSHForwardChannel>();
        if (phase == 'target SSH authentication')
          target.auth = Completer<void>();
        final client = SshClient(
          socketConnector: (_, _, _) async => _Socket(),
          jumpTransportFactory: (_, _, _) => jump,
          transportFactory: (_, _, _) => target,
        );
        final opening = client.connect(
          host: 'target',
          port: 22,
          username: 'user',
          options: const SshConnectOptions(
            password: 'secret',
            jumpHost: 'jump',
            jumpPassword: 'secret',
          ),
        );
        final failure = expectLater(
          opening,
          throwsA(
            isA<SshConnectionError>().having(
              (e) => e.message,
              'phase',
              contains(phase),
            ),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        if (jump.auth != null)
          jump.auth!.completeError(StateError('peer closed'));
        if (jump.forwarding != null)
          jump.forwarding!.completeError(StateError('peer closed'));
        if (target.auth != null)
          target.auth!.completeError(StateError('peer closed'));
        await failure;
        expect(jump.closes, 1);
        expect(client.lastError, contains(phase));
        await client.dispose();
      },
    );
  }

  test(
    'authentication does not execute terminal commands or start shells',
    () async {
      final transport = _Transport();
      final client = await connect(transport);
      expect(client.isConnected, isTrue);
      expect(transport.commands, 0);
      await client.prepareTerminal();
      expect(transport.commands, greaterThan(0));
      expect(
        client.isConnected,
        isTrue,
        reason: 'optional shell setup must not discard authenticated SSH',
      );
      await client.dispose();
    },
  );

  testWidgets(
    'resume tolerates a slow pong and concurrent probes share one request',
    (tester) async {
      final transport = _Transport()..pong = Completer<void>();
      final client = await connect(transport);
      final first = client.probeTransport();
      final second = client.probeTransport();
      expect(identical(first, second), isTrue);
      await tester.pump(const Duration(seconds: 6));
      transport.pong!.complete();
      await tester.pump();
      await Future.wait([first, second]);
      expect(transport.pings, 1);
      expect(transport.commands, 0);
      expect(client.isConnected, isTrue);
      await client.dispose();
    },
  );

  testWidgets('a dead peer has a bounded protocol probe', (tester) async {
    final transport = _Transport()..pong = Completer<void>();
    final client = await connect(transport);
    final failure = expectLater(
      client.probeTransport(),
      throwsA(isA<TimeoutException>()),
    );
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 5));
    await failure;
    await client.dispose();
  });

  test(
    'transport EOF notifies observers without waiting for a shell check',
    () async {
      final transport = _Transport();
      final client = await connect(transport);
      final lost = client.connectionStateStream.firstWhere(
        (s) => s == SshConnectionState.error,
      );
      transport.close();
      await lost;
      expect(client.isConnected, isFalse);
      await client.dispose();
    },
  );

  test(
    'jump connection defaults omitted jumpPort to 22 and passes numeric originator IP',
    () async {
      String? dialedHost;
      int? dialedPort;
      final jump = _Transport();
      final target = _Transport();
      final client = SshClient(
        socketConnector: (host, port, _) async {
          dialedHost = host;
          dialedPort = port;
          return _Socket();
        },
        jumpTransportFactory: (_, username, _) {
          expect(username, 'target-user');
          return jump;
        },
        transportFactory: (_, _, _) => target,
      );

      await client.connect(
        host: 'internal.test',
        port: 2222,
        username: 'target-user',
        options: const SshConnectOptions(
          password: 'target-password',
          jumpHost: ' bastion.test ',
          jumpUsername: '   ',
          jumpPassword: 'jump-password',
        ),
      );

      expect(dialedHost, 'bastion.test');
      expect(dialedPort, 22);
      expect(jump.lastForwardHost, 'internal.test');
      expect(jump.lastForwardPort, 2222);
      expect(jump.lastForwardLocalHost, '127.0.0.1');
      await client.dispose();
    },
  );

  test('whitespace jumpHost dials target host directly', () async {
    String? dialedHost;
    int? dialedPort;
    final client = SshClient(
      socketConnector: (host, port, _) async {
        dialedHost = host;
        dialedPort = port;
        return _Socket();
      },
      jumpTransportFactory: (_, _, _) =>
          throw StateError('must not open jump transport'),
      transportFactory: (_, _, _) => _Transport(),
    );

    await client.connect(
      host: 'direct.test',
      port: 2200,
      username: 'user',
      options: const SshConnectOptions(password: 'secret', jumpHost: '   '),
    );

    expect(dialedHost, 'direct.test');
    expect(dialedPort, 2200);
    await client.dispose();
  });

  test('invalid jumpPort is rejected before dialing', () async {
    var dialed = false;
    final client = SshClient(
      socketConnector: (_, _, _) async {
        dialed = true;
        return _Socket();
      },
    );

    await expectLater(
      client.connect(
        host: 'target.test',
        port: 22,
        username: 'user',
        options: const SshConnectOptions(
          password: 'secret',
          jumpHost: 'bastion.test',
          jumpPort: 70000,
          jumpPassword: 'secret',
        ),
      ),
      throwsA(
        isA<SshConnectionError>().having(
          (e) => e.message,
          'message',
          contains('Invalid jump port'),
        ),
      ),
    );
    expect(dialed, isFalse);
    await client.dispose();
  });

  test(
    'failed prepareTerminal is not cached and retries on subsequent calls',
    () async {
      final transport = _Transport();
      final client = SshClient(
        socketConnector: (_, _, _) async => _Socket(),
        transportFactory: (_, _, _) => transport,
      );
      await client.connect(
        host: 'host',
        port: 22,
        username: 'user',
        options: const SshConnectOptions(
          password: 'test',
          workUsername: 'worker',
          workPassword: 'bad',
        ),
      );
      await expectLater(
        client.prepareTerminal(),
        throwsA(isA<SshAuthenticationError>()),
      );
      final attemptsAfterFirst = transport.commands;
      await expectLater(
        client.prepareTerminal(),
        throwsA(isA<SshAuthenticationError>()),
      );
      expect(
        transport.commands,
        greaterThan(attemptsAfterFirst),
        reason: 'second prepareTerminal must retry instead of replaying cached failure',
      );
      await client.dispose();
    },
  );

  test(
    'tmux path discovery prefers user-local overrides over /usr/bin/tmux',
    () async {
      final transport = _Transport();
      final client = await connect(transport);
      await client.prepareTerminal();
      expect(transport.executedCommands, isNotEmpty);
      final firstProbe = transport.executedCommands.first;
      expect(firstProbe, contains(r'"$HOME/.local/bin/tmux"'));
      expect(firstProbe, contains(r'"$HOME/bin/tmux"'));
      expect(
        firstProbe.indexOf(r'"$HOME/.local/bin/tmux"'),
        lessThan(firstProbe.lastIndexOf('/usr/bin/tmux')),
      );
      await client.dispose();
    },
  );
}
