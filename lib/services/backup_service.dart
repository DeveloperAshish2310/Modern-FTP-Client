/// Backup Service - export and import saved connections.
///
/// A backup holds every connection (with its password, SSH private key and
/// triggers when secrets are included). Files with secrets are encrypted:
/// AES-256-GCM with a key derived from the user's password by
/// PBKDF2-HMAC-SHA256. The file is JSON either way, so it's easy to inspect.
///
/// Envelope:
///   {"app": "modern-ftp-client", "format": 1, "encrypted": false,
///    "connections": [...]}
///   {"app": "modern-ftp-client", "format": 1, "encrypted": true,
///    "kdf": {"name": "pbkdf2-sha256", "iterations": N, "salt": b64},
///    "cipher": "aes-256-gcm", "nonce": b64, "data": b64}
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/export.dart';
import '../core/database/database_helper.dart';
import '../models/connection_model.dart';

class BackupException implements Exception {
  final String message;

  BackupException(this.message);

  @override
  String toString() => message;
}

/// A parsed backup file, possibly still encrypted
class BackupFile {
  final Map<String, dynamic> envelope;

  BackupFile(this.envelope);

  bool get isEncrypted => envelope['encrypted'] == true;
}

class ImportResult {
  final int imported;
  final int skipped;
  final int triggers;

  ImportResult(this.imported, this.skipped, this.triggers);
}

class BackupService {
  static const _app = 'modern-ftp-client';
  static const _format = 1;
  static const _iterations = 100000;

  static final DatabaseHelper _db = DatabaseHelper();

  /// Serialize all connections (and their triggers) into a backup file.
  /// [password] encrypts the file; it's required when [includeSecrets].
  static Future<Uint8List> export({
    required bool includeSecrets,
    String? password,
  }) async {
    if (includeSecrets && (password == null || password.isEmpty)) {
      throw BackupException('A password is required to export secrets');
    }

    final connections = await _db.getConnections();
    final triggers = await _db.getTriggers();
    final out = <Map<String, dynamic>>[];

    for (final row in connections) {
      final c = ConnectionModel.fromMap(row);
      final entry = <String, dynamic>{
        'name': c.name,
        'host': c.host,
        'port': c.port,
        'username': c.username,
        'protocol': c.protocol.name,
        'favorite': c.isFavorite,
        'remote_directory': c.remoteDirectory,
        'triggers': [
          for (final t in triggers.where((t) => t['connection_id'] == c.id))
            {
              'name': t['name'],
              'command': t['command'],
              'confirm': t['confirm'] == 1,
            },
        ],
      };
      if (includeSecrets) {
        if (c.password?.isNotEmpty == true) entry['password'] = c.password;
        final keyPath = c.sshKeyPath;
        if (keyPath != null && keyPath.isNotEmpty) {
          final keyFile = File(keyPath);
          if (await keyFile.exists()) {
            entry['ssh_key'] = await keyFile.readAsString();
            entry['ssh_key_name'] = keyFile.uri.pathSegments.last;
          }
        }
      }
      out.add(entry);
    }

    return encode(out, password: password);
  }

  /// Wrap [connections] in a backup envelope, encrypting when [password]
  /// is given
  static Future<Uint8List> encode(
    List<Map<String, dynamic>> connections, {
    String? password,
  }) async {
    final envelope = <String, dynamic>{
      'app': _app,
      'format': _format,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };

    if (password == null || password.isEmpty) {
      envelope['encrypted'] = false;
      envelope['connections'] = connections;
    } else {
      final salt = _randomBytes(16);
      final nonce = _randomBytes(12);
      final key = await compute(_deriveKey, (password, salt, _iterations));
      final plain = Uint8List.fromList(utf8.encode(jsonEncode(connections)));
      envelope.addAll({
        'encrypted': true,
        'kdf': {
          'name': 'pbkdf2-sha256',
          'iterations': _iterations,
          'salt': base64Encode(salt),
        },
        'cipher': 'aes-256-gcm',
        'nonce': base64Encode(nonce),
        'data': base64Encode(_gcm(true, key, nonce, plain)),
      });
    }

    return Uint8List.fromList(
      utf8.encode(const JsonEncoder.withIndent('  ').convert(envelope)),
    );
  }

  /// Validate that [bytes] is one of our backups
  static BackupFile parse(Uint8List bytes) {
    Object? json;
    try {
      json = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      throw BackupException('This is not a backup file (invalid JSON)');
    }
    if (json is! Map<String, dynamic> || json['app'] != _app) {
      throw BackupException('This is not an FTP Client backup file');
    }
    if ((json['format'] as int? ?? 0) > _format) {
      throw BackupException(
        'This backup was made by a newer version of the app. Update the '
        'app to import it.',
      );
    }
    return BackupFile(json);
  }

  /// Connections in [file], decrypting with [password] if needed
  static Future<List<Map<String, dynamic>>> readConnections(
    BackupFile file, {
    String? password,
  }) async {
    final env = file.envelope;
    List<dynamic> list;
    if (!file.isEncrypted) {
      list = env['connections'] as List<dynamic>? ?? [];
    } else {
      if (password == null || password.isEmpty) {
        throw BackupException('This backup is encrypted. Enter its password.');
      }
      try {
        final kdf = env['kdf'] as Map<String, dynamic>;
        final key = await compute(_deriveKey, (
          password,
          base64Decode(kdf['salt'] as String),
          kdf['iterations'] as int,
        ));
        final plain = _gcm(
          false,
          key,
          base64Decode(env['nonce'] as String),
          base64Decode(env['data'] as String),
        );
        list = jsonDecode(utf8.decode(plain)) as List<dynamic>;
      } on InvalidCipherTextException {
        throw BackupException('Wrong password');
      } catch (e) {
        if (e is BackupException) rethrow;
        throw BackupException('The backup file is damaged');
      }
    }
    return list.whereType<Map<String, dynamic>>().toList();
  }

  /// Add [connections] that don't already exist (same protocol, host, port
  /// and user). SSH keys are written to app-private storage.
  static Future<ImportResult> import(
    List<Map<String, dynamic>> connections,
  ) async {
    final existing = (await _db.getConnections())
        .map(ConnectionModel.fromMap)
        .map(_identity)
        .toSet();
    var imported = 0, skipped = 0, triggerCount = 0;

    for (final c in connections) {
      final protocol = ConnectionProtocol.values
          .where((p) => p.name == c['protocol'])
          .firstOrNull;
      final host = (c['host'] as String?)?.trim() ?? '';
      final port = c['port'] as int?;
      final username = c['username'] as String? ?? '';
      if (protocol == null || host.isEmpty || port == null) {
        skipped++;
        continue;
      }
      final id = '${protocol.name}://$username@$host:$port';
      if (!existing.add(id)) {
        skipped++;
        continue;
      }

      String? keyPath;
      final key = c['ssh_key'] as String?;
      if (key != null && key.isNotEmpty) {
        keyPath = await _writeKey(key, c['ssh_key_name'] as String? ?? 'key');
      }

      final connectionId = await _db.insertConnection({
        'name': (c['name'] as String?)?.trim().isNotEmpty == true
            ? c['name']
            : host,
        'host': host,
        'port': port,
        'username': username,
        'password': c['password'] as String?,
        'protocol': protocol.name,
        'is_favorite': c['favorite'] == true ? 1 : 0,
        'ssh_key_path': keyPath,
        'remote_directory': c['remote_directory'] as String? ?? '/',
        'created_at': DateTime.now().millisecondsSinceEpoch,
      });

      for (final t in (c['triggers'] as List<dynamic>? ?? [])
          .whereType<Map<String, dynamic>>()) {
        final name = t['name'] as String?;
        final command = t['command'] as String?;
        if (name == null || command == null) continue;
        await _db.insertTrigger({
          'connection_id': connectionId,
          'name': name,
          'command': command,
          'confirm': t['confirm'] == true ? 1 : 0,
          'created_at': DateTime.now().millisecondsSinceEpoch,
        });
        triggerCount++;
      }
      imported++;
    }
    return ImportResult(imported, skipped, triggerCount);
  }

  static String _identity(ConnectionModel c) =>
      '${c.protocol.name}://${c.username}@${c.host.trim()}:${c.port}';

  static Future<String> _writeKey(String content, String name) async {
    final dir = Directory(
      '${(await getApplicationSupportDirectory()).path}/ssh_keys',
    );
    await dir.create(recursive: true);
    // Keep only a safe file name from the backup
    final safe = name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final file = File(
      '${dir.path}/${DateTime.now().microsecondsSinceEpoch}_$safe',
    );
    await file.writeAsString(content);
    return file.path;
  }

  static Uint8List _randomBytes(int length) {
    final r = Random.secure();
    return Uint8List.fromList(List.generate(length, (_) => r.nextInt(256)));
  }

  static Uint8List _gcm(
    bool encrypt,
    Uint8List key,
    Uint8List nonce,
    Uint8List input,
  ) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        encrypt,
        AEADParameters(KeyParameter(key), 128, nonce, Uint8List(0)),
      );
    return cipher.process(input);
  }
}

/// PBKDF2-HMAC-SHA256 to a 256-bit key. Top level so it can run in an
/// isolate: 100k iterations take a moment on a phone.
Uint8List _deriveKey((String, Uint8List, int) args) {
  final (password, salt, iterations) = args;
  final kdf = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
    ..init(Pbkdf2Parameters(salt, iterations, 32));
  return kdf.process(Uint8List.fromList(utf8.encode(password)));
}
