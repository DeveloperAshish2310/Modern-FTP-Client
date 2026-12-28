import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

/// Storage and notification permissions.
///
/// Downloads go to the public Download/ folder. From Android 11 (API 30) an
/// app may create files there without any permission, so the restricted
/// "All files access" permission isn't needed. Android 10 and older still
/// need the regular storage permission.
class PermissionHelper {
  static const _channel = MethodChannel('com.ftpclient/media');
  static int? _sdkInt;

  static Future<int> _androidSdk() async {
    return _sdkInt ??= await _channel.invokeMethod<int>('sdkInt') ?? 30;
  }

  /// True when saving to Download/ is allowed (asking on Android 10 and
  /// older). Shows a message if the user denies it.
  static Future<bool> requestStoragePermission(BuildContext context) async {
    if (!Platform.isAndroid) return true;
    if (await _androidSdk() >= 30) return true;

    var status = await Permission.storage.status;
    if (status.isGranted) return true;
    status = await Permission.storage.request();
    if (status.isGranted) return true;

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text(
            'Storage permission is needed to save downloads.',
          ),
          action: status.isPermanentlyDenied
              ? const SnackBarAction(
                  label: 'SETTINGS',
                  onPressed: openAppSettings,
                )
              : null,
        ),
      );
    }
    return false;
  }

  /// [path], or a numbered variant ("name (1).ext") when [path] can't be
  /// written. Without all-files access, files in Download/ left by another
  /// app (or an earlier install of this one) are read-only to us.
  static Future<String> writablePath(String path) async {
    if (await _canWrite(path)) return path;
    final dot = path.lastIndexOf('.');
    final slash = path.lastIndexOf('/');
    final hasExt = dot > slash + 1;
    final base = hasExt ? path.substring(0, dot) : path;
    final ext = hasExt ? path.substring(dot) : '';
    for (var i = 1; i < 1000; i++) {
      final candidate = '$base ($i)$ext';
      if (!await File(candidate).exists() && await _canWrite(candidate)) {
        return candidate;
      }
    }
    return path;
  }

  static Future<bool> _canWrite(String path) async {
    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      // Append mode creates the file if missing without truncating it
      final raf = await file.open(mode: FileMode.append);
      await raf.close();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// Request notification permission (Android 13+ / API 33+)
  static Future<bool> requestNotificationPermission() async {
    if (!Platform.isAndroid) return true;

    final status = await Permission.notification.status;
    if (status.isGranted) return true;

    final result = await Permission.notification.request();
    return result.isGranted;
  }
}
