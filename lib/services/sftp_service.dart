/// SFTP Service - SSH File Transfer Protocol implementation.
///
/// Uses dartssh2 library for SSH connections and SFTP operations.
/// Download uses pipelined downloadToRandomAccess() with a stall watchdog.
/// Upload uses sequential writeBytes() with 256KB chunks for throughput.
import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:dartssh2/dartssh2.dart';
import '../models/connection_model.dart';
import '../models/file_item_model.dart';
import 'native_sftp.dart';
import 'ssh_service.dart';

/// SFTP service implementation using dartssh2 library
class SFTPService {
  static const Duration _stallTimeout = Duration(seconds: 60);

  SSHClient? _sshClient;
  SftpClient? _sftpClient;
  ConnectionModel? _connection;
  bool _isConnected = false;

  /// Upper bound for opening the SFTP subsystem channel after auth.
  static const Duration _sftpOpenTimeout = Duration(seconds: 20);

  /// How often a server-side copy probes the connection, and how long
  /// each probe may take before the link is considered dead.
  static const Duration _copyProbeInterval = Duration(seconds: 20);
  static const Duration _copyProbeTimeout = Duration(seconds: 15);

  /// True only while the SSH transport is really open. The flag alone is
  /// not enough: it was set at connect time and never cleared when the
  /// socket died (phone sleep, network switch), so callers kept issuing
  /// requests on a dead client that never answered.
  /// Why the last delete failed (raw error text), for user messages.
  String? lastDeleteError;

  bool get isConnected {
    final client = _sshClient;
    return _isConnected &&
        client != null &&
        !client.isClosed &&
        _sftpClient != null;
  }

  ConnectionModel? get connection => _connection;

  /// Connect to SFTP server (auth + handshake retry via [openSshClient])
  Future<bool> connect(ConnectionModel connection) async {
    try {
      _connection = connection;
      final client = await openSshClient(connection);
      _sshClient = client;
      // Flip to disconnected as soon as the transport closes (server
      // hang-up, socket error, keep-alive failure) so the next operation
      // reconnects instead of waiting on a dead channel.
      client.done.then(
        (_) => _onTransportClosed(client),
        onError: (Object e) => _onTransportClosed(client, e),
      );
      _sftpClient = await client.sftp().timeout(
        _sftpOpenTimeout,
        onTimeout: () => throw TimeoutException(
          'Opening SFTP subsystem timed out',
          _sftpOpenTimeout,
        ),
      );
      _isConnected = true;
      return true;
    } catch (e) {
      debugPrint('SFTP Connection Error: $e');
      _sshClient?.close();
      _sshClient = null;
      _sftpClient = null;
      _isConnected = false;
      return false;
    }
  }

  void _onTransportClosed(SSHClient client, [Object? error]) {
    // Ignore a stale client replaced by a reconnect
    if (!identical(client, _sshClient)) return;
    debugPrint('[SFTP] Connection closed${error != null ? ': $error' : ''}');
    _isConnected = false;
  }

  /// Cheap round trip (SSH_FXP_REALPATH ".") proving the server still
  /// answers. Returns false on any error or after [timeout]; never throws.
  Future<bool> ping({Duration timeout = const Duration(seconds: 5)}) async {
    final sftp = _sftpClient;
    if (!isConnected || sftp == null) return false;
    try {
      await sftp.absolute('.').timeout(timeout);
      return true;
    } catch (e) {
      debugPrint('[SFTP] Health check failed: $e');
      return false;
    }
  }

  /// JSch rejected the credentials that dartssh2 accepted
  static bool _isNativeAuthFailure(Object e) =>
      e.toString().contains('Auth fail') ||
      e.toString().contains('invalid privatekey');

  /// Disconnect from SFTP server
  Future<void> disconnect() async {
    try {
      _sftpClient?.close();
      _sshClient?.close();
    } catch (e) {
      debugPrint('SFTP Disconnect Error: $e');
    } finally {
      _isConnected = false;
      _sftpClient = null;
      _sshClient = null;
      _connection = null;
    }
  }

  /// List directory contents
  Future<List<FileItemModel>> listDirectory(String path) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    try {
      final items = await _sftpClient!.listdir(path);

      List<FileItemModel> fileItems = [];

      for (var item in items) {
        // Skip . and .. directories
        if (item.filename == '.' || item.filename == '..') continue;

        final isDir = item.attr.isDirectory;

        fileItems.add(
          FileItemModel(
            name: item.filename,
            path: '$path/${item.filename}',
            size: item.attr.size ?? 0,
            isDirectory: isDir,
            modifiedDate: item.attr.modifyTime != null
                ? DateTime.fromMillisecondsSinceEpoch(
                    item.attr.modifyTime! * 1000,
                  )
                : null,
            permissions: null, // permissions not available in SftpFileAttrs
          ),
        );
      }

      return fileItems;
    } catch (e) {
      debugPrint('SFTP List Directory Error: $e');
      throw Exception('Failed to list directory: $e');
    }
  }

  /// Create directory
  Future<bool> createDirectory(String path, String name) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    try {
      final fullPath = '$path/$name';
      await _sftpClient!.mkdir(fullPath);
      return true;
    } catch (e) {
      debugPrint('SFTP Create Directory Error: $e');
      if (!isConnected) rethrow;
      return false;
    }
  }

  /// Create an empty file on the server
  Future<bool> createFile(String path, String name) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    try {
      final fullPath = '$path/$name';
      final file = await _sftpClient!.open(
        fullPath,
        mode:
            SftpFileOpenMode.write |
            SftpFileOpenMode.create |
            SftpFileOpenMode.truncate,
      );
      await file.close();
      return true;
    } catch (e) {
      debugPrint('SFTP Create File Error: $e');
      if (!isConnected) rethrow;
      return false;
    }
  }

  /// Rename file/folder
  Future<bool> rename(String oldPath, String newPath) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    try {
      await _sftpClient!.rename(oldPath, newPath);
      return true;
    } catch (e) {
      debugPrint('SFTP Rename Error: $e');
      if (!isConnected) rethrow;
      return false;
    }
  }

  /// Delete file
  Future<bool> deleteFile(String path) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    try {
      await _sftpClient!.remove(path);
      return true;
    } catch (e) {
      debugPrint('SFTP Delete File Error: $e');
      lastDeleteError = e.toString();
      if (!isConnected) rethrow;
      return false;
    }
  }

  /// Delete directory
  Future<bool> deleteDirectory(String path) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    try {
      await _sftpClient!.rmdir(path);
      return true;
    } catch (e) {
      debugPrint('SFTP Delete Directory Error: $e');
      lastDeleteError = e.toString();
      if (!isConnected) rethrow;
      return false;
    }
  }

  /// Download file with pipelined random-access reads.
  ///
  /// Chunks are written at their own offset, so out-of-order replies and
  /// short reads are handled. A watchdog aborts the transfer if no data
  /// arrives for [_stallTimeout] instead of hanging forever.
  Future<bool> downloadFile({
    required String remotePath,
    required String localPath,
    Function(int, int)? onProgress,
    bool Function()? isCancelled,
    bool resume = false,
  }) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    // On Android stream natively: dartssh2 buffers on the Dart heap and
    // runs out of memory on large files.
    if (NativeSftp.isSupported) {
      try {
        final bytes = await NativeSftp.download(
          connection: _connection!,
          remotePath: remotePath,
          localPath: localPath,
          onProgress: onProgress,
          isCancelled: isCancelled,
          resume: resume,
        );
        debugPrint('[SFTP] Native download complete: $bytes bytes');
        return true;
      } catch (e) {
        // This dartssh2 connection is already authenticated, so a native
        // auth failure (e.g. an unsupported key type) shouldn't block us
        if (!_isNativeAuthFailure(e)) rethrow;
        debugPrint('[SFTP] Native auth failed, using dartssh2: $e');
      }
    }

    final localFile = File(localPath);

    // Ensure parent directory exists
    final parentDir = localFile.parent;
    if (!await parentDir.exists()) {
      await parentDir.create(recursive: true);
    }

    // Get file size first
    final stat = await _sftpClient!.stat(remotePath);
    final fileSize = stat.size ?? 0;
    debugPrint('[SFTP] Download: $remotePath ($fileSize bytes)');

    if (fileSize == 0) {
      await localFile.writeAsBytes(const []);
      return true;
    }

    final remoteFile = await _sftpClient!.open(
      remotePath,
      mode: SftpFileOpenMode.read,
    );
    final raf = await localFile.open(mode: FileMode.write);

    int received = 0;
    DateTime lastData = DateTime.now();
    DateTime lastProgress = DateTime.fromMillisecondsSinceEpoch(0);
    final abort = Completer<void>();

    // Watchdog: cancellation and stall detection
    final watchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      if (abort.isCompleted) return;
      if (isCancelled != null && isCancelled()) {
        abort.completeError(Exception('Cancelled'));
      } else if (DateTime.now().difference(lastData) > _stallTimeout) {
        abort.completeError(
          Exception(
            'Transfer stalled: no data for ${_stallTimeout.inSeconds}s '
            'at ${(received * 100 / fileSize).toStringAsFixed(0)}%',
          ),
        );
      }
    });

    try {
      final download = remoteFile.downloadToRandomAccess(
        raf,
        length: fileSize,
        onProgress: (bytesRead) {
          received = bytesRead;
          final now = DateTime.now();
          lastData = now;
          if (onProgress != null &&
              now.difference(lastProgress).inMilliseconds >= 200) {
            lastProgress = now;
            onProgress(bytesRead, fileSize);
          }
        },
      );
      // Abandoned reads must not surface as unhandled errors after abort
      download.ignore();
      await Future.any([download, abort.future]);

      onProgress?.call(fileSize, fileSize);
      debugPrint('[SFTP] Download complete: $received bytes');
      return true;
    } catch (e) {
      debugPrint('[SFTP] Download error: $e');
      rethrow;
    } finally {
      watchdog.cancel();
      if (!abort.isCompleted) abort.complete();
      try {
        await remoteFile.close();
      } catch (_) {}
      try {
        await raf.close();
      } catch (_) {}
    }
  }

  /// Copy a file on the server with `cp` over SSH, so no data passes
  /// through the device. Returns false if the server refuses command
  /// execution (e.g. SFTP-only accounts) so the caller can fall back.
  ///
  /// No overall timeout (copying a big file can take minutes); instead a
  /// watchdog probes the connection every [_copyProbeInterval] and aborts
  /// with a "Connection lost" error if the server stops answering, so a
  /// dead link never leaves the caller waiting forever.
  Future<bool> copyFileOnServer(String sourcePath, String destPath) async {
    final client = _sshClient;
    final sftp = _sftpClient;
    if (!isConnected || client == null || sftp == null) {
      throw Exception('Not connected to SFTP server');
    }

    final lost = Completer<void>();
    var probing = false;
    final watchdog = Timer.periodic(_copyProbeInterval, (_) async {
      if (probing || lost.isCompleted) return;
      probing = true;
      final alive = !client.isClosed &&
          await sftp
              .absolute('.')
              .timeout(_copyProbeTimeout)
              .then((_) => true, onError: (_) => false);
      probing = false;
      if (!alive && !lost.isCompleted) {
        lost.completeError(
          const SocketException('Connection lost during server copy'),
        );
      }
    });
    // Also fail fast when the transport closes outright
    client.done.then(
      (_) {
        if (!lost.isCompleted) {
          lost.completeError(const SocketException('Connection closed'));
        }
      },
      onError: (_) {
        if (!lost.isCompleted) {
          lost.completeError(const SocketException('Connection closed'));
        }
      },
    );

    Future<T> guarded<T>(Future<T> f) {
      f.ignore();
      return Future.any([f, lost.future.then<T>((_) => throw StateError(''))]);
    }

    try {
      final session = await guarded(
        client.execute(
          'cp -- ${_shellQuote(sourcePath)} ${_shellQuote(destPath)}',
        ),
      );
      final stderr = StringBuffer();
      session.stdout.drain<void>();
      session.stderr.listen((d) => stderr.write(String.fromCharCodes(d)));
      await guarded(session.done);

      if (session.exitCode == 0) return true;
      if (session.exitCode == null) {
        // Server sent no exit status; verify by comparing sizes
        final src = await guarded(sftp.stat(sourcePath));
        final dst = await guarded(sftp.stat(destPath));
        return src.size != null && src.size == dst.size;
      }
      debugPrint('[SFTP] Server copy failed (${session.exitCode}): $stderr');
      return false;
    } catch (e) {
      // A dead connection must reach ConnectionManager so it reconnects;
      // anything else (exec refused, cp missing) means "can't copy here".
      if (lost.isCompleted || !isConnected) {
        debugPrint('[SFTP] Server copy aborted, connection lost: $e');
        rethrow;
      }
      debugPrint('[SFTP] Server copy unavailable: $e');
      return false;
    } finally {
      watchdog.cancel();
      if (!lost.isCompleted) lost.complete();
    }
  }

  static String _shellQuote(String s) => "'${s.replaceAll("'", "'\\''")}'";

  /// Upload file
  Future<bool> uploadFile({
    required String localPath,
    required String remotePath,
    Function(int, int)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    // On Android stream natively (see downloadFile)
    if (NativeSftp.isSupported) {
      try {
        final bytes = await NativeSftp.upload(
          connection: _connection!,
          localPath: localPath,
          remotePath: remotePath,
          onProgress: onProgress,
          isCancelled: isCancelled,
        );
        debugPrint('[SFTP] Native upload complete: $bytes bytes');
        return true;
      } catch (e) {
        if (!_isNativeAuthFailure(e)) rethrow;
        debugPrint('[SFTP] Native auth failed, using dartssh2: $e');
      }
    }

    try {
      final localFile = File(localPath);

      if (!await localFile.exists()) {
        throw Exception('Local file does not exist');
      }

      final fileSize = await localFile.length();
      print('[SFTP] Upload: $remotePath ($fileSize bytes)');

      final remoteFile = await _sftpClient!.open(
        remotePath,
        mode:
            SftpFileOpenMode.create |
            SftpFileOpenMode.write |
            SftpFileOpenMode.truncate,
      );

      int uploaded = 0;
      final raf = await localFile.open();

      try {
        // Use 256KB chunks — writeBytes internally pipelines 16 x 16KB writes
        const chunkSize = 256 * 1024;
        while (uploaded < fileSize) {
          if (isCancelled != null && isCancelled()) {
            throw Exception('Cancelled');
          }
          final remaining = fileSize - uploaded;
          final toRead = remaining < chunkSize ? remaining : chunkSize;
          final chunk = await raf.read(toRead);
          if (chunk.isEmpty) break;

          // Single chunk write - no parallelism, most reliable
          await remoteFile.writeBytes(
            Uint8List.fromList(chunk),
            offset: uploaded,
          );
          uploaded += chunk.length;

          if (onProgress != null) {
            onProgress(uploaded, fileSize);
          }
        }
      } finally {
        await raf.close();
        await remoteFile.close();
      }

      print('[SFTP] ===== UPLOAD COMPLETE ($uploaded bytes) =====');
      return true;
    } catch (e) {
      print('[SFTP] UPLOAD ERROR: $e');
      throw Exception('Upload failed: $e');
    }
  }

  /// Get file size
  Future<int?> getFileSize(String remotePath) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    try {
      final stat = await _sftpClient!.stat(remotePath);
      return stat.size;
    } catch (e) {
      debugPrint('SFTP Get File Size Error: $e');
      if (!isConnected) rethrow;
      return null;
    }
  }

  /// Check if path exists
  Future<bool> exists(String path) async {
    if (!_isConnected || _sftpClient == null) {
      throw Exception('Not connected to SFTP server');
    }

    try {
      await _sftpClient!.stat(path);
      return true;
    } catch (e) {
      if (!isConnected) rethrow;
      return false;
    }
  }
}
