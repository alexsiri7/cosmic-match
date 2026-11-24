import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../core/constants.dart';
import '../core/logger.dart';
import '../screens/feedback_sheet.dart';
import 'feedback_service.dart';

Future<String> _deviceName() async {
  try {
    final plugin = DeviceInfoPlugin();
    if (Platform.isAndroid) {
      return (await plugin.androidInfo).model;
    } else if (Platform.isIOS) {
      return (await plugin.iosInfo).model;
    }
  } catch (e, stack) {
    gameLogger.w('_deviceName: DeviceInfoPlugin failed, using fallback',
        error: e, stackTrace: stack);
  }
  return Platform.operatingSystem;
}

/// Captures a screenshot and opens the feedback bottom sheet.
///
/// Shared by the home/game screen feedback button (via main.dart) and the
/// HUD overlay's in-game feedback button. When the player leaves out the
/// device model, only the OS name is sent in its place and
/// `device_info_plus` is not queried.
Future<void> launchFeedback({
  required BuildContext context,
  required FeedbackService service,
  required GlobalKey screenshotKey,
  @visibleForTesting Future<String> Function() deviceName = _deviceName,
}) async {
  // Capture screenshot from RepaintBoundary
  Uint8List? screenshotBytes;
  try {
    final boundary = screenshotKey.currentContext?.findRenderObject()
        as RenderRepaintBoundary?;
    if (boundary != null) {
      final image = await boundary.toImage(pixelRatio: 2.0);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (byteData != null) {
        screenshotBytes = byteData.buffer.asUint8List();
      }
    }
  } catch (e, stack) {
    gameLogger.w('launchFeedback: screenshot capture failed',
        error: e, stackTrace: stack);
  }

  // Fall back to 1×1 transparent PNG so FeedbackSheet still opens.
  screenshotBytes ??= kTransparentPng;

  if (!context.mounted) return;

  showFeedbackSheet(
    context,
    screenshotBytes: screenshotBytes,
    checkCooldown: service.remainingCooldownSeconds,
    onSubmit: ({
      required String type,
      required String message,
      required String screenshotB64,
      required bool includeDevice,
    }) async {
      final packageInfo = await PackageInfo.fromPlatform();
      return service.submit(
        type: type,
        message: message,
        screenshotB64: screenshotB64,
        appVersion: '${packageInfo.version}+${packageInfo.buildNumber}',
        os: Platform.operatingSystem,
        device: includeDevice ? await deviceName() : Platform.operatingSystem,
      );
    },
  );
}
