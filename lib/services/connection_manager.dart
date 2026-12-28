/// Connection Manager - Unified interface for FTP, SFTP, and FTPS protocols.
///
/// Delegates operations to [FTPService] or [SFTPService] based on the
/// active connection's protocol. Provides a single API for file browsing,
/// uploads, downloads, and file management operations.
///
/// Dead-connection handling: after the phone sleeps or the app sits in the
/// background, Android/NAT often drops the TCP connection silently. The
/// socket stays "open" (half-open), so requests are sent but never
/// answered and never fail. To keep the UI from loading forever:
///  * short metadata operations run under a timeout; a timeout counts as
///    "connection lost" -> reconnect once and retry once;
///  * after the app returns from a long enough background pause, the next
///    operation first runs a cheap health check and reconnects if it fails;
///  * concurrent operations share one in-flight reconnect.
import 'dart:async';
import 'dart:io';
import 'package:flutter/widgets.dart';
import '../models/connection_model.dart';
import '../models/file_item_model.dart';
import 'ftp_service.dart';
import 'sftp_service.dart';
import 'ssh_service.dart';

/// Thrown when the server stopped answering and reconnecting didn't help.
/// The message is shown as-is by the UI's error/retry state.
class ConnectionLostException implements Exception {
  final String message;
  const ConnectionLostException([
    this.message = 'Connection lost. Tap retry to reconnect.',
  ]);

  @override
  String toString() => message;
}

/// Process-wide app lifecycle tracking, shared by every [ConnectionManager]
/// (file browser, transfers, editor...) so only one observer is registered.
class _AppLifecycleWatcher with WidgetsBindingObserver {
  _AppLifecycleWatcher._();

  static _AppLifecycleWatcher? _instance;

  /// Background pauses shorter than this don't trigger a health check
  static const Duration _minPause = Duration(seconds: 10);

  DateTime? _backgroundedAt;

  /// Incremented each time the app resumes after a pause >= [_minPause].
  /// Each manager remembers the value it last verified against.
  int resumeGeneration = 0;

  static _AppLifecycleWatcher ensure() {
    final existing = _instance;
    if (existing != null) return existing;
    final watcher = _AppLifecycleWatcher._();
    _instance = watcher;
    try {
      WidgetsBinding.instance.addObserver(watcher);
    } catch (e) {
      // No binding (e.g. plain Dart tests): timeouts still protect us
      debugPrint('ConnectionManager: lifecycle observer unavailable: $e');
    }
    return watcher;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _backgroundedAt ??= DateTime.now();
      case AppLifecycleState.resumed:
        final since = _backgroundedAt;
        _backgroundedAt = null;
        if (since != null && DateTime.now().difference(since) >= _minPause) {
          resumeGeneration++;
        }
      case AppLifecycleState.inactive:
        break;
    }
  }
}

/// Unified connection manager for all protocols
class ConnectionManager {
  /// Timeout for directory listings (large dirs on slow links take a while)
  static const Duration _listTimeout = Duration(seconds: 25);

  /// Timeout for other quick metadata operations
  static const Duration _metadataTimeout = Duration(seconds: 20);

  /// Timeout for the post-resume health check
  static const Duration _healthCheckTimeout = Duration(seconds: 5);

  FTPService? _ftpService;
  SFTPService? _sftpService;
  ConnectionModel? _activeConnection;

  /// Bumped on every successful (re)connect. An operation that fails after
  /// the epoch moved on was running on a connection someone else already
  /// replaced, so it just retries instead of reconnecting again.
  int _epoch = 0;

  /// Shared in-flight reconnect / health check (see [_reconnect])
  Future<void>? _reconnecting;
  Future<void>? _healthChecking;

  /// [_AppLifecycleWatcher.resumeGeneration] last verified by this manager
  int _checkedResumeGeneration = 0;

  /// Downloads/uploads/server copies running on this manager. While one
  /// is active the connection is busy (and evidently alive), so health
  /// checks are skipped and a metadata timeout doesn't tear it down.
  int _longOpsInFlight = 0;

  bool get isConnected {
    if (_activeConnection == null) return false;

    switch (_activeConnection!.protocol) {
      case ConnectionProtocol.ftp:
      case ConnectionProtocol.ftps:
        return _ftpService?.isConnected ?? false;
      case ConnectionProtocol.sftp:
        return _sftpService?.isConnected ?? false;
    }
  }

  ConnectionModel? get activeConnection => _activeConnection;

  /// Connect to server
  Future<bool> connect(ConnectionModel connection) async {
    final watcher = _AppLifecycleWatcher.ensure();

    // Drop any previous services, including dead ones that no longer
    // report isConnected, so their sockets aren't leaked
    if (_ftpService != null || _sftpService != null) {
      await disconnect();
    }

    _activeConnection = connection;

    final bool ok;
    switch (connection.protocol) {
      case ConnectionProtocol.ftp:
      case ConnectionProtocol.ftps:
        _ftpService = FTPService();
        ok = await _ftpService!.connect(connection);

      case ConnectionProtocol.sftp:
        _sftpService = SFTPService();
        ok = await _sftpService!.connect(connection);
    }
    if (ok) {
      _epoch++;
      // A fresh connection needs no post-resume health check
      _checkedResumeGeneration = watcher.resumeGeneration;
    }
    return ok;
  }

  /// Disconnect from server
  Future<void> disconnect() async {
    final ftp = _ftpService;
    final sftp = _sftpService;
    _ftpService = null;
    _sftpService = null;
    _activeConnection = null;

    if (ftp != null) await ftp.disconnect();
    if (sftp != null) await sftp.disconnect();
  }

  /// Run a quick metadata [op] under [timeout], reconnecting once if the
  /// connection was dropped or stopped answering, then retrying once.
  Future<T> _withReconnect<T>(
    Future<T> Function() op, {
    Duration timeout = _metadataTimeout,
  }) {
    return _run(() => op().timeout(timeout), retryOnTimeout: true);
  }

  /// Run a long operation (transfer, server copy) without an overall
  /// timeout. Dead connections are still caught up front by the liveness
  /// and health checks, and mid-transfer by the services' own watchdogs.
  Future<T> _withReconnectLong<T>(Future<T> Function() op) {
    // Count only the operation itself, not the pre-flight checks, so the
    // health check still runs before a transfer starts.
    return _run(() async {
      _longOpsInFlight++;
      try {
        return await op();
      } finally {
        _longOpsInFlight--;
      }
    }, retryOnTimeout: false);
  }

  Future<T> _run<T>(
    Future<T> Function() op, {
    required bool retryOnTimeout,
  }) async {
    final connection = _activeConnection;
    if (connection == null) throw Exception('Not connected');

    // Another operation is already reconnecting: wait for it
    final pending = _reconnecting;
    if (pending != null) await pending;

    if (!isConnected) {
      await _reconnect(connection, _epoch);
    } else {
      await _checkHealthAfterResume(connection);
    }

    final epoch = _epoch;
    try {
      return await op();
    } catch (e) {
      final timedOut = e is TimeoutException;
      if (timedOut && !retryOnTimeout) rethrow;
      if (!timedOut && !_isConnectionLost(e) && isConnected) rethrow;

      // A metadata request stuck behind a running transfer on the same
      // connection isn't proof the link is dead; don't kill the transfer.
      if (timedOut && _longOpsInFlight > 0) {
        throw const ConnectionLostException(
          'Server is not responding. Please try again.',
        );
      }

      // The owner called disconnect() meanwhile (e.g. screen closed):
      // don't resurrect the connection behind its back
      if (_activeConnection == null && _reconnecting == null) rethrow;

      debugPrint('ConnectionManager: connection lost ($e), reconnecting');
      await _reconnect(connection, epoch);
      try {
        return await op();
      } catch (e2) {
        if (e2 is TimeoutException || _isConnectionLost(e2) || !isConnected) {
          throw const ConnectionLostException();
        }
        rethrow;
      }
    }
  }

  /// After a long background pause, verify the connection with a cheap
  /// round trip before trusting it; reconnect if it doesn't answer.
  Future<void> _checkHealthAfterResume(ConnectionModel connection) async {
    final generation = _AppLifecycleWatcher.ensure().resumeGeneration;
    if (generation == _checkedResumeGeneration) return;
    if (_longOpsInFlight > 0) {
      // A transfer is using the connection; it has its own stall watchdog
      _checkedResumeGeneration = generation;
      return;
    }

    final inFlight = _healthChecking;
    if (inFlight != null) return inFlight;

    final check = () async {
      final epoch = _epoch;
      final bool alive;
      switch (connection.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          alive =
              await _ftpService?.ping(timeout: _healthCheckTimeout) ?? false;
        case ConnectionProtocol.sftp:
          alive =
              await _sftpService?.ping(timeout: _healthCheckTimeout) ?? false;
      }
      _checkedResumeGeneration = generation;
      if (!alive) {
        debugPrint('ConnectionManager: stale after resume, reconnecting');
        await _reconnect(connection, epoch);
      }
    }();
    _healthChecking = check;
    try {
      await check;
    } finally {
      if (identical(_healthChecking, check)) _healthChecking = null;
    }
  }

  /// Reconnect, sharing one in-flight attempt between concurrent callers.
  /// [seenEpoch] is the connection epoch the caller failed on: if a
  /// reconnect already happened since, there's nothing to do.
  Future<void> _reconnect(ConnectionModel connection, int seenEpoch) {
    final inFlight = _reconnecting;
    if (inFlight != null) return inFlight;
    if (_epoch != seenEpoch && isConnected) return Future.value();

    final attempt = () async {
      await disconnect();
      if (!await connect(connection)) {
        // Keep the connection target so a later retry can reconnect
        _activeConnection = connection;
        throw const ConnectionLostException(
          'Connection lost and reconnecting failed. Tap retry to try again.',
        );
      }
    }();
    _reconnecting = attempt;
    // Clear the slot once settled; errors are delivered to the callers
    attempt.then(
      (_) => _reconnecting = null,
      onError: (_) => _reconnecting = null,
    );
    return attempt;
  }

  static bool _isConnectionLost(Object e) {
    final msg = e.toString();
    return e is SocketException ||
        e is TimeoutException ||
        e is ConnectionLostException ||
        msg.contains('Connection closed') ||
        msg.contains('Connection lost') ||
        msg.contains('SftpAbortError') ||
        msg.contains('SSHStateError') ||
        msg.contains('SocketException') ||
        msg.contains('Broken pipe') ||
        msg.contains('Connection reset') ||
        msg.contains('Timeout reached') ||
        msg.contains('Not connected');
  }

  /// List directory contents
  Future<List<FileItemModel>> listDirectory(String path) {
    return _withReconnect(timeout: _listTimeout, () async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return await _ftpService!.listDirectory(path);
        case ConnectionProtocol.sftp:
          return await _sftpService!.listDirectory(path);
      }
    });
  }

  /// Create directory
  Future<bool> createDirectory(String path, String name) {
    return _withReconnect(() async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return await _ftpService!.createDirectory(path, name);
        case ConnectionProtocol.sftp:
          return await _sftpService!.createDirectory(path, name);
      }
    });
  }

  /// Create an empty file
  Future<bool> createFile(String path, String name) {
    return _withReconnect(() async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return await _ftpService!.createFile(path, name);
        case ConnectionProtocol.sftp:
          return await _sftpService!.createFile(path, name);
      }
    });
  }

  /// Rename file/folder
  Future<bool> rename(String oldPath, String newPath) {
    return _withReconnect(() async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return await _ftpService!.rename(oldPath, newPath);
        case ConnectionProtocol.sftp:
          return await _sftpService!.rename(oldPath, newPath);
      }
    });
  }

  /// Delete file
  Future<bool> deleteFile(String path) {
    return _withReconnect(() async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return await _ftpService!.deleteFile(path);
        case ConnectionProtocol.sftp:
          return await _sftpService!.deleteFile(path);
      }
    });
  }

  /// Delete directory
  Future<bool> deleteDirectory(String path) {
    return _withReconnect(() async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return await _ftpService!.deleteDirectory(path);
        case ConnectionProtocol.sftp:
          return await _sftpService!.deleteDirectory(path);
      }
    });
  }

  /// Delete a folder and everything inside it.
  ///
  /// SFTP and FTP can only remove *empty* folders (SFTP answers
  /// "Failure (code 4)" otherwise), so the contents are removed first:
  /// - SFTP: one `rm -rf` over SSH (fast, even for huge folders). If the
  ///   account has no shell (SFTP-only / chroot), fall back to deleting
  ///   item by item over SFTP.
  /// - FTP/FTPS: item by item (list, delete files, recurse, remove folder).
  ///
  /// [onDeleted] is called after each item removed in item-by-item mode.
  /// Throws an [Exception] with a readable reason on failure.
  Future<void> deleteDirectoryRecursive(
    String path, {
    void Function(int deletedCount)? onDeleted,
    bool Function()? isCancelled,
  }) async {
    final normalized = path.replaceAll(RegExp(r'/+$'), '');
    // Never let a bad path turn into "delete everything".
    if (normalized.isEmpty ||
        normalized == '.' ||
        normalized == '..' ||
        normalized.split('/').any((s) => s == '..')) {
      throw Exception('Refusing to delete "$path"');
    }
    final connection = _activeConnection;
    if (connection == null) throw Exception('Not connected');

    if (connection.protocol == ConnectionProtocol.sftp &&
        await _deleteViaShell(connection, normalized)) {
      return;
    }

    var count = 0;
    Future<void> walk(String dir) async {
      if (isCancelled?.call() == true) throw Exception('Cancelled');
      final children = await listDirectory(dir);
      for (final child in children) {
        if (isCancelled?.call() == true) throw Exception('Cancelled');
        if (child.isDirectory) {
          await walk(child.path);
        } else if (!await deleteFile(child.path)) {
          throw Exception(
            'Could not delete "${child.name}": ${deleteErrorReason()}',
          );
        } else {
          onDeleted?.call(++count);
        }
      }
      if (!await deleteDirectory(dir)) {
        throw Exception(
          'Could not delete folder "${dir.split('/').last}": '
          '${deleteErrorReason()}',
        );
      }
      onDeleted?.call(++count);
    }

    await walk(normalized);
  }

  /// Try `rm -rf` on the server. Returns true when the folder is gone,
  /// false when there is no usable shell (caller falls back to SFTP).
  /// Throws when the shell works but the delete itself failed.
  Future<bool> _deleteViaShell(ConnectionModel connection, String path) async {
    final ssh = SshService(connection);
    try {
      final result = await ssh
          .run('rm -rf -- ${shellQuote(path)}')
          .timeout(const Duration(minutes: 5));
      if (result.success) return true;
      final msg = result.message.toLowerCase();
      // A real refusal from rm: report it (SFTP would fail the same way).
      if (msg.contains('permission denied') ||
          msg.contains('operation not permitted') ||
          msg.contains('read-only')) {
        throw Exception(_friendlyReason(result.message));
      }
      // Anything else (no rm, "account not available", restricted shell):
      // fall back to deleting over SFTP.
      return false;
    } on TimeoutException {
      throw Exception('The server took too long to delete the folder');
    } catch (e) {
      final msg = e.toString();
      // No shell access (SFTP-only account, exec refused, connect failed):
      // fall back to deleting over SFTP.
      if (msg.startsWith('Exception: ') && !msg.contains('SSH')) rethrow;
      debugPrint('rm -rf over SSH unavailable, using SFTP: $e');
      return false;
    } finally {
      ssh.close();
    }
  }

  /// Human-readable reason for the last failed deleteFile/deleteDirectory.
  String deleteErrorReason() {
    final raw = _sftpService?.lastDeleteError ?? _ftpService?.lastDeleteError;
    return _friendlyReason(raw ?? 'the server refused');
  }

  static String _friendlyReason(String raw) {
    final m = raw.toLowerCase();
    if (m.contains('permission') ||
        m.contains('code 3') ||
        m.contains('not permitted') ||
        m.contains('550')) {
      return 'permission denied (your user is not allowed to delete it)';
    }
    if (m.contains('code 2') || m.contains('no such file')) {
      return 'it no longer exists';
    }
    if (m.contains('not empty') || m.contains('code 4')) {
      return 'the folder is not empty or the server refused';
    }
    if (m.contains('read-only') || m.contains('read only')) {
      return 'the disk is read-only';
    }
    return raw.replaceAll('Exception: ', '').trim();
  }

  /// Download file (unified for all protocols)
  Future<bool> downloadFile({
    required String remotePath,
    required String localPath,
    bool Function()? isCancelled,
    Function(int, int)? onProgress,
    bool resume = false,
  }) {
    return _withReconnectLong(() async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return await _ftpService!.downloadFile(
            remotePath: remotePath,
            localPath: localPath,
            onProgress: onProgress,
          );
        case ConnectionProtocol.sftp:
          return await _sftpService!.downloadFile(
            remotePath: remotePath,
            localPath: localPath,
            isCancelled: isCancelled,
            onProgress: onProgress,
            resume: resume,
          );
      }
    });
  }

  /// Copy a file on the server without transferring it through the device.
  /// Returns false when the protocol/server can't do it (FTP has no copy).
  ///
  /// Not time-limited (big files take a while); SFTPService probes the
  /// connection during the copy and fails it if the server stops answering.
  Future<bool> copyFileOnServer(String sourcePath, String destPath) {
    return _withReconnectLong(() async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return false;
        case ConnectionProtocol.sftp:
          return await _sftpService!.copyFileOnServer(sourcePath, destPath);
      }
    });
  }

  /// Upload file (unified for all protocols)
  Future<bool> uploadFile({
    required String localPath,
    required String remotePath,
    bool Function()? isCancelled,
    Function(int, int)? onProgress,
  }) {
    return _withReconnectLong(() async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return await _ftpService!.uploadFile(
            localPath: localPath,
            remotePath: remotePath,
            onProgress: onProgress,
          );
        case ConnectionProtocol.sftp:
          return await _sftpService!.uploadFile(
            localPath: localPath,
            remotePath: remotePath,
            isCancelled: isCancelled,
            onProgress: onProgress,
          );
      }
    });
  }

  /// Check if a path exists on server
  Future<bool> exists(String path) {
    return _withReconnect(() async {
      switch (_activeConnection!.protocol) {
        case ConnectionProtocol.ftp:
        case ConnectionProtocol.ftps:
          return await _ftpService!.exists(path);
        case ConnectionProtocol.sftp:
          return await _sftpService!.exists(path);
      }
    });
  }
}
