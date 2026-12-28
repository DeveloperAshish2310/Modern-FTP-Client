import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tutorial_coach_mark/tutorial_coach_mark.dart';

export 'package:tutorial_coach_mark/tutorial_coach_mark.dart'
    show ContentAlign, ShapeLightFocus;

/// First-launch guided tour of the app (spotlight walkthrough of the
/// Dashboard, similar to driver.js on the web).
///
/// Completion is stored in SharedPreferences under [prefKey]. Settings can
/// set it back to false to replay the tour the next time the Dashboard is
/// shown.
class AppTour {
  AppTour._();

  /// SharedPreferences flag: true once the tour was finished or skipped.
  static const String prefKey = 'app_tour_done';

  static Future<bool> isDone() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(prefKey) ?? false;
  }

  static Future<void> markDone() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKey, true);
  }

  static Future<void> reset() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKey, false);
  }

  // ---------------- Per-screen tours ----------------
  // Every other screen (Add connection, File browser, Server overview, ...)
  // has its own first-time tour, stored as `tour_done_<screenId>`.

  static String _screenKey(String screenId) => 'tour_done_$screenId';

  static Future<bool> isScreenDone(String screenId) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_screenKey(screenId)) ?? false;
  }

  static Future<void> markScreenDone(String screenId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_screenKey(screenId), true);
  }

  /// Replay everything: the Dashboard tour and every screen tour.
  static Future<void> resetAll() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKey, false);
    for (final k in prefs.getKeys().toList()) {
      if (k.startsWith('tour_done_')) await prefs.remove(k);
    }
  }
}

/// Shows a screen's tour the first time that screen is opened.
///
/// Call from the screen once its content is laid out (e.g. in a
/// post-frame callback after loading finished). [stepsBuilder] is called
/// when the tour starts so it can include only the widgets that exist now.
/// Use [force] for the screen's "?" help button to replay it on demand.
/// Returns true if a tour was shown.
class ScreenTour {
  ScreenTour._();

  static final Set<String> _running = {};

  static Future<bool> maybeShow({
    required BuildContext context,
    required String screenId,
    required List<AppTourStep> Function() stepsBuilder,
    bool force = false,
  }) async {
    if (_running.contains(screenId)) return false;
    _running.add(screenId);
    try {
      if (!force && await AppTour.isScreenDone(screenId)) {
        _running.remove(screenId);
        return false;
      }
      // Let the layout settle (lists, app bar actions) before measuring.
      await Future.delayed(const Duration(milliseconds: 400));
      if (!context.mounted) {
        _running.remove(screenId);
        return false;
      }
      // Don't cover a dialog or another route pushed on top.
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) {
        _running.remove(screenId);
        return false;
      }
      final tour = showAppTour(
        context: context,
        steps: stepsBuilder(),
        onClosed: () {
          _running.remove(screenId);
          AppTour.markScreenDone(screenId);
        },
      );
      if (tour == null) _running.remove(screenId);
      return tour != null;
    } catch (_) {
      _running.remove(screenId);
      return false;
    }
  }
}

/// App bar "?" button that replays the current screen's tour.
class TourHelpButton extends StatelessWidget {
  final VoidCallback onPressed;
  const TourHelpButton({super.key, required this.onPressed});

  @override
  Widget build(BuildContext context) => IconButton(
    icon: const Icon(Icons.help_outline),
    tooltip: 'How this screen works',
    onPressed: onPressed,
  );
}

/// One step of the tour. If [key] is null (or its widget is not on screen)
/// the step is shown as a centered message instead of a spotlight.
class AppTourStep {
  final GlobalKey? key;
  final String title;
  final String text;
  final IconData icon;
  final ContentAlign align;
  final ShapeLightFocus shape;

  const AppTourStep({
    this.key,
    required this.title,
    required this.text,
    required this.icon,
    this.align = ContentAlign.bottom,
    this.shape = ShapeLightFocus.RRect,
  });
}

/// Builds and shows the coach-mark overlay for the given steps.
///
/// Steps whose key has no mounted context are dropped (keyless steps are
/// kept and shown centered). [onClosed] runs exactly once, whether the user
/// finishes or skips.
TutorialCoachMark? showAppTour({
  required BuildContext context,
  required List<AppTourStep> steps,
  required VoidCallback onClosed,
}) {
  final visible = steps
      .where((s) => s.key == null || s.key!.currentContext != null)
      .toList();
  if (visible.isEmpty) return null;

  final scheme = Theme.of(context).colorScheme;
  final media = MediaQuery.of(context);
  final screen = media.size;
  // Keep cards clear of the status bar and the system navigation bar.
  final safeTop = media.padding.top + 8;
  final safeBottom = screen.height - media.padding.bottom - 8;
  final isDark = Theme.of(context).brightness == Brightness.dark;

  var closed = false;
  void close() {
    if (closed) return;
    closed = true;
    onClosed();
  }

  final targets = <TargetFocus>[];
  for (var i = 0; i < visible.length; i++) {
    final step = visible[i];
    final isLast = i == visible.length - 1;
    final centered = step.key == null;

    // Where to put the card: the side of the highlight with more room.
    // A tall highlight (e.g. a big info card) may leave no room on either
    // side; then the card sits at the bottom of the screen on top of it.
    // maxHeight keeps Next/Skip on screen; long text scrolls inside.
    const minCardSpace = 230.0;
    CustomTargetContentPosition position;
    double maxHeight;
    if (centered) {
      final top = screen.height * 0.25;
      position = CustomTargetContentPosition(top: top, left: 0);
      maxHeight = safeBottom - top;
    } else {
      final box = step.key!.currentContext!.findRenderObject() as RenderBox;
      final rect = (box.localToGlobal(Offset.zero) & box.size).inflate(8);
      final above = rect.top - safeTop;
      final below = safeBottom - rect.bottom;
      if (below >= minCardSpace && below >= above) {
        position = CustomTargetContentPosition(top: rect.bottom, left: 0);
        maxHeight = below;
      } else if (above >= minCardSpace) {
        position = CustomTargetContentPosition(
          bottom: screen.height - rect.top,
          left: 0,
        );
        maxHeight = above;
      } else {
        position = CustomTargetContentPosition(
          bottom: screen.height - safeBottom,
          left: 0,
        );
        maxHeight = screen.height * 0.45;
      }
    }
    // Minus the content padding (12 top + 12 bottom).
    maxHeight = (maxHeight - 24).clamp(160.0, screen.height * 0.7);

    Widget card(TutorialCoachMarkController controller) => _TourCard(
      step: step,
      index: i,
      total: visible.length,
      isLast: isLast,
      scheme: scheme,
      maxHeight: maxHeight,
      onNext: controller.next,
      onSkip: controller.skip,
    );

    targets.add(
      TargetFocus(
        identify: 'tour_$i',
        keyTarget: step.key,
        // Keyless step: a tiny invisible spot in the middle of the screen,
        // with the card positioned around the center.
        targetPosition: centered
            ? TargetPosition(
                const Size(1, 1),
                Offset(screen.width / 2, screen.height / 2),
              )
            : null,
        shape: centered ? ShapeLightFocus.Circle : step.shape,
        radius: 12,
        paddingFocus: centered ? 0 : 8,
        enableTargetTab: false,
        enableOverlayTab: false,
        contents: [
          TargetContent(
            align: ContentAlign.custom,
            customPosition: position,
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            builder: (context, controller) => card(controller),
          ),
        ],
      ),
    );
  }

  final tour = TutorialCoachMark(
    targets: targets,
    colorShadow: isDark ? Colors.black : const Color(0xFF101418),
    opacityShadow: isDark ? 0.85 : 0.75,
    hideSkip: true, // Skip lives inside each card
    pulseEnable: false,
    paddingFocus: 8,
    onFinish: close,
    onSkip: () {
      close();
      return true;
    },
  );
  tour.show(context: context);
  return tour;
}

class _TourCard extends StatelessWidget {
  final AppTourStep step;
  final int index;
  final int total;
  final bool isLast;
  final ColorScheme scheme;
  final double maxHeight;
  final VoidCallback onNext;
  final VoidCallback onSkip;

  const _TourCard({
    required this.step,
    required this.index,
    required this.total,
    required this.isLast,
    required this.scheme,
    required this.maxHeight,
    required this.onNext,
    required this.onSkip,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    // heightFactor 1: size to the card, don't stretch to the free space.
    return Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 420, maxHeight: maxHeight),
        child: Material(
          color: scheme.surface,
          elevation: 8,
          borderRadius: BorderRadius.circular(16),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 12, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: 18,
                      backgroundColor: scheme.primaryContainer,
                      child: Icon(
                        step.icon,
                        size: 20,
                        color: scheme.onPrimaryContainer,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        step.title,
                        style: textTheme.titleMedium?.copyWith(
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      '${index + 1}/$total',
                      style: textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                ),
                const SizedBox(height: 10),
                // Long text scrolls so the buttons below always stay visible.
                Flexible(
                  child: SingleChildScrollView(
                    child: Text(
                      step.text,
                      style: textTheme.bodyMedium?.copyWith(
                        color: scheme.onSurface,
                        height: 1.35,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    if (!isLast)
                      TextButton(
                        onPressed: onSkip,
                        style: TextButton.styleFrom(
                          foregroundColor: scheme.onSurfaceVariant,
                        ),
                        child: const Text('Skip'),
                      ),
                    const Spacer(),
                    FilledButton(
                      onPressed: onNext,
                      style: FilledButton.styleFrom(
                        backgroundColor: scheme.primary,
                        foregroundColor: scheme.onPrimary,
                      ),
                      child: Text(isLast ? 'Done' : 'Next'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
