import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'persistent_shell.dart';
import 'work_user_shell.dart';
import 'command_executor.dart';
import 'socks5_socket.dart';
import 'identification_socket.dart';

// dartssh2's toString uses runtimeType, which becomes an opaque symbol in an
// obfuscated APK. Read its public message fields instead, retaining causes
// for diagnostics without repeating them in the user-visible text.
String _sshErrorMessage(Object error) {
  if (error is SSHMessageError) return error.message;
  if (error is SSHSocketError) return _sshErrorMessage(error.error);
  if (error is SSHChannelOpenError) {
    return '${error.description} (SSH channel code ${error.code})';
  }
  if (error is SocketException) return error.message;
  if (error is SshConnectionError) return error.message;
  if (error is SshAuthenticationError) return error.message;
  return error.toString();
}

String _withCause(String message, Object? cause) {
  if (cause == null) return message;
  final detail = _sshErrorMessage(cause);
  return message.contains(detail) ? message : '$message ($detail)';
}

/// SSH接続エラー
class SshConnectionError implements Exception {
  final String message;
  final Object? cause;

  SshConnectionError(this.message, [this.cause]);

  @override
  String toString() => 'SshConnectionError: ${_withCause(message, cause)}';
}

/// SSH認証エラー
class SshAuthenticationError implements Exception {
  final String message;
  final Object? cause;

  SshAuthenticationError(this.message, [this.cause]);

  @override
  String toString() => 'SshAuthenticationError: ${_withCause(message, cause)}';
}

/// SSH接続オプション
class SshConnectOptions {
  /// パスワード認証時のパスワード
  final String? password;

  /// 鍵認証時の秘密鍵（PEM形式）
  final String? privateKey;

  /// 秘密鍵のパスフレーズ
  final String? passphrase;

  /// ユーザー指定のtmuxパス（nullなら自動検出）
  final String? tmuxPath;
  final String? workUsername;
  final String? workPassword;

  /// Per-hop connection budget in seconds. Direct connections share this
  /// budget across dialing and authentication. A jump adds a fresh target
  /// budget and a forwarding budget of at most 10 seconds.
  final int timeout;

  // Jump host (ProxyJump) fields
  final String? jumpHost;
  final int? jumpPort;
  final String? jumpUsername;
  final String? jumpPassword;
  final String? jumpPrivateKey;
  final String? jumpPassphrase;

  // SOCKS5 proxy fields
  final String? proxyHost;
  final int? proxyPort;
  final String? proxyUsername;
  final String? proxyPassword;

  const SshConnectOptions({
    this.password,
    this.privateKey,
    this.passphrase,
    this.tmuxPath,
    this.workUsername,
    this.workPassword,
    this.timeout = 30,
    this.jumpHost,
    this.jumpPort,
    this.jumpUsername,
    this.jumpPassword,
    this.jumpPrivateKey,
    this.jumpPassphrase,
    this.proxyHost,
    this.proxyPort,
    this.proxyUsername,
    this.proxyPassword,
  });
}

/// シェルオプション
class ShellOptions {
  /// ターミナルタイプ
  final String term;

  /// カラム数
  final int cols;

  /// 行数
  final int rows;

  const ShellOptions({
    this.term = 'xterm-256color',
    this.cols = 80,
    this.rows = 24,
  });
}

/// SSH接続イベント
class SshEvents {
  /// データ受信時
  final void Function(Uint8List data)? onData;

  /// 接続クローズ時
  final void Function()? onClose;

  /// エラー発生時
  final void Function(Object error)? onError;

  /// Fires when the interactive shell session started by [SshClient.startShell]
  /// reaches EOF (user typed `exit` / `logout`, Ctrl-D, or the remote shell
  /// crashed). Raw-PTY mode uses this to pop the terminal screen instead of
  /// silently waiting for the keep-alive watchdog to misread the exit as a
  /// network drop and trigger a reconnect into a brand-new shell.
  final void Function()? onShellEnd;

  const SshEvents({this.onData, this.onClose, this.onError, this.onShellEnd});

  SshEvents copyWith({
    void Function(Uint8List data)? onData,
    void Function()? onClose,
    void Function(Object error)? onError,
    void Function()? onShellEnd,
  }) {
    return SshEvents(
      onData: onData ?? this.onData,
      onClose: onClose ?? this.onClose,
      onError: onError ?? this.onError,
      onShellEnd: onShellEnd ?? this.onShellEnd,
    );
  }
}

/// SSH接続状態
enum SshConnectionState { disconnected, connecting, connected, error }

/// Each transport may answer one conventional hidden password challenge.
/// Other PAM conversations require input that the saved password cannot supply.
SSHUserInfoRequestHandler passwordChallengeHandler(String password) {
  var sent = false;
  return (request) {
    if (request.prompts.isEmpty) return const <String>[];
    if (sent || request.prompts.length != 1) return null;
    final prompt = request.prompts.single;
    final label = prompt.promptText.trim().toLowerCase();
    if (prompt.echo || (label != 'password:' && label != 'password')) return null;
    sent = true;
    return [password];
  };
}

/// SSHクライアント
///
/// dartssh2をラップし、SSH接続を管理する。
class SshClient {
  SshClient({
    Future<SSHSocket> Function(String, int, Duration)? socketConnector,
    SSHClient Function(SSHSocket, String, SshConnectOptions)? transportFactory,
    SSHClient Function(SSHSocket, String, SshConnectOptions)?
    jumpTransportFactory,
    Stopwatch Function()? stopwatchFactory,
  }) : _socketConnector = socketConnector ?? _connectSocket,
       _transportFactory = transportFactory ?? _createTransport,
       _jumpTransportFactory = jumpTransportFactory ?? _createTransport,
       _stopwatchFactory = stopwatchFactory ?? Stopwatch.new;

  final Stopwatch Function() _stopwatchFactory;

  final Future<SSHSocket> Function(String, int, Duration) _socketConnector;
  final SSHClient Function(SSHSocket, String, SshConnectOptions)
  _transportFactory;
  final SSHClient Function(SSHSocket, String, SshConnectOptions)
  _jumpTransportFactory;

  static Future<SSHSocket> _connectSocket(
    String host,
    int port,
    Duration timeout,
  ) => SSHSocket.connect(host, port, timeout: timeout);

  static SSHClient _createTransport(
    SSHSocket socket,
    String username,
    SshConnectOptions options,
  ) {
    return SSHClient(
      SshIdentificationSocket(socket),
      username: username,
      keepAliveInterval: null,
      identities: options.privateKey == null
          ? null
          : _parsePrivateKey(options.privateKey!, options.passphrase),
      onPasswordRequest: options.password == null
          ? null
          : () => options.password!,
      // Support PAM / KbdInteractiveAuthentication servers (common on hardened
      // bastions and jump hosts where PasswordAuthentication is disabled).
      // Answer a single prompt at most once so wrong credentials never loop.
      onUserInfoRequest: options.password == null
          ? null
          : passwordChallengeHandler(options.password!),
    );
  }

  /// Open a byte stream using the authenticated transport (including jumps).
  /// This does not execute a command or acquire the terminal exec lock.
  Future<SSHSocket> openForward(String host, int port) async {
    final client = _client;
    if (client == null || !isConnected)
      throw SshConnectionError('SSH connection unavailable');
    return client.forwardLocal(host, port);
  }

  SSHClient? _client;
  SSHClient? _jumpClient;
  SSHSession? _session;
  SSHSocket? _socket;
  // Keep the outer transport independently of the forwarded target channel.
  // SSHClient.close can throw while closing channels, before destroying it.
  SSHSocket? _initialSocket;

  SshConnectionState _state = SshConnectionState.disconnected;
  SshEvents _events = const SshEvents();
  String? _lastError;

  StreamSubscription<Uint8List>? _stdoutSubscription;
  StreamSubscription<Uint8List>? _stderrSubscription;

  /// 持続的シェルセッション（ポーリング用）
  PersistentShell? _persistentShell;
  WorkUserShell? _workShell;

  /// 検出されたtmuxバイナリの絶対パス
  String? _tmuxPath;

  CommandExecutor? _commands;
  SshConnectOptions? _options;
  Future<void>? _terminalSetup;
  Future<void>? _persistentShellRestart;
  Stopwatch? _lastShellRestart;
  Future<void>? _probeInFlight;
  bool _closing = false;
  bool _disposed = false;
  _ConnectionAttempt? _connectionAttempt;
  Future<void>? _disposeFuture;

  /// A protocol request, independent of shell startup, polling and exec locks.
  /// All callers join the same probe; a late reply gets a second grace window
  /// without sending a second request or mis-associating SSH global replies.
  Future<void> probeTransport() {
    final existing = _probeInFlight;
    if (existing != null) return existing;
    late final Future<void> operation;
    operation = _probeTransport().whenComplete(() {
      if (identical(_probeInFlight, operation)) _probeInFlight = null;
    });
    _probeInFlight = operation;
    return operation;
  }

  Future<void> _probeTransport() async {
    final transport = _client;
    if (!isConnected || transport == null || transport.isClosed) {
      throw SshConnectionError('SSH transport closed');
    }
    final reply = transport.ping();
    try {
      await reply.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      await reply.timeout(const Duration(seconds: 5));
    }
    if (_closing || !identical(_client, transport) || transport.isClosed) {
      throw SshConnectionError('SSH transport changed during probe');
    }
  }

  /// Terminal-only work has its own budget and cannot fail SSH authentication.
  Future<void> prepareTerminal() {
    final existing = _terminalSetup;
    if (existing != null) return existing;
    late final Future<void> setup;
    setup = _prepareTerminal().catchError((Object error, StackTrace stack) {
      if (identical(_terminalSetup, setup)) _terminalSetup = null;
      Error.throwWithStackTrace(error, stack);
    });
    _terminalSetup = setup;
    return setup;
  }

  Future<void> _prepareTerminal() async {
    if (!isConnected) throw SshConnectionError('Not connected');
    final workUsername = _options?.workUsername;
    if (workUsername != null) {
      final shell = WorkUserShell(_client!);
      _workShell = shell;
      try {
        await shell.start(
          username: workUsername,
          password: _options?.workPassword ?? '',
        );
      } on WorkUserAuthenticationError catch (e) {
        if (identical(_workShell, shell)) _workShell = null;
        throw SshAuthenticationError(e.message);
      }
    }
    final configured = _options?.tmuxPath;
    if (configured != null && configured.isNotEmpty) {
      try {
        final result = await execTerminalWithExitCode(
          'test -x ${_shellEscape(configured)}',
          timeout: const Duration(seconds: 3),
        );
        if (result.exitCode == 0) _tmuxPath = configured;
      } catch (_) {
        /* Fall through to bounded discovery. */
      }
    }
    if (_tmuxPath == null) await _detectTmuxPath();
    if (_workShell == null) {
      await _startPersistentShell(timeout: const Duration(seconds: 3));
    }
  }

  /// tmuxの絶対パス（未検出なら null）
  String? get tmuxPath => _tmuxPath;

  /// Keep-aliveタイマー
  Timer? _keepAliveTimer;

  /// 接続監視用のStreamController
  final _connectionStateController =
      StreamController<SshConnectionState>.broadcast();

  /// 接続状態のストリーム（外部から監視用）
  Stream<SshConnectionState> get connectionStateStream =>
      _connectionStateController.stream;

  /// Keep-alive最小間隔（秒）
  static const int _minKeepAliveIntervalSeconds = 5;

  /// Keep-alive最大間隔（秒）
  static const int _maxKeepAliveIntervalSeconds = 30;

  /// 現在のKeep-alive間隔（動的に調整）
  int _currentKeepAliveIntervalSeconds = 10;

  /// Keep-alive連続成功回数
  int _keepAliveSuccessCount = 0;

  /// 現在の接続状態
  SshConnectionState get state => _state;

  /// 接続中かどうか
  bool get isConnected => _state == SshConnectionState.connected;

  /// 最後のエラーメッセージ
  String? get lastError => _lastError;

  /// SFTPクライアントを取得
  ///
  /// 接続済みの場合のみSFTPセッションを開始して返す。
  /// 使用後は呼び出し側で close() すること。
  Future<SftpClient> openSftp() async {
    if (!isConnected || _client == null) {
      throw SshConnectionError('SFTP requires an active SSH connection');
    }
    return await _client!.sftp();
  }

  /// SSH接続を確立する
  ///
  /// [host] ホスト名またはIPアドレス
  /// [port] ポート番号
  /// [username] ユーザー名
  /// [options] 接続オプション（認証情報など）
  Future<void> connect({
    required String host,
    required int port,
    required String username,
    required SshConnectOptions options,
  }) async {
    // バリデーション
    if (_disposed) throw SshConnectionError('SSH client disposed');
    _validateConnectionParams(host, port, username, options);
    if (_connectionAttempt != null || _client != null) {
      throw SshConnectionError('SSH client already connecting or connected');
    }
    final attempt = _ConnectionAttempt();
    _connectionAttempt = attempt;
    _options = options;
    _closing = false;

    _state = SshConnectionState.connecting;
    _lastError = null;
    _tmuxPath = null;
    final trimmedJumpHost = options.jumpHost?.trim();
    final hasJumpHost = trimmedJumpHost != null && trimmedJumpHost.isNotEmpty;
    final effectiveJumpHost = hasJumpHost ? trimmedJumpHost : null;
    final effectiveJumpPort = options.jumpPort ?? 22;
    var phase = hasJumpHost
        ? 'jump-host socket connection'
        : 'socket connection';
    final budget = _ConnectionBudget(
      Duration(seconds: options.timeout),
      hasJumpHost,
      _stopwatchFactory(),
      phase,
    );

    try {
      // Step 1: Create the initial socket (optionally through SOCKS5 proxy)
      SSHSocket initialSocket;
      if (options.proxyHost != null && options.proxyHost!.trim().isNotEmpty) {
        // Connect through SOCKS5 proxy
        final proxyTarget = effectiveJumpHost ?? host;
        final proxyTargetPort = hasJumpHost ? effectiveJumpPort : port;
        initialSocket = await attempt
            .wait(
              Socks5Socket.connect(
                proxyHost: options.proxyHost!.trim(),
                proxyPort: options.proxyPort ?? 1080,
                targetHost: proxyTarget,
                targetPort: proxyTargetPort,
                username: options.proxyUsername,
                password: options.proxyPassword,
                timeout: budget.remaining,
              ),
              onCancelledResult: (socket) => socket.destroy(),
            )
            .timeout(budget.remaining);
      } else {
        final directHost = effectiveJumpHost ?? host;
        final directPort = hasJumpHost ? effectiveJumpPort : port;
        initialSocket = await attempt
            .wait(
              _socketConnector(directHost, directPort, budget.remaining),
              onCancelledResult: (socket) => socket.destroy(),
            )
            .timeout(budget.remaining);
      }

      // Retain ownership even if parsing credentials or jump setup fails.
      if (attempt.isCancelled) {
        initialSocket.destroy();
        throw SshConnectionError('SSH connection cancelled');
      }
      _socket = initialSocket;
      _initialSocket = initialSocket;
      if (_disposed) throw SshConnectionError('SSH connection cancelled');
      // Step 2: If jump host is configured, establish jump connection first
      if (hasJumpHost) {
        phase = 'jump-host authentication';
        budget.enter(phase);
        final trimmedJumpUsername = options.jumpUsername?.trim();
        final jumpUsername =
            trimmedJumpUsername != null && trimmedJumpUsername.isNotEmpty
                ? trimmedJumpUsername
                : username;
        if (options.jumpPrivateKey == null && options.jumpPassword == null) {
          throw SshAuthenticationError(
            'No authentication method for jump host',
          );
        }
        _jumpClient = _jumpTransportFactory(
          initialSocket,
          jumpUsername,
          SshConnectOptions(
            privateKey: options.jumpPrivateKey,
            passphrase: options.jumpPassphrase,
            password: options.jumpPassword,
          ),
        );
        await _authenticate(_jumpClient!, attempt, budget);
        if (attempt.isCancelled) {
          throw SshConnectionError('SSH connection cancelled');
        }

        // Forward through jump host to the actual target.
        // Pass numeric loopback as originator IP (RFC 4254 §7.2; desktop parity)
        // because strict bastions may reject the literal hostname "localhost".
        phase = 'jump-host forwarding';
        budget.enter(phase, allowance: budget.forwardTimeout);
        final forwarded = await attempt
            .wait<SSHSocket>(
              _jumpClient!.forwardLocal(host, port, localHost: '127.0.0.1'),
              onCancelledResult: (socket) => socket.destroy(),
            )
            .timeout(budget.remaining);
        if (attempt.isCancelled) {
          forwarded.destroy();
          throw SshConnectionError('SSH connection cancelled');
        }
        _socket = forwarded;
      } else {
        _socket = initialSocket;
      }

      if (_disposed) throw SshConnectionError('SSH connection cancelled');
      phase = hasJumpHost ? 'target SSH authentication' : 'SSH authentication';
      budget.enter(phase, allowance: hasJumpHost ? budget.hopTimeout : null);
      _client = _transportFactory(_socket!, username, options);

      // 認証完了を待機
      await _authenticate(_client!, attempt, budget);

      if (attempt.isCancelled) {
        throw SshConnectionError('SSH connection cancelled');
      }
      final transport = _client!;
      if (transport.isClosed)
        throw SshConnectionError('SSH closed after authentication');
      _commands = CommandExecutor(transport.execute);
      // Observe real EOF directly, not only a later shell-command failure.
      unawaited(
        transport.done.then(
          (_) => _transportClosed(transport),
          onError: (Object error) => _transportClosed(transport, error),
        ),
      );

      _state = SshConnectionState.connected;
      _connectionStateController.add(_state);

      // Keep-aliveを開始
      _startKeepAlive();
    } catch (e) {
      // Cancellation owns its cleanup and must not turn an intentional close
      // into an error (or clear resources belonging to a later open).
      if (attempt.isCancelled) {
        throw SshConnectionError('SSH connection cancelled');
      }
      _state = SshConnectionState.error;
      // Authentication also waits for the server greeting and key exchange.
      // Do not present Dart's generic "Future not completed" as a diagnosis.
      final cause = e is TimeoutException ? budget.timeoutError() : e;
      final detail = _sshErrorMessage(cause);
      final message = 'Connection failed during $phase: $detail';
      _lastError = message;
      await _cleanup();
      if (e is SSHAuthFailError || e is SshAuthenticationError) {
        throw SshAuthenticationError(message, e);
      }
      throw SshConnectionError(message, cause);
    } finally {
      budget.stop();
    }
  }

  Future<void> _authenticate(
    SSHClient transport,
    _ConnectionAttempt attempt,
    _ConnectionBudget budget,
  ) async {
    try {
      final remaining = budget.remaining;
      await attempt.wait(transport.authenticated).timeout(remaining);
      budget.remaining;
    } on SSHAuthAbortError {
      // dartssh2 replaces handshake/socket errors with a generic auth abort.
      // Its completed transport future still has the actual cause. Only read
      // it once closed, so error reporting cannot introduce an unbounded wait.
      if (transport.isClosed) await transport.done;
      rethrow;
    }
  }

  void _transportClosed(SSHClient transport, [Object? error]) {
    if (_closing || !identical(_client, transport)) return;
    _lastError = error == null
        ? 'SSH transport closed'
        : 'SSH transport closed: ${_sshErrorMessage(error)}';
    _updateState(SshConnectionState.error);
    _events.onError?.call(SshConnectionError(_lastError!));
  }

  String _shellEscape(String value) {
    return "'${value.replaceAll("'", "'\\''")}'";
  }

  /// 接続パラメータをバリデート
  void _validateConnectionParams(
    String host,
    int port,
    String username,
    SshConnectOptions options,
  ) {
    if (host.trim().isEmpty) {
      throw SshConnectionError('Host is required');
    }
    if (username.trim().isEmpty) {
      throw SshConnectionError('Username is required');
    }
    if (port < 1 || port > 65535) {
      throw SshConnectionError('Invalid port number: $port');
    }
    if (options.jumpHost?.trim().isNotEmpty == true) {
      final jumpPort = options.jumpPort ?? 22;
      if (jumpPort < 1 || jumpPort > 65535) {
        throw SshConnectionError('Invalid jump port number: $jumpPort');
      }
    }
    if (options.timeout <= 0) {
      throw SshConnectionError('SSH timeout must be positive');
    }
    if (options.password == null && options.privateKey == null) {
      throw SshAuthenticationError(
        'Either password or privateKey must be provided',
      );
    }
  }

  /// 秘密鍵をパース
  static List<SSHKeyPair> _parsePrivateKey(
    String privateKey,
    String? passphrase,
  ) {
    try {
      // SSHKeyPair.fromPem は List<SSHKeyPair> を返す
      final keyPairs = SSHKeyPair.fromPem(privateKey, passphrase);
      if (keyPairs.isEmpty) {
        throw SshAuthenticationError('No valid key found in PEM data');
      }
      return keyPairs;
    } on FormatException catch (e) {
      throw SshAuthenticationError('Invalid private key format: ${e.message}');
    } catch (e) {
      if (e is SshAuthenticationError) rethrow;
      if (passphrase == null && privateKey.contains('ENCRYPTED')) {
        throw SshAuthenticationError(
          'Private key is encrypted, passphrase required',
        );
      }
      throw SshAuthenticationError('Failed to parse private key: $e');
    }
  }

  /// 接続を切断する
  Future<void> disconnect() async {
    await _cleanup();
    _updateState(SshConnectionState.disconnected);
    _events.onClose?.call();
  }

  /// 状態を更新してストリームに通知
  void _updateState(SshConnectionState newState) {
    if (_state != newState) {
      _state = newState;
      _connectionStateController.add(newState);
    }
  }

  /// リソースをクリーンアップ
  Future<void> _cleanup() async {
    _closing = true;
    _connectionAttempt?.cancel();
    _connectionAttempt = null;
    _commands = null;
    // Keep-aliveを停止
    _stopKeepAlive();

    // Detach ownership before the first await. Authentication may fail as a
    // consequence of closing the transport; its catch must not close twice.
    final workShell = _workShell;
    _workShell = null;
    final persistentShell = _persistentShell;
    _persistentShell = null;
    final stdoutSubscription = _stdoutSubscription;
    final stderrSubscription = _stderrSubscription;
    _stdoutSubscription = null;
    _stderrSubscription = null;
    final session = _session;
    _session = null;
    final client = _client;
    _client = null;
    final socket = _socket;
    _socket = null;
    final initialSocket = _initialSocket;
    _initialSocket = null;
    final jumpClient = _jumpClient;
    _jumpClient = null;
    _terminalSetup = null;
    _persistentShellRestart = null;
    _lastShellRestart = null;

    // Close both hops immediately, before awaiting terminal subscriptions.
    // A socket that has not yet acquired an SSH transport needs destruction
    // too; graceful close alone can leave its receive side alive.
    await Future.wait([
      _finishCleanup(() => session?.close()),
      _finishCleanup(() => client?.close()),
      _finishCleanup(() => jumpClient?.close()),
      _finishCleanup(() => socket?.destroy()),
      if (!identical(initialSocket, socket))
        _finishCleanup(() => initialSocket?.destroy()),
      _finishCleanup(() => persistentShell?.dispose()),
      _finishCleanup(() => workShell?.dispose()),
      _finishCleanup(() => stdoutSubscription?.cancel()),
      _finishCleanup(() => stderrSubscription?.cancel()),
    ]);
  }

  Future<void> _finishCleanup(FutureOr<void> Function() release) async {
    try {
      await release();
    } catch (error) {
      // A channel close may try to write to an already-closed transport.
      // Still release every other resource and preserve the original failure.
      debugPrint('SSH cleanup: $error');
    }
  }

  /// 持続的シェルを開始
  Future<void> _startPersistentShell({Duration? timeout}) async {
    if (_client == null) return;

    _lastShellRestart = _stopwatchFactory()..start();
    try {
      _persistentShell = PersistentShell(_client!);
      await _persistentShell!.start(timeout: timeout);
    } catch (e) {
      // 持続的シェルの開始に失敗しても接続自体は継続
      // 従来のexec()メソッドにフォールバック
      await _persistentShell?.dispose();
      _persistentShell = null;
    }
  }

  /// 持続的シェルを再起動
  Future<void> restartPersistentShell() async {
    if (_client == null || !isConnected) return;

    try {
      await _persistentShell?.dispose();
      _persistentShell = PersistentShell(_client!);
      await _persistentShell!.start();
    } catch (e) {
      _persistentShell = null;
    }
  }

  Future<void> _detectTmuxPath() async {
    // Prefer a non-system tmux already ahead in PATH, then user-local /
    // Homebrew overrides ($HOME/.local/bin, $HOME/bin, /opt/homebrew/bin,
    // /usr/local/bin, linuxbrew) before falling back to /usr/bin/tmux.
    // Non-interactive SSH omits ~/.local/bin from PATH on Linux, so picking
    // /usr/bin/tmux first can hit a protocol mismatch ("server exited
    // unexpectedly") against a newer local tmux server.
    final probes = <(String, Duration)>[
      (
        r'''p=$(command -v tmux 2>/dev/null); case "$p" in /usr/bin/tmux|/bin/tmux|'') ;; /*) printf '%s\n' "$p"; exit;; esac; for p in "$HOME/.local/bin/tmux" "$HOME/bin/tmux" /opt/homebrew/bin/tmux /usr/local/bin/tmux /home/linuxbrew/.linuxbrew/bin/tmux /usr/bin/tmux; do if test -x "$p"; then printf '%s\n' "$p"; exit; fi; done''',
        const Duration(seconds: 3),
      ),
      (
        r"$SHELL -lc 'command -v tmux'",
        const Duration(seconds: 5),
      ),
    ];
    for (final (command, timeout) in probes) {
      try {
        final result = await execTerminalWithExitCode(
          command,
          timeout: timeout,
        );
        final path = result.stdout.trim();
        if (result.exitCode == 0 &&
            path.startsWith('/') &&
            !path.contains('\n')) {
          _tmuxPath = path;
          return;
        }
      } catch (_) {
        /* Detection failure belongs to terminal setup, not SSH. */
      }
    }
  }

  /// コマンド内の `tmux` を検出済み絶対パスに置換
  String _resolveTmuxCommand(String command) {
    if (_tmuxPath == null) {
      debugPrint('_resolveTmuxCommand: _tmuxPath=null, command unchanged');
      return command;
    }
    final resolved = command.replaceAllMapped(
      RegExp(r'(^|;\s*)tmux\b'),
      (m) => '${m[1]}${_shellEscape(_tmuxPath!)}',
    );
    if (resolved != command) {
      debugPrint('_resolveTmuxCommand: "$command" => "$resolved"');
    }
    return resolved;
  }

  /// Keep-aliveを開始
  ///
  /// 定期的に軽量なコマンドを実行して接続が生きているか確認する。
  /// 接続が切れていれば即座にエラー状態に遷移する。
  /// 間隔は動的に調整される（成功時は延長、失敗時は短縮）。
  void _startKeepAlive() {
    _stopKeepAlive();
    _currentKeepAliveIntervalSeconds = 10; // 初期値10秒
    _keepAliveSuccessCount = 0;
    _scheduleNextKeepAlive();
  }

  /// 次のKeep-aliveをスケジュール
  void _scheduleNextKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = Timer(
      Duration(seconds: _currentKeepAliveIntervalSeconds),
      () async {
        await _sendKeepAlive();
        if (isConnected) {
          _scheduleNextKeepAlive();
        }
      },
    );
  }

  /// Keep-aliveを停止
  void _stopKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
  }

  /// Keep-alive間隔を調整
  void _adjustKeepAliveInterval({required bool success}) {
    if (success) {
      _keepAliveSuccessCount++;
      // 3回連続成功で間隔を延長
      if (_keepAliveSuccessCount >= 3) {
        _currentKeepAliveIntervalSeconds =
            (_currentKeepAliveIntervalSeconds + 5).clamp(
              _minKeepAliveIntervalSeconds,
              _maxKeepAliveIntervalSeconds,
            );
        _keepAliveSuccessCount = 0;
      }
    } else {
      // 失敗時は最小間隔に戻す
      _currentKeepAliveIntervalSeconds = _minKeepAliveIntervalSeconds;
      _keepAliveSuccessCount = 0;
    }
  }

  /// Keep-aliveパケットを送信
  Future<void> _sendKeepAlive() async {
    if (!isConnected || _client == null) {
      return;
    }

    try {
      await probeTransport();
      _adjustKeepAliveInterval(success: true);
    } catch (e) {
      if (_closing || !isConnected) return;
      _adjustKeepAliveInterval(success: false);
      // Keep-alive失敗 = 接続切断
      _lastError = 'Connection lost: $e';
      _updateState(SshConnectionState.error);
      _events.onError?.call(SshConnectionError(_lastError!));
      _events.onClose?.call();
    }
  }

  /// インタラクティブシェルを開始する
  ///
  /// [options] シェルオプション
  Future<void> startShell([ShellOptions options = const ShellOptions()]) async {
    if (!isConnected || _client == null) {
      throw SshConnectionError('Not connected');
    }

    try {
      _session = await _client!.shell(
        pty: SSHPtyConfig(
          type: options.term,
          width: options.cols,
          height: options.rows,
        ),
      );

      // stdout/stderrのリスナーを設定
      _stdoutSubscription = _session!.stdout.listen(
        _handleData,
        onError: _handleError,
        onDone: _handleDone,
      );

      _stderrSubscription = _session!.stderr.listen(
        _handleData,
        onError: _handleError,
      );
    } catch (e) {
      throw SshConnectionError('Failed to start shell: $e', e);
    }
  }

  /// データ受信ハンドラ
  void _handleData(Uint8List data) {
    _events.onData?.call(data);
  }

  /// エラーハンドラ
  void _handleError(Object error) {
    _lastError = error.toString();
    _events.onError?.call(error);
  }

  /// 完了ハンドラ
  void _handleDone() {
    if (_closing) return;
    _state = SshConnectionState.disconnected;
    // Fire the dedicated shell-end signal first so consumers (raw PTY
    // backend → terminal screen) can route a clean disconnect *before*
    // the generic onClose listeners or any background watchdog can
    // misread this as a transport failure and queue a reconnect.
    _events.onShellEnd?.call();
    _events.onClose?.call();
  }

  /// シェルにデータを書き込む
  ///
  /// [data] 送信データ（文字列）
  void write(String data) {
    if (!isConnected || _session == null) {
      throw SshConnectionError('Not connected or shell not started');
    }
    _session!.write(utf8.encode(data));
  }

  /// シェルにバイトデータを書き込む
  ///
  /// [data] 送信データ（バイト）
  void writeBytes(Uint8List data) {
    if (!isConnected || _session == null) {
      throw SshConnectionError('Not connected or shell not started');
    }
    _session!.write(data);
  }

  /// ターミナルサイズを変更する
  ///
  /// [cols] カラム数
  /// [rows] 行数
  void resize(int cols, int rows) {
    if (_session == null) {
      return; // シェルが開始されていない場合は何もしない
    }

    try {
      _session!.resizeTerminal(cols, rows);
    } catch (e) {
      // リサイズエラーは警告のみ（致命的ではない）
      _lastError = 'Failed to resize: $e';
    }
  }

  /// コマンドを実行して結果を取得する
  ///
  /// [command] 実行コマンド
  /// [timeout] タイムアウト時間
  /// 戻り値: コマンド出力
  Future<String> exec(String command, {Duration? timeout}) async {
    if (!isConnected || _client == null) {
      throw SshConnectionError('Not connected');
    }

    final result = await execWithExitCode(command, timeout: timeout);
    return result.stdout + result.stderr;
  }

  /// 持続的シェル経由でコマンドを実行（高速）
  ///
  /// チャネル開閉のオーバーヘッドを排除し、1 RTT程度で実行可能。
  /// ポーリングなど高頻度のコマンド実行に適している。
  ///
  /// [command] 実行コマンド
  /// [timeout] タイムアウト時間
  /// 戻り値: コマンド出力
  Future<String> execPersistent(String command, {Duration? timeout}) async {
    if (!isConnected || _client == null) {
      throw SshConnectionError('Not connected');
    }

    if (_options?.workUsername != null) {
      return execTerminal(command, timeout: timeout);
    }

    // Fall back to a one-shot exec() if the persistent shell is unavailable,
    // and schedule a background restart so transient timeouts do not leave
    // polling permanently degraded to per-tick SSH channels.
    if (_persistentShell == null || !_persistentShell!.isStarted) {
      _schedulePersistentShellRestart();
      return exec(command, timeout: timeout);
    }

    try {
      return await _persistentShell!.exec(_resolveTmuxCommand(command), timeout: timeout);
    } on PersistentShellError catch (e) {
      if (_persistentShell != null && !_persistentShell!.isStarted) {
        _schedulePersistentShellRestart();
      }
      // Retrying after a timeout/EOF could execute a mutation twice. Only a
      // command rejected before it was sent (for example a busy shell) may
      // use the ordinary channel fallback.
      if (e.mayHaveExecuted) rethrow;
      return exec(command, timeout: timeout);
    }
  }

  void _schedulePersistentShellRestart() {
    if (_closing ||
        _disposed ||
        !isConnected ||
        _client == null ||
        _client!.isClosed ||
        _options?.workUsername != null ||
        _persistentShellRestart != null) {
      return;
    }
    final last = _lastShellRestart;
    if (last != null && last.elapsed < const Duration(seconds: 30)) return;
    // Also bound retries when the channel opens successfully but exits immediately.
    _lastShellRestart = _stopwatchFactory()..start();
    final transport = _client!;
    late final Future<void> restart;
    restart = () async {
      final candidate = PersistentShell(transport);
      try {
        await candidate.start(timeout: const Duration(seconds: 3));
        if (_closing || _disposed || !identical(_client, transport)) {
          await candidate.dispose();
          return;
        }
        final previous = _persistentShell;
        _persistentShell = candidate;
        await previous?.dispose();
      } catch (_) {
        await candidate.dispose();
      }
    }()
        .whenComplete(() {
          if (identical(_persistentShellRestart, restart)) {
            _persistentShellRestart = null;
          }
        });
    _persistentShellRestart = restart;
    unawaited(restart);
  }

  /// コマンドを実行して終了コードを取得する
  ///
  /// [command] 実行コマンド
  /// 戻り値: (stdout, stderr, exitCode)
  Future<({String stdout, String stderr, int? exitCode})> execWithExitCode(
    String command, {
    Duration? timeout,
  }) async {
    if (!isConnected || _client == null) {
      throw SshConnectionError('Not connected');
    }

    final commands = _commands;
    if (commands == null) throw SshConnectionError('Not connected');
    try {
      return await commands.run(
        _resolveTmuxCommand(command),
        timeout: timeout ?? const Duration(seconds: 15),
      );
    } on TimeoutException catch (e) {
      throw SshConnectionError('Command execution timed out', e);
    } catch (e) {
      throw SshConnectionError('Failed to execute command: $e', e);
    }
  }

  /// Native tmux commands run in the prepared working-user channel. General
  /// SSH commands (including raw-shell probes) retain the login identity.
  Future<String> execTerminal(String command, {Duration? timeout}) async {
    if (_options?.workUsername == null) return exec(command, timeout: timeout);
    final result = await execTerminalWithExitCode(command, timeout: timeout);
    return result.stdout + result.stderr;
  }

  Future<CommandResult> execTerminalWithExitCode(
    String command, {
    Duration? timeout,
  }) async {
    if (_options?.workUsername == null) {
      return execWithExitCode(command, timeout: timeout);
    }
    final shell = _workShell;
    if (!isConnected || shell == null) {
      throw SshConnectionError('Working-user terminal has not been prepared');
    }
    try {
      return await shell.run(
        _resolveTmuxCommand(command),
        timeout: timeout ?? const Duration(seconds: 15),
      );
    } on TimeoutException catch (e) {
      throw SshConnectionError(
        'Working-user command timed out; reconnect to continue',
        e,
      );
    } catch (e) {
      throw SshConnectionError(
        'Working-user command failed; reconnect to continue',
        e,
      );
    }
  }

  /// イベントハンドラを設定する
  void setEventHandlers(SshEvents events) {
    _events = events;
  }

  /// イベントハンドラを更新する
  void updateEventHandlers({
    void Function(Uint8List data)? onData,
    void Function()? onClose,
    void Function(Object error)? onError,
    void Function()? onShellEnd,
  }) {
    _events = _events.copyWith(
      onData: onData,
      onClose: onClose,
      onError: onError,
      onShellEnd: onShellEnd,
    );
  }

  /// リソースを解放する
  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    await disconnect();
    await _connectionStateController.close();
  }
}

/// Monotonic, bounded budgets: dial + first SSH hop, forwarding, target SSH.
/// Only hop boundaries reset a deadline; progress within a hop never does.
class _ConnectionBudget {
  _ConnectionBudget(this.hopTimeout, bool jump, this._watch, this._phase)
    : forwardTimeout = hopTimeout < const Duration(seconds: 10)
          ? hopTimeout
          : const Duration(seconds: 10) {
    _overallLimit = jump ? hopTimeout * 2 + forwardTimeout : hopTimeout;
    _deadline = hopTimeout;
    _watch.start();
  }

  final Duration hopTimeout;
  final Duration forwardTimeout;
  final Stopwatch _watch;
  late final Duration _overallLimit;
  late Duration _deadline;
  String _phase;
  Duration _phaseStart = Duration.zero;
  final List<String> _completed = [];

  void enter(String phase, {Duration? allowance}) {
    // A late completion must not buy another hop after its budget expired.
    remaining;
    final elapsed = _watch.elapsed;
    _completed.add('$_phase ${_seconds(elapsed - _phaseStart)}s');
    _phase = phase;
    _phaseStart = elapsed;
    if (allowance != null) _deadline = elapsed + allowance;
  }

  Duration get remaining {
    final limit = _deadline < _overallLimit ? _deadline : _overallLimit;
    final left = limit - _watch.elapsed;
    if (left <= Duration.zero) throw timeoutError();
    return left;
  }

  TimeoutException timeoutError() => TimeoutException(
    'SSH wait timed out: $_phase; '
    'phase ${_seconds(_watch.elapsed - _phaseStart)}s, '
    'total ${_seconds(_watch.elapsed)}s '
    '(overall limit ${_seconds(_overallLimit)}s). '
    'SSH authentication includes server greeting, key exchange and login.'
    '${_completed.isEmpty ? '' : ' Completed: ${_completed.join(', ')}.'}',
  );

  static String _seconds(Duration duration) =>
      (duration.inMicroseconds / Duration.microsecondsPerSecond)
          .toStringAsFixed(1);

  void stop() => _watch.stop();
}

/// Interrupts waits promptly without dropping late sockets/channels or errors.
/// Dart futures are not cancellable: a dial already handed to the OS can still
/// finish after Disconnect, so its eventual resource must be destroyed too.
class _ConnectionAttempt {
  final _cancelled = Completer<void>();
  bool get isCancelled => _cancelled.isCompleted;

  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }

  Future<T> wait<T>(
    Future<T> operation, {
    void Function(T)? onCancelledResult,
  }) {
    return Future.any([
      operation.then((value) {
        if (isCancelled) {
          onCancelledResult?.call(value);
          throw SshConnectionError('SSH connection cancelled');
        }
        return value;
      }),
      _cancelled.future.then<T>(
        (_) => throw SshConnectionError('SSH connection cancelled'),
      ),
    ]);
  }
}

/// SSHクライアントを作成する
SshClient createSshClient() {
  return SshClient();
}
