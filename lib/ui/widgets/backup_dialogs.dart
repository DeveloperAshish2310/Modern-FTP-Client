/// Export / import connection backups (Settings → Backup).
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import '../../providers/connection_provider.dart';
import '../../services/backup_service.dart';

/// Ask what to export, encrypt, and let the user pick where to save it
Future<void> exportConnections(BuildContext context) async {
  if (Provider.of<ConnectionProvider>(context, listen: false)
      .connections
      .isEmpty) {
    _snack(context, 'There are no connections to export');
    return;
  }

  final options = await showDialog<(bool, String?)>(
    context: context,
    builder: (_) => const _ExportDialog(),
  );
  if (options == null || !context.mounted) return;
  final (includeSecrets, password) = options;

  final bytes = await _withProgress(
    context,
    'Preparing backup...',
    () => BackupService.export(
      includeSecrets: includeSecrets,
      password: password,
    ),
  );
  if (bytes == null || !context.mounted) return;

  final date = DateFormat('yyyy-MM-dd').format(DateTime.now());
  try {
    final path = await FilePicker.platform.saveFile(
      dialogTitle: 'Save backup',
      fileName: 'ftp-client-backup-$date.json',
      bytes: bytes,
    );
    if (path == null || !context.mounted) return;
    // Desktop returns a path without writing the bytes
    if (!kIsWeb && !(Platform.isAndroid || Platform.isIOS)) {
      await File(path).writeAsBytes(bytes);
    }
    if (!context.mounted) return;
    _snack(
      context,
      password == null
          ? 'Backup saved (not encrypted)'
          : 'Encrypted backup saved. Keep the password safe; it can\'t be '
                'recovered.',
    );
  } catch (e) {
    if (context.mounted) _snack(context, 'Couldn\'t save the backup: $e');
  }
}

/// Pick a backup, decrypt it if needed, confirm, and add its connections
Future<void> importConnections(BuildContext context) async {
  final picked = await FilePicker.platform.pickFiles(withData: true);
  final data = picked?.files.single.bytes;
  if (data == null || !context.mounted) return;

  BackupFile file;
  try {
    file = BackupService.parse(data);
  } on BackupException catch (e) {
    _snack(context, e.message);
    return;
  }

  // Ask for the password until it's right or the user gives up
  List<Map<String, dynamic>>? connections;
  String? error;
  while (connections == null) {
    String? password;
    if (file.isEncrypted) {
      password = await showDialog<String>(
        context: context,
        builder: (_) => _PasswordDialog(error: error),
      );
      if (password == null || !context.mounted) return;
    }
    try {
      connections = await _withProgress(
        context,
        'Decrypting...',
        () => BackupService.readConnections(file, password: password),
        rethrowErrors: true,
      );
    } on BackupException catch (e) {
      if (!file.isEncrypted || e.message != 'Wrong password') {
        if (context.mounted) _snack(context, e.message);
        return;
      }
      error = e.message;
    }
    if (!context.mounted) return;
  }

  final list = connections;
  final withSecrets = list.where(
    (c) => c['password'] != null || c['ssh_key'] != null,
  );
  final confirm = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Import connections?'),
      content: Text(
        '${list.length} connection${list.length == 1 ? '' : 's'} found'
        '${withSecrets.isEmpty ? ' (without passwords or keys)' : ''}.\n\n'
        'Connections you already have (same protocol, host, port and user) '
        'are skipped.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('Import'),
        ),
      ],
    ),
  );
  if (confirm != true || !context.mounted) return;

  final result = await _withProgress(
    context,
    'Importing...',
    () => BackupService.import(list),
  );
  if (result == null || !context.mounted) return;
  await Provider.of<ConnectionProvider>(
    context,
    listen: false,
  ).loadConnections();
  if (!context.mounted) return;

  final parts = ['Imported ${result.imported}'];
  if (result.triggers > 0) parts.add('${result.triggers} triggers');
  if (result.skipped > 0) parts.add('${result.skipped} skipped');
  _snack(context, parts.join(', '));
}

/// Run [task] behind a blocking progress dialog. Returns null on failure
/// (after showing the error) unless [rethrowErrors].
Future<T?> _withProgress<T>(
  BuildContext context,
  String message,
  Future<T> Function() task, {
  bool rethrowErrors = false,
}) async {
  final navigator = Navigator.of(context);
  showDialog(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 20),
            Expanded(child: Text(message)),
          ],
        ),
      ),
    ),
  );
  try {
    return await task();
  } catch (e) {
    if (rethrowErrors) rethrow;
    if (context.mounted) {
      _snack(context, e.toString().replaceAll('Exception: ', ''));
    }
    return null;
  } finally {
    navigator.pop();
  }
}

void _snack(BuildContext context, String message) {
  ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));
}

/// Returns (includeSecrets, password-or-null)
class _ExportDialog extends StatefulWidget {
  const _ExportDialog();

  @override
  State<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<_ExportDialog> {
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  bool _includeSecrets = true;
  bool _obscure = true;

  @override
  void dispose() {
    _password.dispose();
    _confirm.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    final password = _password.text.isEmpty ? null : _password.text;
    Navigator.pop(context, (_includeSecrets, password));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Export connections'),
      content: Form(
        key: _formKey,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _includeSecrets,
                onChanged: (v) => setState(() => _includeSecrets = v),
                title: const Text('Include passwords & SSH keys'),
                subtitle: const Text('Needed to connect after importing'),
              ),
              const SizedBox(height: 8),
              TextFormField(
                controller: _password,
                obscureText: _obscure,
                decoration: InputDecoration(
                  labelText: _includeSecrets
                      ? 'Backup password'
                      : 'Backup password (optional)',
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscure ? Icons.visibility : Icons.visibility_off,
                    ),
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                ),
                validator: (v) {
                  if (_includeSecrets && (v == null || v.isEmpty)) {
                    return 'Required to protect passwords and keys';
                  }
                  if (v != null && v.isNotEmpty && v.length < 6) {
                    return 'Use at least 6 characters';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _confirm,
                obscureText: _obscure,
                decoration: const InputDecoration(
                  labelText: 'Confirm password',
                ),
                validator: (v) =>
                    v != _password.text ? 'Passwords don\'t match' : null,
              ),
              const SizedBox(height: 12),
              Text(
                'The file is encrypted with this password. It can\'t be '
                'recovered if you forget it.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        ElevatedButton(onPressed: _submit, child: const Text('Export')),
      ],
    );
  }
}

class _PasswordDialog extends StatefulWidget {
  final String? error;

  const _PasswordDialog({this.error});

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _password = TextEditingController();
  bool _obscure = true;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Encrypted backup'),
      content: TextField(
        controller: _password,
        autofocus: true,
        obscureText: _obscure,
        onSubmitted: (v) => Navigator.pop(context, v),
        decoration: InputDecoration(
          labelText: 'Backup password',
          errorText: widget.error,
          suffixIcon: IconButton(
            icon: Icon(_obscure ? Icons.visibility : Icons.visibility_off),
            onPressed: () => setState(() => _obscure = !_obscure),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.pop(context, _password.text),
          child: const Text('Unlock'),
        ),
      ],
    );
  }
}
