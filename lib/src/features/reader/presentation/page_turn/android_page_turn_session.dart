import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../reader_webview.dart';

class AndroidPageTurnSession {
  late final AnimationController _animController;
  late Animation<Offset> _slideAnimation;
  ui.Image? _screenshotData;
  bool _isAnimating = false;
  bool _isForwardAnimation = true;
  int _pageTurnToken = 0;

  // ── Interactive mode state ────────────────────────────────────────────
  bool _isInteractive = false;
  int _interactiveToken = 0;

  /// Page-turn animation speed multiplier (0.5 = slow, 1.0 = normal, 1.5 = fast).
  double _speed = 1.0;

  /// Lerp factor for drag smoothing (0 = no smoothing, 1 = instant).
  static const double _dragSmoothing = 0.35;

  AndroidPageTurnSession({
    required TickerProvider vsync,
    required Duration duration,
  }) : _baseDuration = duration {
    _animController = AnimationController(vsync: vsync, duration: duration);
    _slideAnimation = Tween<Offset>(
      begin: Offset.zero,
      end: Offset.zero,
    ).animate(_animController);
  }

  final Duration _baseDuration;

  void dispose() {
    _screenshotData?.dispose();
    _animController.dispose();
  }

  void _setupTween(bool isNext, bool isVertical) {
    Tween<Offset> tween;
    if (isNext) {
      tween = Tween<Offset>(
        begin: Offset.zero,
        end: Offset(isVertical ? 1.0 : -1.0, 0.0),
      );
    } else {
      tween = Tween<Offset>(
        begin: Offset(isVertical ? 1.0 : -1.0, 0.0),
        end: Offset.zero,
      );
    }
    _slideAnimation = CurvedAnimation(
      parent: _animController,
      curve: Curves.easeOut,
    ).drive(tween);
  }

  /// Sets up a linear (non-curved) tween for interactive mode so that
  /// [updateProgress] positions the screenshot exactly at the finger offset.
  ///
  /// The screenshot ALWAYS slides AWAY from its origin to reveal the (already
  /// swapped) WebView content underneath:
  ///   forward  → slides LEFT  (Offset.zero → Offset(-1, 0))
  ///   backward → slides RIGHT (Offset.zero → Offset( 1, 0))
  void _setupLinearTween(bool isNext, bool isVertical) {
    final Offset end;
    if (isNext) {
      end = Offset(isVertical ? 1.0 : -1.0, 0.0);
    } else {
      end = Offset(isVertical ? -1.0 : 1.0, 0.0);
    }
    _slideAnimation = _animController.drive(
      Tween<Offset>(begin: Offset.zero, end: end),
    );
  }

  Future<ui.Image?> _takeScreenshot(
    ReaderWebViewController webViewController,
  ) async {
    ui.Image? screenshot;
    try {
      screenshot = await webViewController.takeScreenshot();
    } catch (e) {
      debugPrint('Error taking screenshot: $e');
      screenshot = null;
    }
    return screenshot;
  }

  // ══════════════════════════════════════════════════════════════════════
  // Non-interactive page turn (click / flick)
  // ══════════════════════════════════════════════════════════════════════

  Future<void> perform({
    required ReaderWebViewController webViewController,
    required bool needAnimation,
    required bool isNext,
    required bool isVertical,
    required Future<void> Function(bool) onPerformPageTurn,
    required void Function(VoidCallback) setState,
    required bool Function() isMounted,
  }) async {
    if (!needAnimation) {
      await onPerformPageTurn(isNext);
      return;
    }

    final int turnToken = ++_pageTurnToken;

    final screenshot = await _takeScreenshot(webViewController);

    // If screenshot fails, just perform the page turn without animation
    if (screenshot == null) {
      _screenshotData?.dispose();
      _screenshotData = null;
      _animController.reset();
      await onPerformPageTurn(isNext);
      return;
    }

    // If the widget has been unmounted or a new page turn has started, dispose the screenshot and exit
    if (!isMounted() || turnToken != _pageTurnToken) {
      screenshot.dispose();
      return;
    }

    setState(() {
      _isForwardAnimation = isNext;
      _screenshotData?.dispose();
      _screenshotData = screenshot;
      _isAnimating = true;

      _setupTween(isNext, isVertical);
      _animController.reset();
    });

    // Perform the page turn in parallel with the animation
    await onPerformPageTurn(isNext);

    // Start the animation
    if (!isMounted() || turnToken != _pageTurnToken) {
      return;
    }

    _animController.duration = Duration(
      milliseconds: (_baseDuration.inMilliseconds / _speed).round(),
    );

    try {
      await _animController.forward();
    } finally {
      if (turnToken == _pageTurnToken) {
        final finishedScreenshot = _screenshotData;
        if (isMounted()) {
          setState(() {
            _screenshotData = null;
            _isAnimating = false;
          });
        } else {
          _screenshotData = null;
          _isAnimating = false;
        }
        finishedScreenshot?.dispose();

        _animController.reset();
        _isAnimating = false;
      }
    }
  }

  // ══════════════════════════════════════════════════════════════════════
  // Interactive page turn (finger-following drag)
  // ══════════════════════════════════════════════════════════════════════

  /// Called when the drag direction locks.
  ///
  /// Takes a screenshot of the current page, then IMMEDIATELY swaps the
  /// WebView to the target page via [onPerformPageTurn].  The old-page
  /// screenshot is overlaid on top so the user continues to see the current
  /// page while dragging; the (now swapped) WebView content is revealed
  /// underneath as the screenshot slides away.
  Future<void> beginInteractiveTurn({
    required bool isNext,
    required bool isVertical,
    required ReaderWebViewController webViewController,
    required void Function(VoidCallback) setState,
    required Future<void> Function(bool) onPerformPageTurn,
  }) async {
    final int token = ++_pageTurnToken;
    _interactiveToken = token;

    final screenshot = await _takeScreenshot(webViewController);

    if (screenshot == null || token != _interactiveToken) {
      screenshot?.dispose();
      return;
    }

    // Build the screenshot overlay FIRST so the WebView is covered
    // before we swap content — same order as the non-interactive
    // path, which avoids a visible flash of the new page.
    setState(() {
      _isForwardAnimation = isNext;
      _screenshotData?.dispose();
      _screenshotData = screenshot;
      _isInteractive = true;
      _isAnimating = true;

      _setupLinearTween(isNext, isVertical);
      _animController.reset();
      _animController.value = 0.0;
    });

    // Now swap the WebView content underneath the screenshot.
    await onPerformPageTurn(isNext);

    if (token != _interactiveToken) {
      _isInteractive = false;
      screenshot.dispose();
      return;
    }
  }

  /// Drives the screenshot position directly from the drag fraction.
  ///
  /// [fraction] should be in [0.0, 1.0] where 0.0 is the original position
  /// and 1.0 is the fully-offset position (one screen-width away).
  void updateProgress(double fraction) {
    if (!_isInteractive) return;
    final clamped = fraction.clamp(0.0, 1.0);
    // Exponential smoothing: move toward target each update.
    // This eliminates stutter from discrete gesture events.
    _animController.value = ui.lerpDouble(
      _animController.value,
      clamped,
      _dragSmoothing,
    )!;
  }

  /// Called on [GestureDetector.onHorizontalDragEnd].
  ///
  /// The WebView was already swapped to the target page at
  /// [beginInteractiveTurn] time.
  ///
  /// If [commit] is true the screenshot animates to the fully-offset
  /// position, revealing the already-swapped content underneath.
  ///
  /// If [commit] is false the screenshot animates back to origin and then
  /// [onPerformPageTurn] is called with the OPPOSITE direction to revert
  /// the WebView to its original page.
  ///
  /// Returns `true` if the page turn was committed.
  Future<bool> endInteractiveTurn({
    required bool commit,
    required void Function(VoidCallback) setState,
    required bool Function() isMounted,
    required Future<void> Function(bool) onPerformPageTurn,
  }) async {
    if (!_isInteractive) return false;

    final int token = _interactiveToken;
    final double currentProgress = _animController.value;

    if (commit) {
      // Animate from current position to fully committed (1.0).
      // Use the same base duration as click-triggered turns so the speed
      // slider produces consistent results across both interaction modes.
      final double remaining = 1.0 - currentProgress;
      final Duration duration = Duration(
        milliseconds: (remaining * _baseDuration.inMilliseconds / _speed)
            .round()
            .clamp(30, 500),
      );

      _animController.duration = duration;
      try {
        await _animController.animateTo(1.0, curve: Curves.easeOut);
      } catch (_) {}
    } else {
      // Animate back to origin with a spring-back feel: start slow
      // (continuing naturally from the stopped finger), speed up,
      // then decelerate to a stop.
      final double remaining = currentProgress;
      final Duration duration = Duration(
        milliseconds: (remaining * _baseDuration.inMilliseconds / _speed)
            .round()
            .clamp(120, 500),
      );

      _animController.duration = duration;
      try {
        await _animController.animateTo(0.0, curve: Curves.easeInOut);
      } catch (_) {}

      if (!isMounted() || token != _interactiveToken) {
        _isInteractive = false;
        return false;
      }

      // Revert the WebView back to the original page.
      await onPerformPageTurn(!_isForwardAnimation);
    }

    if (!isMounted() || token != _interactiveToken) {
      _isInteractive = false;
      return commit;
    }

    // Clean up: hide screenshot, reveal WebView.
    final finishedScreenshot = _screenshotData;
    setState(() {
      _isInteractive = false;
      _isAnimating = false;
      _screenshotData = null;
    });
    finishedScreenshot?.dispose();
    _animController.reset();

    return commit;
  }

  /// Updates the page-turn animation speed multiplier.
  void setSpeed(double speed) {
    _speed = speed.clamp(0.5, 1.5);
  }

  /// Whether an interactive drag session is currently active.
  bool get isInteractive => _isInteractive;

  // ══════════════════════════════════════════════════════════════════════
  // Widget building
  // ══════════════════════════════════════════════════════════════════════

  Widget buildAnimatedContainer(
    BuildContext context,
    Widget child,
    Widget Function(ui.Image?) buildScreenshotContainer,
  ) {
    // ── Interactive mode ──────────────────────────────────────────────
    if (_isInteractive) {
      // The WebView was already swapped to the target page at
      // beginInteractiveTurn time.  Show it as the bottom layer with
      // the old-page screenshot sliding on top.  As the screenshot
      // moves away the correct target page is revealed underneath.
      return Stack(
        children: [
          // WebView (already showing target page).
          Positioned.fill(child: child),

          // Old-page screenshot that follows the finger.
          Positioned.fill(
            child: SlideTransition(
              position: _slideAnimation,
              child: buildScreenshotContainer(_screenshotData),
            ),
          ),
        ],
      );
    }

    // ── Non-interactive (original) mode ───────────────────────────────
    return Stack(
      children: [
        // Backward animation: show the current page as the background
        if (_isAnimating && !_isForwardAnimation)
          Positioned.fill(child: buildScreenshotContainer(_screenshotData)),
        // Webview page: slide it in from the left for backward animation, or keep it static for forward animation
        Positioned.fill(
          child: SlideTransition(
            position: _isAnimating && !_isForwardAnimation
                ? _slideAnimation
                : const AlwaysStoppedAnimation(Offset.zero),
            child: child,
          ),
        ),
        // Forward animation: slide the current page out to the right
        if (_isAnimating && _isForwardAnimation)
          Positioned.fill(
            child: SlideTransition(
              position: _slideAnimation,
              child: buildScreenshotContainer(_screenshotData),
            ),
          ),
      ],
    );
  }

  bool get isAnimating => _isAnimating;
}
