/// Archive Extractor - unpacks a .zip that lives on the remote server into a
/// folder next to it.
///
/// SFTP: the archive is first extracted on the server itself over SSH
/// (unzip, then bsdtar, then python3), so no data crosses the network.
/// FTP/FTPS, or SFTP accounts without a usable shell: the archive is
/// downloaded, unpacked on the device in a background isolate, and the
/// entries are uploaded back one by one.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../models/connection_model.dart';
import 'connection_manager.dart';
import 'ssh_service.dart';

/// Join a remote directory and a child name without producing `//` at root
String joinRemotePath(String dir, String name) =>
    dir.endsWith('/') ? '$dir$name' : '$dir/$name';

/// Normalize a zip entry name into a safe relative path, or null when the
/// entry would escape the destination (zip-slip): absolute paths, drive
/// letters and `..` segments are rejected. Backslashes count as separators.
@visibleForTesting
String? safeRelativePath(String entryName) {
  final name = entryName.replaceAll('\\', '/');
  if (name.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(name)) {
    return null;
  }
  final parts = <String>[];
  for (final part in name.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') return null;
    parts.add(part);
  }
  return parts.isEmpty ? null : parts.join('/');
}

enum ExtractPhase { server, downloading, unpacking, uploading }

class ExtractProgress {
  final ExtractPhase phase;

  /// Bytes (downloading) or files (uploading); 0/0 when unknown
  final int done;
  final int total;

  const ExtractProgress(this.phase, [this.done = 0, this.total = 0]);
}

class ExtractResult {
  final bool success;
  final bool cancelled;

  /// True when the server unpacked the archive itself
  final bool onServer;

  /// Number of files written; null when the server tool doesn't report it
  final int? extracted;
  final int skipped;
  final int failed;
  final String? error;

  const ExtractResult({
    required this.success,
    this.cancelled = false,
    this.onServer = false,
    this.extracted,
    this.skipped = 0,
    this.failed = 0,
    this.error,
  });
}

class ArchiveExtractor {
  final ConnectionManager manager;
  final ConnectionModel connection;

  bool _cancelled = false;
  SshService? _ssh;

  ArchiveExtractor({required this.manager, required this.connection});

  bool get isCancelled => _cancelled;

  /// Stop as soon as possible. Closing the SSH client ends a running
  /// server-side command; client-side work stops between files.
  void cancel() {
    _cancelled = true;
    _ssh?.close();
  }

  /// Extract the archive at [zipPath] into the directory [destDir], which
  /// is created if needed. Existing files are replaced only if [overwrite].
  Future<ExtractResult> extract({
    required String zipPath,
    required String destDir,
    required bool overwrite,
    void Function(ExtractProgress progress)? onProgress,
  }) async {
    if (connection.protocol == ConnectionProtocol.sftp) {
      onProgress?.call(const ExtractProgress(ExtractPhase.server));
      final result = await _extractOnServer(zipPath, destDir, overwrite);
      if (result != null) return result;
      if (_cancelled) return const ExtractResult(success: false, cancelled: true);
    }
    return _extractOnDevice(zipPath, destDir, overwrite, onProgress);
  }

  // ===================== SERVER-SIDE (SFTP) =====================

  /// Inline Python fallback: extract skipping (or replacing) existing files
  /// and print the extracted and skipped counts. Members resolving outside the
  /// destination are skipped as well.
  static const _pythonScript = r'''
import os, sys, zipfile
src, dest, overwrite = sys.argv[1], os.path.realpath(sys.argv[2]), sys.argv[3] == "1"
done = skipped = 0
with zipfile.ZipFile(src) as z:
    for info in z.infolist():
        if info.is_dir():
            continue
        target = os.path.realpath(os.path.join(dest, info.filename))
        if not target.startswith(dest + os.sep) or (not overwrite and os.path.exists(target)):
            skipped += 1
            continue
        z.extract(info, dest)
        done += 1
print(done, skipped)
''';

  /// Returns null when the server can't extract (no shell access or no
  /// suitable tool), so the caller falls back to client-side extraction.
  Future<ExtractResult?> _extractOnServer(
    String zipPath,
    String destDir,
    bool overwrite,
  ) async {
    final ssh = SshService(connection);
    _ssh = ssh;
    try {
      await ssh.connect().timeout(const Duration(seconds: 20));
      if (_cancelled) return null;

      // Which extractors are installed? SFTP-only accounts (internal-sftp,
      // chroot) print nothing here and end up on the client-side path.
      final probe = await ssh.run(
        'for t in unzip bsdtar python3; do '
        'command -v "\$t" >/dev/null 2>&1 && echo "\$t"; done',
      );
      final tools = probe.stdout
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      if (tools.isEmpty) return null;

      final zip = shellQuote(zipPath);
      final dest = shellQuote(destDir);
      final mkdir = await ssh.run('mkdir -p -- $dest');
      if (_cancelled) return null;
      if (!mkdir.success) {
        return ExtractResult(success: false, error: mkdir.message);
      }

      String? lastError;
      for (final tool in tools) {
        if (_cancelled) return null;
        switch (tool) {
          case 'unzip':
            // -o replace / -n never replace. unzip already refuses to write
            // outside -d (it strips "../" and leading "/").
            final r = await ssh.run(
              'unzip ${overwrite ? '-o' : '-n'} $zip -d $dest',
            );
            if (r.commandNotFound) continue;
            // 0 = ok, 1 = finished with warnings (e.g. skipped entries)
            if (r.exitCode == 0 || r.exitCode == 1) {
              final count = RegExp(
                r'^\s*(inflating|extracting):',
                multiLine: true,
              ).allMatches(r.stdout).length;
              return ExtractResult(
                success: true,
                onServer: true,
                extracted: count,
              );
            }
            lastError = r.message;
          case 'bsdtar':
            // -k keeps existing files; bsdtar rejects ".." and absolute
            // paths unless -P is given.
            final r = await ssh.run(
              'bsdtar -x ${overwrite ? '' : '-k '}-f $zip -C $dest',
            );
            if (r.commandNotFound) continue;
            if (r.success) {
              return const ExtractResult(success: true, onServer: true);
            }
            lastError = r.message;
          case 'python3':
            final r = await ssh.run(
              'python3 -c ${shellQuote(_pythonScript)} $zip $dest '
              '${overwrite ? '1' : '0'}',
            );
            if (r.commandNotFound) continue;
            if (r.success) {
              final counts = r.stdout.trim().split(RegExp(r'\s+'));
              return ExtractResult(
                success: true,
                onServer: true,
                extracted: int.tryParse(counts.first),
                skipped: counts.length > 1 ? int.tryParse(counts[1]) ?? 0 : 0,
              );
            }
            lastError = r.message;
        }
      }

      // A tool ran and rejected the archive (corrupt, encrypted, ...):
      // downloading it to try again on the device would fail the same way.
      if (lastError != null) {
        return ExtractResult(success: false, error: lastError);
      }
      return null;
    } catch (e) {
      if (_cancelled) {
        return const ExtractResult(success: false, cancelled: true);
      }
      debugPrint('Server-side extract unavailable, using device: $e');
      return null;
    } finally {
      ssh.close();
      _ssh = null;
    }
  }

  // ===================== CLIENT-SIDE =====================

  Future<ExtractResult> _extractOnDevice(
    String zipPath,
    String destDir,
    bool overwrite,
    void Function(ExtractProgress progress)? onProgress,
  ) async {
    final tmpBase = await getTemporaryDirectory();
    final work = Directory(
      '${tmpBase.path}/extract_${DateTime.now().microsecondsSinceEpoch}',
    );
    final localZip = '${work.path}/archive.zip';
    final outDir = '${work.path}/out';

    try {
      await work.create(recursive: true);

      // 1. Download
      onProgress?.call(const ExtractProgress(ExtractPhase.downloading));
      final downloaded = await manager.downloadFile(
        remotePath: zipPath,
        localPath: localZip,
        isCancelled: () => _cancelled,
        onProgress: (done, total) => onProgress?.call(
          ExtractProgress(ExtractPhase.downloading, done, total),
        ),
      );
      if (_cancelled) {
        return const ExtractResult(success: false, cancelled: true);
      }
      if (!downloaded) {
        return const ExtractResult(
          success: false,
          error: 'Could not download the archive',
        );
      }

      // 2. Unpack in a background isolate so the UI doesn't freeze;
      // InputFileStream keeps memory flat even for very large archives.
      onProgress?.call(const ExtractProgress(ExtractPhase.unpacking));
      final plan = await _unpackInBackground(localZip, outDir);
      if (_cancelled) {
        return const ExtractResult(success: false, cancelled: true);
      }
      // The zip itself is no longer needed; free the space early
      try {
        await File(localZip).delete();
      } catch (_) {}

      // 3. Upload
      return await _uploadTree(plan, outDir, destDir, overwrite, onProgress);
    } catch (e) {
      if (_cancelled) {
        return const ExtractResult(success: false, cancelled: true);
      }
      debugPrint('Extract failed: $e');
      return ExtractResult(
        success: false,
        error: e.toString().replaceAll('Exception: ', ''),
      );
    } finally {
      try {
        if (await work.exists()) await work.delete(recursive: true);
      } catch (e) {
        debugPrint('Could not clean extract temp dir: $e');
      }
    }
  }

  Future<ExtractResult> _uploadTree(
    _UnpackPlan plan,
    String outDir,
    String destDir,
    bool overwrite,
    void Function(ExtractProgress progress)? onProgress,
  ) async {
    // Names present in each remote directory, listed at most once. Listing
    // is used instead of exists(), which costs a round trip per file.
    final listings = <String, Set<String>>{};
    Future<Set<String>> namesIn(String dir) async {
      final cached = listings[dir];
      if (cached != null) return cached;
      Set<String> names;
      try {
        names = (await manager.listDirectory(dir)).map((f) => f.name).toSet();
      } catch (_) {
        names = <String>{};
      }
      return listings[dir] = names;
    }

    final failedDirs = <String>{};
    Future<bool> ensureDir(String remoteDir) async {
      final slash = remoteDir.lastIndexOf('/');
      final parent = slash <= 0 ? '/' : remoteDir.substring(0, slash);
      final name = remoteDir.substring(slash + 1);
      if (failedDirs.contains(parent)) return false;
      if ((await namesIn(parent)).contains(name)) return true;
      // createDirectory joins with '/', so root is passed as '' to get
      // '/name' rather than '//name'. It returns false (not throw) when the
      // folder already exists or can't be made, so re-list to tell apart.
      final created = await manager.createDirectory(
        parent == '/' ? '' : parent,
        name,
      );
      if (created) {
        listings[parent]!.add(name);
        listings[remoteDir] = <String>{}; // brand new, nothing inside
        return true;
      }
      listings.remove(parent);
      return (await namesIn(parent)).contains(name);
    }

    final destOk = await ensureDir(destDir);
    if (!destOk) {
      return ExtractResult(
        success: false,
        error: 'Could not create folder $destDir',
        skipped: plan.skipped,
      );
    }

    // Parents before children
    final dirs = plan.dirs.toList()
      ..sort((a, b) => '/'.allMatches(a).length - '/'.allMatches(b).length);
    for (final rel in dirs) {
      if (_cancelled) break;
      final remote = joinRemotePath(destDir, rel);
      if (!await ensureDir(remote)) failedDirs.add(remote);
    }

    var uploaded = 0;
    var skipped = plan.skipped;
    var failed = plan.failed;
    String? lastError;
    final total = plan.files.length;

    for (var i = 0; i < total; i++) {
      if (_cancelled) break;
      final rel = plan.files[i];
      onProgress?.call(ExtractProgress(ExtractPhase.uploading, i, total));

      final remote = joinRemotePath(destDir, rel);
      final slash = remote.lastIndexOf('/');
      final parent = slash <= 0 ? '/' : remote.substring(0, slash);
      final name = remote.substring(slash + 1);
      // Local copy has the same base name as the remote target: the FTP
      // service uploads under the local file's name.
      final local = File('$outDir/$rel');

      if (failedDirs.contains(parent)) {
        failed++;
        continue;
      }

      try {
        if ((await namesIn(parent)).contains(name)) {
          if (!overwrite) {
            skipped++;
            continue;
          }
          try {
            await manager.deleteFile(remote);
          } catch (e) {
            debugPrint('Could not delete existing $remote: $e');
          }
        }
        await manager.uploadFile(
          localPath: local.path,
          remotePath: remote,
          isCancelled: () => _cancelled,
        );
        listings[parent]?.add(name);
        uploaded++;
      } catch (e) {
        if (_cancelled) {
          // Don't leave a half-written file behind
          try {
            await manager.deleteFile(remote);
          } catch (_) {}
          break;
        }
        failed++;
        lastError = e.toString().replaceAll('Exception: ', '');
        debugPrint('Extract upload failed for $rel: $e');
      } finally {
        try {
          await local.delete();
        } catch (_) {}
      }
    }

    return ExtractResult(
      // Partial success still counts; the counts tell the rest
      success: !_cancelled && (uploaded > 0 || failed == 0),
      cancelled: _cancelled,
      extracted: uploaded,
      skipped: skipped,
      failed: failed,
      error: lastError,
    );
  }
}

/// Top-level so the isolate closure captures only the two paths, never the
/// extractor (whose live connections can't be sent to another isolate).
Future<_UnpackPlan> _unpackInBackground(String zipPath, String outDir) =>
    Isolate.run(() => _unpackZip(zipPath, outDir));

/// What the isolate unpacked: relative directory and file paths
class _UnpackPlan {
  final Set<String> dirs;
  final List<String> files;
  final int skipped;
  final int failed;

  _UnpackPlan(this.dirs, this.files, this.skipped, this.failed);
}

/// Runs in a background isolate. Writes every safe entry of [zipPath] under
/// [outDir], streaming each one to disk.
_UnpackPlan _unpackZip(String zipPath, String outDir) {
  final dirs = <String>{};
  final files = <String>{}; // a set: zips may repeat an entry name
  var skipped = 0;
  var failed = 0;

  final input = InputFileStream(zipPath);
  try {
    final archive = ZipDecoder().decodeStream(input);
    for (final entry in archive) {
      final rel = safeRelativePath(entry.name);
      // Symlinks could point anywhere on the server; never recreate them
      if (rel == null || entry.isSymbolicLink) {
        skipped++;
        continue;
      }
      final parts = rel.split('/');
      for (var i = 1; i < parts.length; i++) {
        dirs.add(parts.sublist(0, i).join('/'));
      }
      if (entry.isDirectory) {
        dirs.add(rel);
        continue;
      }

      final local = File('$outDir/$rel');
      try {
        local.parent.createSync(recursive: true);
        final out = OutputFileStream(local.path);
        try {
          entry.writeContent(out);
        } finally {
          out.closeSync();
        }
        files.add(rel);
      } catch (e) {
        // e.g. encrypted entry or unsupported compression method
        failed++;
        try {
          local.deleteSync();
        } catch (_) {}
      }
    }
    archive.clearSync();
  } finally {
    input.closeSync();
  }

  // A name used both as a file and as a folder can't be created twice
  files.removeAll(dirs);
  return _UnpackPlan(dirs, files.toList(), skipped, failed);
}
