import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:ftp_client/services/backup_service.dart';

void main() {
  final connections = [
    {
      'name': 'Home',
      'host': '192.168.1.101',
      'port': 2310,
      'username': 'ashish',
      'protocol': 'sftp',
      'password': 'p@ss w0rd ✓',
      'ssh_key': '-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n',
      'triggers': [
        {'name': 'Disk', 'command': 'df -h /', 'confirm': false},
      ],
    },
  ];

  test('encrypted backup round-trips with the right password', () async {
    final bytes = await BackupService.encode(connections, password: 'secret');
    // Secrets must not appear in the file
    final text = utf8.decode(bytes);
    expect(text.contains('p@ss'), isFalse);
    expect(text.contains('OPENSSH'), isFalse);

    final file = BackupService.parse(bytes);
    expect(file.isEncrypted, isTrue);
    final restored =
        await BackupService.readConnections(file, password: 'secret');
    expect(restored, connections);
  });

  test('wrong password is rejected', () async {
    final bytes = await BackupService.encode(connections, password: 'secret');
    final file = BackupService.parse(bytes);
    expect(
      () => BackupService.readConnections(file, password: 'nope'),
      throwsA(isA<BackupException>().having((e) => e.message, 'message', 'Wrong password')),
    );
  });

  test('tampered data is rejected', () async {
    final bytes = await BackupService.encode(connections, password: 'secret');
    final env = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final data = base64Decode(env['data'] as String);
    data[0] ^= 1;
    env['data'] = base64Encode(data);
    final file = BackupService.parse(utf8.encode(jsonEncode(env)));
    expect(
      () => BackupService.readConnections(file, password: 'secret'),
      throwsA(isA<BackupException>()),
    );
  });

  test('plain backup round-trips without a password', () async {
    final bytes = await BackupService.encode(connections);
    final file = BackupService.parse(bytes);
    expect(file.isEncrypted, isFalse);
    expect(await BackupService.readConnections(file), connections);
  });

  test('non-backup files are rejected', () {
    expect(() => BackupService.parse(utf8.encode('hello')), throwsA(isA<BackupException>()));
    expect(
      () => BackupService.parse(utf8.encode('{"app":"other"}')),
      throwsA(isA<BackupException>()),
    );
  });
}
