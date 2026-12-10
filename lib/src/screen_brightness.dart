import 'dart:io';

import 'package:flutter/services.dart';

/// Optional iOS-only helper that dims the screen during a long foreground
/// schedule. The native side (AppDelegate.swift) remembers the original value
/// and restores it when the app backgrounds, terminates, or on [restore].
class ScreenBrightness {
  static const MethodChannel _channel = MethodChannel('polar176hz/screen');

  /// Dims the screen to [level] (0.0 .. 1.0). No-op outside iOS.
  static Future<void> dim({double level = 0.02}) async {
    if (!Platform.isIOS) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('dim', level.clamp(0.0, 1.0));
    } on Object {
      // Brightness is cosmetic; never fail a recording because of it.
    }
  }

  /// Restores the brightness that was active before [dim].
  static Future<void> restore() async {
    if (!Platform.isIOS) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('restore');
    } on Object {
      // Ignore.
    }
  }
}
