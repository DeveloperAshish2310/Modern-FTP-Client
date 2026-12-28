import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:ftpconnect/ftpconnect.dart';
import '../models/connection_model.dart';
import '../models/file_item_model.dart';

/// FTP/FTPS service implementation using ftpconnect library
class FTPService {
  FTPConnect? _ftpConnect;
  ConnectionModel? _connection;
  bool _isConnected = false;

  /// Why the last delete failed (raw error text), for user messages.
  String? lastDeleteError;

  bool get isConnected => _isConnected;
  ConnectionModel? get connection => _connection;

  /// Errors meaning the control connection is gone (ftpconnect waits 30s
  /// for a reply, then throws "Timeout reached..."). Once seen the service
  /// is marked disconnected so ConnectionManager reconnects.
  static bool _isConnectionError(Object e) {
    final msg = e.toString();
    return e is SocketException ||
        e is TimeoutException ||
        msg.contains('Timeout reached') ||
        msg.contains('SocketException') ||
        msg.contains('Broken pipe') ||
        msg.contains('Connection reset') ||
        msg.contains('Connection closed');
  }

  /// Mark the connection dead if [e] is a connection error; returns
  /// whether it was, so callers that normally swallow errors rethrow.
  bool _markIfConnectionError(Object e) {
    if (!_isConnectionError(e)) return false;
    _isConnected = false;
    return true;
  }

  /// Cheap NOOP round trip proving the control connection still answers.
  /// Returns false on any error or after [timeout]; never throws.
  Future<bool> ping({Duration timeout = const Duration(seconds: 5)}) async {
    final ftp = _ftpConnect;
    if (!_isConnected || ftp == null) return false;
    try {
      final reply = await ftp.sendCustomCommand('NOOP').timeout(timeout);
      return reply.isSuccessCode();
    } catch (e) {
      debugPrint('FTP Health check failed: $e');
      return false;
    }
  }

  /// Connect to FTP/FTPS server
  Future<bool> connect(ConnectionModel connection) async {
    try {
      _connection = connection;

      // Create FTP connection
      _ftpConnect = FTPConnect(
        connection.host,
        user: connection.username,
        pass: connection.password ?? '',
        port: connection.port,
        timeout: 30,
        securityType: connection.protocol == ConnectionProtocol.ftps
            ? SecurityType.FTPS
            : SecurityType.FTP,
      );

      // Attempt connection
      final isConnected = await _ftpConnect!.connect();
      _isConnected = isConnected;

      // Servers default to ASCII mode, which corrupts binary files (CR/LF
      // translation) and makes some servers refuse SIZE. Force binary.
      if (isConnected) {
        await _ftpConnect!.setTransferType(TransferType.binary);
      }

      return isConnected;
    } catch (e) {
      debugPrint('FTP Connection Error: $e');
      _isConnected = false;
      return false;
    }
  }

  /// Disconnect from FTP server
  Future<void> disconnect() async {
    try {
      if (_ftpConnect != null && _isConnected) {
        // QUIT waits up to 30s for a reply on a dead link; don't let that
        // stall a reconnect
        await _ftpConnect!.disconnect().timeout(const Duration(seconds: 3));
      }
    } catch (e) {
      debugPrint('FTP Disconnect Error: $e');
    } finally {
      _isConnected = false;
      _ftpConnect = null;
      _connection = null;
    }
  }

  /// List directory contents
  Future<List<FileItemModel>> listDirectory(String path) async {
    if (!_isConnected || _ftpConnect == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      // CWD reports failure via its return value, not an exception;
      // ignoring it would silently list the previous folder instead
      if (!await _ftpConnect!.changeDirectory(path)) {
        throw Exception('Folder not found or not accessible: $path');
      }
      final dirContents = await _ftpConnect!.listDirectoryContent();

      List<FileItemModel> items = [];

      for (var item in dirContents) {
        items.add(
          FileItemModel(
            name: item.name,
            path: '$path/${item.name}',
            size: item.size ?? 0,
            isDirectory: item.type == FTPEntryType.DIR,
            modifiedDate: item.modifyTime,
            permissions: null, // permissions not available in FTPEntry
          ),
        );
      }

      return items;
    } catch (e) {
      debugPrint('FTP List Directory Error: $e');
      _markIfConnectionError(e);
      throw Exception('Failed to list directory: $e');
    }
  }

  /// Create directory
  Future<bool> createDirectory(String path, String name) async {
    if (!_isConnected || _ftpConnect == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      final fullPath = '$path/$name';
      final result = await _ftpConnect!.makeDirectory(fullPath);
      return result;
    } catch (e) {
      debugPrint('FTP Create Directory Error: $e');
      if (_markIfConnectionError(e)) rethrow;
      return false;
    }
  }

  /// Create an empty file on the server
  Future<bool> createFile(String path, String name) async {
    if (!_isConnected || _ftpConnect == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      // Create a temporary empty file and upload it
      final tempDir = await Directory.systemTemp.createTemp();
      final tempFile = File('${tempDir.path}/$name');
      await tempFile.create();

      try {
        if (!await _ftpConnect!.changeDirectory(path)) return false;
        return await _ftpConnect!.uploadFile(tempFile, sRemoteName: name);
      } finally {
        // Clean up temp file
        await tempDir.delete(recursive: true);
      }
    } catch (e) {
      debugPrint('FTP Create File Error: $e');
      if (_markIfConnectionError(e)) rethrow;
      return false;
    }
  }

  /// Rename file/folder
  Future<bool> rename(String oldPath, String newPath) async {
    if (!_isConnected || _ftpConnect == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      final result = await _ftpConnect!.rename(oldPath, newPath);
      return result;
    } catch (e) {
      debugPrint('FTP Rename Error: $e');
      if (_markIfConnectionError(e)) rethrow;
      return false;
    }
  }

  /// Delete file
  Future<bool> deleteFile(String path) async {
    if (!_isConnected || _ftpConnect == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      final result = await _ftpConnect!.deleteFile(path);
      return result;
    } catch (e) {
      debugPrint('FTP Delete File Error: $e');
      lastDeleteError = e.toString();
      if (_markIfConnectionError(e)) rethrow;
      return false;
    }
  }

  /// Delete directory
  Future<bool> deleteDirectory(String path) async {
    if (!_isConnected || _ftpConnect == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      final result = await _ftpConnect!.deleteDirectory(path);
      return result;
    } catch (e) {
      debugPrint('FTP Delete Directory Error: $e');
      lastDeleteError = e.toString();
      if (_markIfConnectionError(e)) rethrow;
      return false;
    }
  }

  /// Download file
  Future<bool> downloadFile({
    required String remotePath,
    required String localPath,
    Function(int, int)? onProgress,
  }) async {
    if (!_isConnected || _ftpConnect == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      final localFile = File(localPath);

      // Ensure parent directory exists
      final parentDir = localFile.parent;
      if (!await parentDir.exists()) {
        await parentDir.create(recursive: true);
      }

      // Extract directory and filename from remote path
      final lastSlash = remotePath.lastIndexOf('/');
      final dir = lastSlash > 0 ? remotePath.substring(0, lastSlash) : '/';
      final fileName = lastSlash >= 0
          ? remotePath.substring(lastSlash + 1)
          : remotePath;

      // Navigate to the correct directory first
      if (!await _ftpConnect!.changeDirectory(dir)) {
        throw Exception('Remote folder not found: $dir');
      }

      final result = await _ftpConnect!.downloadFile(
        fileName,
        localFile,
        onProgress: onProgress == null
            ? null
            : (_, received, total) => onProgress(received, total),
      );

      // Verify file was actually written
      if (result && await localFile.exists()) {
        final writtenSize = await localFile.length();
        debugPrint(
          'FTP Download complete: $remotePath -> $localPath ($writtenSize bytes)',
        );
        return true;
      } else {
        throw Exception('File was not saved to disk');
      }
    } catch (e) {
      debugPrint('FTP Download Error: $e');
      _markIfConnectionError(e);
      throw Exception('Download failed: $e');
    }
  }

  /// Upload file
  Future<bool> uploadFile({
    required String localPath,
    required String remotePath,
    Function(int, int)? onProgress,
  }) async {
    if (!_isConnected || _ftpConnect == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      final localFile = File(localPath);

      if (!await localFile.exists()) {
        throw Exception('Local file does not exist');
      }

      // Extract directory from remote path and navigate there
      final lastSlash = remotePath.lastIndexOf('/');
      final dir = lastSlash > 0 ? remotePath.substring(0, lastSlash) : '/';

      final fileName = remotePath.substring(lastSlash + 1);
      if (fileName.isEmpty) {
        throw Exception('Invalid remote path: $remotePath');
      }

      // CWD failure is a return value; without this check the file would
      // silently land in whatever folder was current
      if (!await _ftpConnect!.changeDirectory(dir)) {
        throw Exception('Remote folder not found: $dir');
      }

      // Store under the name from remotePath (ftpconnect would otherwise
      // use the local file's name, wrong for renamed/temp uploads)
      final result = await _ftpConnect!.uploadFile(
        localFile,
        sRemoteName: fileName,
        onProgress: onProgress == null
            ? null
            : (_, sent, total) => onProgress(sent, total),
      );
      return result;
    } catch (e) {
      debugPrint('FTP Upload Error: $e');
      _markIfConnectionError(e);
      throw Exception('Upload failed: $e');
    }
  }

  /// Get file size
  Future<int?> getFileSize(String remotePath) async {
    if (!_isConnected || _ftpConnect == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      return await _ftpConnect!.sizeFile(remotePath);
    } catch (e) {
      debugPrint('FTP Get File Size Error: $e');
      return null;
    }
  }

  /// Check if a file or directory exists at [path].
  ///
  /// ftpconnect's changeDirectory returns false instead of throwing, and
  /// sizeFile swallows every error, so neither can be used naively.
  ///  1. SIZE: reply 213 means a file exists.
  ///  2. CWD into it: success means a directory exists (working directory
  ///     restored afterwards).
  ///  3. If the server doesn't support SIZE (500/502/504), list the parent
  ///     folder and look for the name.
  Future<bool> exists(String path) async {
    final ftp = _ftpConnect;
    if (!_isConnected || ftp == null) {
      throw Exception('Not connected to FTP server');
    }

    try {
      final sizeReply = await ftp.sendCustomCommand('SIZE $path');
      if (sizeReply.code == 213) return true;
      final sizeUnsupported = const [500, 501, 502, 504].contains(
        sizeReply.code,
      );

      String? previous;
      try {
        previous = await ftp.currentDirectory();
      } catch (e) {
        if (_markIfConnectionError(e)) rethrow;
      }
      if (await ftp.changeDirectory(path)) {
        if (previous != null) await ftp.changeDirectory(previous);
        return true;
      }
      if (!sizeUnsupported) return false;

      // Fallback for servers without SIZE: look for the name in the parent
      final trimmed = path.endsWith('/') && path.length > 1
          ? path.substring(0, path.length - 1)
          : path;
      final slash = trimmed.lastIndexOf('/');
      final parent = slash > 0 ? trimmed.substring(0, slash) : '/';
      final name = trimmed.substring(slash + 1);
      if (name.isEmpty || !await ftp.changeDirectory(parent)) return false;
      try {
        final entries = await ftp.listDirectoryContent();
        return entries.any((e) => e.name == name);
      } finally {
        if (previous != null) await ftp.changeDirectory(previous);
      }
    } catch (e) {
      debugPrint('FTP Exists Error: $e');
      if (_markIfConnectionError(e)) rethrow;
      return false;
    }
  }
}
