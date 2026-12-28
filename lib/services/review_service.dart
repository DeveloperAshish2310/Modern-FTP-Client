/// Google Play rating / review helper.
///
/// All "ask the user for a review" logic lives here so the rules are in one
/// place:
///
/// * [openStoreListing] – opens the Play Store page of this app
///   (`com.ftpclient.ftp_client`; the plugin uses the running app's own
///   package name on Android, so no store id is needed).
/// * [requestReview] – shows Google's in-app review sheet when available and
///   falls back to the store listing otherwise.
/// * [recordLaunch] + [maybePromptForReview] – the smart automatic prompt.
///
/// Automatic prompt rules (our own dialog is the gate, because Google's
/// in-app review API has a hidden quota and may silently show nothing):
///   1. Never while the first-launch app tour is not finished
///      (`app_tour_done` != true).
///   2. Only after at least [_minLaunches] launches AND at least
///      [_minDaysSinceFirstLaunch] days since the first recorded launch.
///   3. "Rate now"        → [openStoreListing]; never auto-prompt again.
///      "Later"/dismiss   → ask again no sooner than [_laterDelayDays] days
///                          AND [_laterExtraLaunches] more launches.
///      "Don't ask again" → never auto-prompt again.
///   4. At most one prompt per app session.
library;

import 'package:flutter/material.dart';
import 'package:in_app_review/in_app_review.dart';
import 'package:shared_preferences/shared_preferences.dart';

class ReviewService {
  ReviewService._();

  static const String packageName = 'com.ftpclient.ftp_client';

  // SharedPreferences keys
  static const String _kLaunchCount = 'review_launch_count';
  static const String _kFirstLaunchMs = 'review_first_launch_ms';
  static const String _kLastPromptMs = 'review_last_prompt_ms';
  static const String _kLaunchesAtLastPrompt = 'review_launches_at_last_prompt';
  static const String _kNeverAskAgain = 'review_prompted';
  static const String _kTourDone = 'app_tour_done';

  // Thresholds
  static const int _minLaunches = 3;
  static const int _minDaysSinceFirstLaunch = 0;
  static const int _laterDelayDays = 2;
  static const int _laterExtraLaunches = 3;

  static bool _promptedThisSession = false;

  static final InAppReview _inAppReview = InAppReview.instance;

  /// Opens the app's Google Play listing.
  static Future<void> openStoreListing() async {
    try {
      await _inAppReview.openStoreListing();
    } catch (e) {
      debugPrint('ReviewService.openStoreListing failed: $e');
    }
  }

  /// Shows the in-app review sheet, or opens the store listing as fallback.
  static Future<void> requestReview() async {
    try {
      if (await _inAppReview.isAvailable()) {
        await _inAppReview.requestReview();
        return;
      }
    } catch (e) {
      debugPrint('ReviewService.requestReview failed: $e');
    }
    await openStoreListing();
  }

  /// Call once per app start (after the app gate is passed).
  static Future<void> recordLaunch() async {
    final prefs = await SharedPreferences.getInstance();
    final count = (prefs.getInt(_kLaunchCount) ?? 0) + 1;
    await prefs.setInt(_kLaunchCount, count);
    if (prefs.getInt(_kFirstLaunchMs) == null) {
      await prefs.setInt(
        _kFirstLaunchMs,
        DateTime.now().millisecondsSinceEpoch,
      );
    }
  }

  /// Whether the automatic prompt should be shown now (see rules above).
  static Future<bool> shouldPrompt() async {
    if (_promptedThisSession) return false;
    final prefs = await SharedPreferences.getInstance();

    if (prefs.getBool(_kNeverAskAgain) ?? false) return false;
    if (!(prefs.getBool(_kTourDone) ?? false)) return false;

    final launches = prefs.getInt(_kLaunchCount) ?? 0;
    final firstMs = prefs.getInt(_kFirstLaunchMs);
    if (firstMs == null || launches < _minLaunches) return false;

    final now = DateTime.now().millisecondsSinceEpoch;
    const dayMs = 24 * 60 * 60 * 1000;
    if (now - firstMs < _minDaysSinceFirstLaunch * dayMs) return false;

    final lastPromptMs = prefs.getInt(_kLastPromptMs);
    if (lastPromptMs != null) {
      if (now - lastPromptMs < _laterDelayDays * dayMs) return false;
      final launchesAtLast = prefs.getInt(_kLaunchesAtLastPrompt) ?? 0;
      if (launches - launchesAtLast < _laterExtraLaunches) return false;
    }
    return true;
  }

  /// Shows the friendly "rate us" dialog if [shouldPrompt] allows it.
  static Future<void> maybePromptForReview(BuildContext context) async {
    if (!await shouldPrompt()) return;
    if (!context.mounted) return;

    _promptedThisSession = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kLastPromptMs, DateTime.now().millisecondsSinceEpoch);
    await prefs.setInt(
      _kLaunchesAtLastPrompt,
      prefs.getInt(_kLaunchCount) ?? 0,
    );
    if (!context.mounted) return;

    final choice = await showDialog<_ReviewChoice>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.star_rate_rounded, size: 40, color: Colors.amber),
        title: const Text('Enjoying Modern FTP Client?'),
        content: const Text(
          'If the app is useful to you, please take a moment to rate us on '
          'Google Play. It really helps!',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, _ReviewChoice.never),
            child: const Text("Don't ask again"),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, _ReviewChoice.later),
            child: const Text('Later'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, _ReviewChoice.rate),
            child: const Text('Rate now'),
          ),
        ],
      ),
    );

    switch (choice) {
      case _ReviewChoice.rate:
        await prefs.setBool(_kNeverAskAgain, true);
        // Open the Play Store page directly: Google's in-app sheet can
        // silently show nothing (quota, or app not installed from Play).
        await openStoreListing();
        break;
      case _ReviewChoice.never:
        await prefs.setBool(_kNeverAskAgain, true);
        break;
      case _ReviewChoice.later:
      case null:
        // Last-prompt time/launch count already stored → re-ask later.
        break;
    }
  }
}

enum _ReviewChoice { rate, later, never }
