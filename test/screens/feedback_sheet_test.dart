import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OffsetLayer;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

import 'package:cosmic_match/core/constants.dart';
import 'package:cosmic_match/game/match3_game.dart';
import 'package:cosmic_match/game/theme/cosmic_theme.dart';
import 'package:cosmic_match/main.dart';
import 'package:cosmic_match/models/feedback_result.dart';
import 'package:cosmic_match/screens/feedback_sheet.dart';
import 'package:cosmic_match/services/feedback_service.dart';
import 'package:cosmic_match/services/progress_service.dart';

void main() {
  setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);

  testWidgets(
    'tapping Send feedback on HomeScreen opens feedback bottom sheet',
    (tester) async {
      await tester.pumpWidget(ProviderScope(
        child: CosmicMatchApp(
          progressService: ProgressService(),
          feedbackService: FeedbackService(workerUrl: 'https://test'),
          gameOverride: Match3Game(progressService: null),
        ),
      ));
      await tester.pumpAndSettle();

      // Tap the Send feedback button on HomeScreen
      final feedbackButton = find.text('Send feedback');
      expect(feedbackButton, findsOneWidget);
      await tester.tap(feedbackButton);
      await tester.pumpAndSettle();

      // Assert feedback bottom sheet opened (header text from _FeedbackSheet)
      expect(find.text('SEND FEEDBACK'), findsOneWidget);
    },
  );

  testWidgets(
    'feedback sheet background is opaque',
    (tester) async {
      await tester.pumpWidget(ProviderScope(
        child: CosmicMatchApp(
          progressService: ProgressService(),
          feedbackService: FeedbackService(workerUrl: 'https://test'),
          gameOverride: Match3Game(progressService: null),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send feedback'));
      await tester.pumpAndSettle();

      final sheet = tester.widget<Container>(find.ancestor(
        of: find.text('SEND FEEDBACK'),
        matching: find.byWidgetPredicate(
            (w) => w is Container && (w.decoration as BoxDecoration?)?.gradient != null),
      ).last);
      expect((sheet.decoration! as BoxDecoration).gradient!.colors,
          [kCosmicNebulaA.withValues(alpha: 0.6), kCosmicInk]);
    },
  );

  testWidgets(
    'feedback sheet mode toggle switches between draw and pan',
    (tester) async {
      await tester.pumpWidget(ProviderScope(
        child: CosmicMatchApp(
          progressService: ProgressService(),
          feedbackService: FeedbackService(workerUrl: 'https://test'),
          gameOverride: Match3Game(progressService: null),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send feedback'));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.edit), findsOneWidget);

      await tester.tap(find.byIcon(Icons.edit));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.pan_tool), findsOneWidget);
    },
  );

  testWidgets(
    'feedback sheet Submit button is disabled until description meets minimum length',
    (tester) async {
      await tester.pumpWidget(ProviderScope(
        child: CosmicMatchApp(
          progressService: ProgressService(),
          feedbackService: FeedbackService(workerUrl: 'https://test'),
          gameOverride: Match3Game(progressService: null),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send feedback'));
      await tester.pumpAndSettle();

      final submitFinder = find.widgetWithText(ElevatedButton, 'Submit');
      expect(submitFinder, findsOneWidget);

      // Initially disabled (empty description).
      expect(tester.widget<ElevatedButton>(submitFinder).onPressed, isNull);

      // 9 chars — still below threshold (10).
      await tester.enterText(find.byType(TextField), 'too short');
      await tester.pump();
      expect(tester.widget<ElevatedButton>(submitFinder).onPressed, isNull);

      // 10 chars but checkbox not ticked — still disabled.
      await tester.enterText(find.byType(TextField), 'just right');
      await tester.pump();
      expect(tester.widget<ElevatedButton>(submitFinder).onPressed, isNull);

      // Tick privacy checkbox — now enabled.
      await tester.ensureVisible(find.byType(Checkbox));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      expect(tester.widget<ElevatedButton>(submitFinder).onPressed, isNotNull);

      // Whitespace-only (10 spaces) — trimmed length is 0, must stay disabled.
      await tester.enterText(find.byType(TextField), '          ');
      await tester.pump();
      expect(tester.widget<ElevatedButton>(submitFinder).onPressed, isNull,
          reason: 'whitespace-only must not satisfy the 10-char minimum');

      // Surrounding whitespace around a 9-char body — trimmed length is 9,
      // must stay disabled. Pins the UI-side `.trim()` semantics.
      await tester.enterText(find.byType(TextField), '  too short  ');
      await tester.pump();
      expect(tester.widget<ElevatedButton>(submitFinder).onPressed, isNull,
          reason: 'trimmed length is 9; surrounding whitespace must not satisfy the gate');
    },
  );

  testWidgets(
    'feedback sheet shows helper text describing the minimum length',
    (tester) async {
      await tester.pumpWidget(ProviderScope(
        child: CosmicMatchApp(
          progressService: ProgressService(),
          feedbackService: FeedbackService(workerUrl: 'https://test'),
          gameOverride: Match3Game(progressService: null),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send feedback'));
      await tester.pumpAndSettle();

      // Couples helper-text copy to the constant — a restyle that drops or
      // hides `helperText` would otherwise leave Submit silently disabled
      // with no on-screen explanation.
      expect(find.text('At least 10 characters'), findsOneWidget);
    },
  );

  testWidgets(
    'Submit button disabled and countdown shown when cooldown is active',
    (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(builder: (context) {
            return ElevatedButton(
              onPressed: () => showFeedbackSheet(
                context,
                screenshotBytes: kTransparentPng,
                checkCooldown: () async => 15, // 15 seconds remaining
                onSubmit: ({required type, required message, required screenshotB64, required includeDevice}) async => _sentResult,
              ),
              child: const Text('open'),
            );
          }),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      // Countdown text must be visible.
      expect(find.text('Try again in 15 seconds'), findsOneWidget);

      // Submit must be disabled even with sufficient text and privacy accepted.
      await tester.enterText(find.byType(TextField), 'just right now');
      await tester.pump();
      await tester.ensureVisible(find.byType(Checkbox));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      final btn = find.widgetWithText(ElevatedButton, 'Submit');
      expect(tester.widget<ElevatedButton>(btn).onPressed, isNull,
          reason:
              'active cooldown must disable Submit regardless of text length or privacy acceptance');
    },
  );

  testWidgets(
    'No countdown shown and Submit enabled when checkCooldown returns 0',
    (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(builder: (context) {
            return ElevatedButton(
              onPressed: () => showFeedbackSheet(
                context,
                screenshotBytes: kTransparentPng,
                checkCooldown: () async => 0,
                onSubmit: ({required type, required message, required screenshotB64, required includeDevice}) async => _sentResult,
              ),
              child: const Text('open'),
            );
          }),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Try again'), findsNothing);

      // With no cooldown, sufficient text, and privacy accepted, button must be enabled.
      await tester.enterText(find.byType(TextField), 'just right now');
      await tester.pump();
      await tester.ensureVisible(find.byType(Checkbox));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      final btn = find.widgetWithText(ElevatedButton, 'Submit');
      expect(tester.widget<ElevatedButton>(btn).onPressed, isNotNull);
    },
  );

  testWidgets(
    'privacy notice is visible in feedback sheet',
    (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(builder: (context) {
            return ElevatedButton(
              onPressed: () => showFeedbackSheet(
                context,
                screenshotBytes: kTransparentPng,
                onSubmit: ({required type, required message, required screenshotB64, required includeDevice}) async => _sentResult,
              ),
              child: const Text('open'),
            );
          }),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.textContaining('will be sent to our server'), findsOneWidget);
      expect(find.textContaining('public GitHub repository'), findsOneWidget);
      expect(find.textContaining(kFeedbackIssuesRepo), findsOneWidget);
    },
  );

  testWidgets(
    'unchecking privacy checkbox re-disables Submit button',
    (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(builder: (context) {
            return ElevatedButton(
              onPressed: () => showFeedbackSheet(
                context,
                screenshotBytes: kTransparentPng,
                onSubmit: ({required type, required message, required screenshotB64, required includeDevice}) async => _sentResult,
              ),
              child: const Text('open'),
            );
          }),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      // Enter sufficient text and tick checkbox → enabled.
      await tester.enterText(find.byType(TextField), 'just right now');
      await tester.pump();
      await tester.ensureVisible(find.byType(Checkbox));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      final btn = find.widgetWithText(ElevatedButton, 'Submit');
      expect(tester.widget<ElevatedButton>(btn).onPressed, isNotNull);

      // Untick checkbox → must go back to disabled.
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      expect(tester.widget<ElevatedButton>(btn).onPressed, isNull,
          reason: 'unchecking privacy consent must re-disable Submit');
    },
  );

  testWidgets(
    'TextField has maxLength of kMaxFeedbackMessageLength',
    (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(builder: (context) {
            return ElevatedButton(
              onPressed: () => showFeedbackSheet(
                context,
                screenshotBytes: kTransparentPng,
                onSubmit: ({required type, required message, required screenshotB64, required includeDevice}) async => _sentResult,
              ),
              child: const Text('open'),
            );
          }),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(
        textField.maxLength,
        kMaxFeedbackMessageLength,
        reason: 'UI must enforce the same cap as the service layer (SEC-RPT-003)',
      );
    },
  );

  testWidgets(
    'Submit button enabled after entering sufficient text and accepting privacy notice',
    (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(builder: (context) {
            return ElevatedButton(
              onPressed: () => showFeedbackSheet(
                context,
                screenshotBytes: kTransparentPng,
                onSubmit: ({required type, required message, required screenshotB64, required includeDevice}) async => _sentResult,
              ),
              child: const Text('open'),
            );
          }),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'just right now');
      await tester.pump();
      await tester.ensureVisible(find.byType(Checkbox));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox));
      await tester.pump();

      final btn = find.widgetWithText(ElevatedButton, 'Submit');
      expect(tester.widget<ElevatedButton>(btn).onPressed, isNotNull);
    },
  );

  group('FeedbackSheet submit', () {
    var submitCalled = false;
    var submitSettled = false;

    Future<void> pumpUntil(
      WidgetTester tester,
      bool Function() done, {
      String what = 'condition',
      int maxTries = 200,
    }) async {
      for (var i = 0; i < maxTries; i++) {
        if (done()) return;
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      if (!done()) {
        fail('timed out waiting for $what');
      }
    }

    Future<void> openSheet(
      WidgetTester tester, {
      required Future<FeedbackResult> Function({
        required String type,
        required String message,
        required String screenshotB64,
        required bool includeDevice,
      }) onSubmit,
      Future<int> Function() checkCooldown = _noCooldown,
      Uint8List? screenshotBytes,
    }) async {
      submitCalled = false;
      submitSettled = false;
      Future<FeedbackResult> wrappedSubmit({
        required String type,
        required String message,
        required String screenshotB64,
        required bool includeDevice,
      }) {
        submitCalled = true;
        final future = onSubmit(
          type: type,
          message: message,
          screenshotB64: screenshotB64,
          includeDevice: includeDevice,
        );
        future.then((_) => submitSettled = true, onError: (_) => submitSettled = true);
        return future;
      }

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => showFeedbackSheet(
                context,
                screenshotBytes: screenshotBytes ?? _decodablePng,
                onSubmit: wrappedSubmit,
                checkCooldown: checkCooldown,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      // Let the sheet read the screenshot's size, which the preview waits for:
      // either the image appears, or the screenshot is reported unreadable.
      await pumpUntil(
        tester,
        () =>
            find.byType(Image).evaluate().isNotEmpty ||
            find.textContaining("couldn't be loaded").evaluate().isNotEmpty,
        what: 'the screenshot preview to be ready',
      );
    }

    Future<void> fillAndSubmit(
      WidgetTester tester, {
      String? text,
      bool Function()? until,
    }) async {
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      await tester.enterText(
        find.byType(TextField),
        text ?? 'A' * kMinFeedbackMessageLength,
      );
      await tester.pump();

      await tester.tap(find.text('Submit'));
      await pumpUntil(tester, until ?? () => submitSettled,
          what: 'submit to settle');
      // Consume only known test-infrastructure exceptions (image codec / font
      // loading) that fire during runAsync in the test backend. Re-throw
      // anything unexpected so real regressions surface immediately.
      Object? ex;
      while ((ex = tester.takeException()) != null) {
        final msg = ex.toString();
        if (!msg.contains('Codec') &&
            !msg.contains('codec') &&
            !msg.contains('google_fonts') &&
            !msg.contains('font')) {
          fail('Unexpected exception during submit flow: $ex');
        }
      }
      await tester.pump();
    }

    Future<FeedbackResult> Function({
      required String type,
      required String message,
      required String screenshotB64,
      required bool includeDevice,
    }) answering(FeedbackOutcome outcome) => ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async =>
            (outcome: outcome, issueNumber: null);

    testWidgets('failed submit shows the error in the sheet and re-enables button',
        (tester) async {
      await openSheet(
        tester,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          throw Exception('Network error');
        },
      );

      await fillAndSubmit(tester);

      expect(find.text('Failed to send feedback.').hitTestable(), findsOneWidget);

      // Submit button should be re-enabled (sheet still visible)
      expect(find.text('SEND FEEDBACK'), findsOneWidget);
      final submitButton = tester.widget<ElevatedButton>(
        find.widgetWithText(ElevatedButton, 'Submit'),
      );
      expect(submitButton.onPressed, isNotNull);
    });

    testWidgets('queued submit closes the sheet and says it will send later',
        (tester) async {
      await openSheet(tester, onSubmit: answering(FeedbackOutcome.queued));

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      expect(find.text('SEND FEEDBACK'), findsNothing);
      expect(
        find.textContaining(
          "Couldn't reach the server — your feedback will be sent "
          'automatically later.',
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'rate-limited submit keeps the sheet and text and shows the countdown',
        (tester) async {
      var cooldownChecks = 0;
      await openSheet(
        tester,
        onSubmit: answering(FeedbackOutcome.rateLimited),
        checkCooldown: () async => cooldownChecks++ == 0 ? 0 : 20,
      );

      await fillAndSubmit(tester, text: 'the board froze mid-cascade');

      expect(find.text('SEND FEEDBACK'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'the board froze mid-cascade',
      );
      expect(
        find
            .text('Too many reports — please wait before sending again.')
            .hitTestable(),
        findsOneWidget,
      );
      expect(find.text('Try again in 20 seconds'), findsOneWidget);
      final submitButton = tester.widget<ElevatedButton>(
        find.widgetWithText(ElevatedButton, 'Submit'),
      );
      expect(submitButton.onPressed, isNull);
    });

    testWidgets('not-sent submit keeps the sheet open and says so',
        (tester) async {
      await openSheet(tester, onSubmit: answering(FeedbackOutcome.notSent));

      await fillAndSubmit(tester);

      expect(find.text('SEND FEEDBACK'), findsOneWidget);
      expect(
        find.text("Feedback couldn't be sent.").hitTestable(),
        findsOneWidget,
      );
    });

    testWidgets(
        'sent submit with an issue number closes the sheet and offers to copy '
        'the issue link', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      await openSheet(
        tester,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async =>
            (outcome: FeedbackOutcome.sent, issueNumber: 42),
      );

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      expect(find.text('SEND FEEDBACK'), findsNothing);
      expect(find.text('Feedback sent as issue #42.'), findsOneWidget);
      expect(tester.widget<SnackBar>(find.byType(SnackBar)).duration,
          const Duration(seconds: 10));

      await tester.tap(find.widgetWithText(SnackBarAction, 'COPY LINK'));
      await tester.pump();

      expect(copied, 'https://github.com/$kFeedbackIssuesRepo/issues/42');
    });

    for (final (label, outcome, text) in [
      (
        'rate-limited',
        FeedbackOutcome.rateLimited,
        'Too many reports — please wait before sending again.',
      ),
      ('not-sent', FeedbackOutcome.notSent, "Feedback couldn't be sent."),
      ('failed', null, 'Failed to send feedback.'),
    ]) {
      testWidgets(
          '$label submit resolving after the sheet is dismissed still tells '
          'the player', (tester) async {
        final pending = Completer<FeedbackResult>();
        var submitted = false;
        await openSheet(
          tester,
          onSubmit: ({
            required String type,
            required String message,
            required String screenshotB64,
            required bool includeDevice,
          }) {
            submitted = true;
            return pending.future;
          },
        );

        await fillAndSubmit(tester, until: () => submitCalled);
        expect(submitted, isTrue);
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();
        expect(find.text('SEND FEEDBACK'), findsNothing);

        if (outcome == null) {
          pending.completeError(Exception('Network error'));
        } else {
          pending.complete((outcome: outcome, issueNumber: null));
        }
        await pumpUntil(
            tester, () => find.text(text).evaluate().isNotEmpty,
            what: text);

        expect(find.text(text), findsOneWidget);
      });
    }

    testWidgets(
        'oversized screenshot is dropped and the player is told it was not '
        'attached', (tester) async {
      final noisyPng = (await tester.runAsync(() => _noisyPng(1000, 1000)))!;
      String? sentScreenshot;
      await openSheet(
        tester,
        screenshotBytes: noisyPng,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentScreenshot = screenshotB64;
          return _sentResult;
        },
      );

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      expect(sentScreenshot, isEmpty);
      expect(
        find.text("Feedback sent. The screenshot couldn't be attached."),
        findsOneWidget,
      );
    });

    testWidgets(
        'strokes drawn after panning the preview are composited relative to '
        'the panned image', (tester) async {
      final blackPng =
          (await tester.runAsync(() => _solidBlackPng(100, 60)))!;
      String? sentScreenshot;
      await openSheet(
        tester,
        screenshotBytes: blackPng,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentScreenshot = screenshotB64;
          return _sentResult;
        },
      );
      final preview = tester.getRect(find.byType(Image));
      final y = preview.center.dy;
      // A drag delivered in one move is spent entirely on the pan slop, so
      // move in small steps for every pixel past the slop to register.
      Future<void> dragRight(Offset from, double distance) async {
        final gesture = await tester.startGesture(from);
        for (var moved = 0.0; moved < distance; moved += 10) {
          await gesture.moveBy(const Offset(10, 0));
          await tester.pump();
        }
        await gesture.up();
        await tester.pump();
      }

      await tester.tap(find.byTooltip('Switch to pan mode'));
      await dragRight(Offset(preview.left + 100, y), 300);
      final pan = tester.getRect(find.byType(Image)).left - preview.left;
      expect(pan, greaterThan(200));
      await tester.tap(find.byTooltip('Switch to draw mode'));
      await dragRight(Offset(preview.left + 400, y), 200);

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      final pixels = (await tester.runAsync(() async {
        final codec =
            await ui.instantiateImageCodec(base64Decode(sentScreenshot!));
        final image = (await codec.getNextFrame()).image;
        final bytes = await image.toByteData();
        image.dispose();
        return bytes!;
      }))!;
      bool isRedAt(double previewX) {
        final x = (previewX * 100 / preview.width).round();
        final i = (30 * 100 + x) * 4;
        return _isRed(pixels, i);
      }

      const strokeX = 540.0;
      expect(isRedAt(strokeX - pan), isTrue,
          reason: 'the stroke lands where it was drawn on the panned image');
      expect(isRedAt(strokeX), isFalse,
          reason: 'the pan offset must not be ignored when compositing');
    });

    testWidgets(
        'a tall screenshot is shown whole and strokes land where they were '
        'drawn on it', (tester) async {
      final blackPng =
          (await tester.runAsync(() => _solidBlackPng(60, 100)))!;
      String? sentScreenshot;
      await openSheet(
        tester,
        screenshotBytes: blackPng,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentScreenshot = screenshotB64;
          return _sentResult;
        },
      );
      expect(tester.widget<Image>(find.byType(Image)).fit, BoxFit.contain,
          reason: 'the preview must not crop the screenshot');
      final preview = tester.getRect(find.byType(Image));
      // The whole 60x100 image is fitted to the preview's height and centred.
      final scale = preview.height / 100;
      final shownLeft = preview.left + (preview.width - 60 * scale) / 2;
      // A short horizontal stroke near the top of the image (row 5), a part a
      // cropping preview would hide.
      final y = preview.top + 5 * scale;
      final gesture = await tester.startGesture(Offset(shownLeft + 10 * scale, y));
      for (var moved = 0.0; moved < 40 * scale; moved += 10) {
        await gesture.moveBy(const Offset(10, 0));
        await tester.pump();
      }
      await gesture.up();
      await tester.pump();

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      final (width, height, pixels) = (await tester.runAsync(() async {
        final codec =
            await ui.instantiateImageCodec(base64Decode(sentScreenshot!));
        final image = (await codec.getNextFrame()).image;
        final bytes = await image.toByteData();
        final size = (image.width, image.height, bytes!);
        image.dispose();
        return size;
      }))!;
      expect((width, height), (60, 100), reason: 'the full screenshot is sent');
      bool isRedAt(int x, int row) {
        final i = (row * 60 + x) * 4;
        return _isRed(pixels, i);
      }

      expect(isRedAt(48, 5), isTrue,
          reason: 'the stroke lands where it was drawn on the shown image');
      expect(isRedAt(40, 50), isFalse);
    });

    bool anyRed(ByteData pixels) {
      for (var i = 0; i < pixels.lengthInBytes; i += 4) {
        if (_isRed(pixels, i)) {
          return true;
        }
      }
      return false;
    }

    Future<ByteData> shownPixels(WidgetTester tester, Rect area) async {
      final layer =
          tester.binding.renderViews.first.debugLayer! as OffsetLayer;
      return (await tester.runAsync(() async {
        final image = await layer.toImage(area);
        final bytes = await image.toByteData();
        image.dispose();
        return bytes!;
      }))!;
    }

    Future<void> dragHorizontally(
        WidgetTester tester, Offset from, double distance) async {
      final gesture = await tester.startGesture(from);
      for (var moved = 0.0; moved < distance.abs(); moved += 10) {
        await gesture.moveBy(Offset(distance.sign * 10, 0));
        await tester.pump();
      }
      await gesture.up();
      await tester.pump();
    }

    testWidgets('a stroke drawn on the screenshot shows in the preview',
        (tester) async {
      final blackPng =
          (await tester.runAsync(() => _solidBlackPng(100, 100)))!;
      await openSheet(
        tester,
        screenshotBytes: blackPng,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async =>
            _sentResult,
      );
      final preview = tester.getRect(find.byType(Image));
      await dragHorizontally(tester, preview.center, 100);

      expect(anyRed(await shownPixels(tester, preview)), isTrue);
    });

    testWidgets(
        'a stroke drawn beside the shown screenshot appears neither in the '
        'preview nor in the sent image', (tester) async {
      final blackPng =
          (await tester.runAsync(() => _solidBlackPng(60, 100)))!;
      String? sentScreenshot;
      await openSheet(
        tester,
        screenshotBytes: blackPng,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentScreenshot = screenshotB64;
          return _sentResult;
        },
      );
      final preview = tester.getRect(find.byType(Image));
      final shownLeft =
          preview.left + (preview.width - 60 * preview.height / 100) / 2;
      // A stroke in the empty band left of the tall image.
      final band = Rect.fromLTRB(preview.left, preview.center.dy - 20,
          shownLeft, preview.center.dy + 20);
      final gesture =
          await tester.startGesture(band.centerLeft + const Offset(10, 0));
      for (var x = band.left + 10; x < band.right - 20; x += 10) {
        await gesture.moveBy(const Offset(10, 0));
        await tester.pump();
      }
      await gesture.up();
      await tester.pump();

      expect(anyRed(await shownPixels(tester, band)), isFalse,
          reason: 'the preview does not show a stroke the upload cannot hold');

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      final sent = (await tester.runAsync(() async {
        final codec =
            await ui.instantiateImageCodec(base64Decode(sentScreenshot!));
        final image = (await codec.getNextFrame()).image;
        final bytes = await image.toByteData();
        image.dispose();
        return bytes!;
      }))!;
      expect(anyRed(sent), isFalse);
    });

    testWidgets(
        'after a pan, a stroke on the band the image moved off is neither '
        'shown nor sent', (tester) async {
      final blackPng =
          (await tester.runAsync(() => _solidBlackPng(60, 100)))!;
      String? sentScreenshot;
      await openSheet(
        tester,
        screenshotBytes: blackPng,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentScreenshot = screenshotB64;
          return _sentResult;
        },
      );
      final preview = tester.getRect(find.byType(Image));
      final shownLeft =
          preview.left + (preview.width - 60 * preview.height / 100) / 2;

      await tester.tap(find.byTooltip('Switch to pan mode'));
      await dragHorizontally(tester, preview.center, 150);
      final pan = tester.getRect(find.byType(Image)).left - preview.left;
      expect(pan, greaterThan(80));
      await tester.tap(find.byTooltip('Switch to draw mode'));
      // Where the image's left edge was before the pan, now empty band.
      final uncovered = Rect.fromLTRB(shownLeft, preview.center.dy - 20,
          shownLeft + pan, preview.center.dy + 20);
      await dragHorizontally(
          tester, uncovered.centerLeft + const Offset(5, 0), pan - 25);

      expect(anyRed(await shownPixels(tester, uncovered)), isFalse,
          reason: 'the preview clip must follow the panned image');

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      final sent = (await tester.runAsync(() async {
        final codec =
            await ui.instantiateImageCodec(base64Decode(sentScreenshot!));
        final image = (await codec.getNextFrame()).image;
        final bytes = await image.toByteData();
        image.dispose();
        return bytes!;
      }))!;
      expect(anyRed(sent), isFalse);
    });

    testWidgets(
        'after a pan, the part of a stroke dragged past the preview edge is '
        'not sent', (tester) async {
      final blackPng =
          (await tester.runAsync(() => _solidBlackPng(100, 60)))!;
      String? sentScreenshot;
      await openSheet(
        tester,
        screenshotBytes: blackPng,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentScreenshot = screenshotB64;
          return _sentResult;
        },
      );
      final preview = tester.getRect(find.byType(Image));
      final y = preview.center.dy;

      await tester.tap(find.byTooltip('Switch to pan mode'));
      await dragHorizontally(tester, Offset(preview.left + 100, y), 300);
      final pan = tester.getRect(find.byType(Image)).left - preview.left;
      expect(pan, greaterThan(200));
      await tester.tap(find.byTooltip('Switch to draw mode'));
      await dragHorizontally(tester, Offset(preview.right - 80, y), 280);

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      final pixels = (await tester.runAsync(() async {
        final codec =
            await ui.instantiateImageCodec(base64Decode(sentScreenshot!));
        final image = (await codec.getNextFrame()).image;
        final bytes = await image.toByteData();
        image.dispose();
        return bytes!;
      }))!;
      bool isRedAt(double previewX) {
        final x = ((previewX - pan) * 100 / preview.width).round();
        final i = (30 * 100 + x) * 4;
        return _isRed(pixels, i);
      }

      expect(isRedAt(preview.width - 20), isTrue,
          reason: 'the part drawn inside the preview is sent');
      expect(isRedAt(preview.width + 60), isFalse,
          reason: 'the part past the preview edge was never shown');
    });

    testWidgets(
        'an unreadable screenshot is reported, explained, and not sent',
        (tester) async {
      String? sentScreenshot;
      await openSheet(
        tester,
        screenshotBytes: Uint8List.fromList([1, 2, 3, 4]),
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentScreenshot = screenshotB64;
          return _sentResult;
        },
      );
      expect(tester.takeException(), isNotNull,
          reason: 'the failure reaches crash reporting');
      expect(
        find.text("The screenshot couldn't be loaded, so it won't be "
            'attached.'),
        findsOneWidget,
      );
      expect(find.textContaining('annotated screenshot'), findsNothing);

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      expect(sentScreenshot, isEmpty);
      expect(
        find.text("Feedback sent. The screenshot couldn't be attached."),
        findsOneWidget,
      );
    });

    Future<void> turnOff(WidgetTester tester, String label) async {
      final toggle = find.widgetWithText(SwitchListTile, label);
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
    }

    testWidgets(
        'by default the screenshot is attached and the device model included',
        (tester) async {
      String? sentScreenshot;
      bool? sentIncludeDevice;
      await openSheet(
        tester,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentScreenshot = screenshotB64;
          sentIncludeDevice = includeDevice;
          return _sentResult;
        },
      );

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      expect(sentScreenshot, isNotEmpty);
      expect(sentIncludeDevice, isTrue);
    });

    testWidgets(
        'turning off Attach screenshot hides the preview and sends no '
        'screenshot', (tester) async {
      String? sentScreenshot;
      await openSheet(
        tester,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentScreenshot = screenshotB64;
          return _sentResult;
        },
      );

      await turnOff(tester, 'Attach screenshot');
      expect(find.byType(Image), findsNothing);

      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      expect(sentScreenshot, isEmpty);
      expect(find.text('Feedback sent.'), findsOneWidget);
    });

    testWidgets('turning off Include device model leaves the device out',
        (tester) async {
      bool? sentIncludeDevice;
      await openSheet(
        tester,
        onSubmit: ({
          required String type,
          required String message,
          required String screenshotB64,
          required bool includeDevice,
        }) async {
          sentIncludeDevice = includeDevice;
          return _sentResult;
        },
      );

      await turnOff(tester, 'Include device model');
      await fillAndSubmit(tester);
      await tester.pumpAndSettle();

      expect(sentIncludeDevice, isFalse);
    });

    testWidgets('consent text lists only what will be sent', (tester) async {
      await openSheet(tester, onSubmit: _noSubmit);

      expect(
        find.textContaining(
            'Your feedback type, description, annotated screenshot, app '
            'version, OS, and device model will be sent'),
        findsOneWidget,
      );

      await turnOff(tester, 'Attach screenshot');
      await turnOff(tester, 'Include device model');

      expect(find.textContaining('annotated screenshot'), findsNothing);
      expect(find.textContaining('device model will be sent'), findsNothing);
      expect(
        find.textContaining(
            'Your feedback type, description, app version, and OS will be sent'),
        findsOneWidget,
      );
    });

    testWidgets('each switch is announced with its label', (tester) async {
      final semantics = tester.ensureSemantics();
      await openSheet(tester, onSubmit: _noSubmit);

      for (final label in ['Attach screenshot', 'Include device model']) {
        expect(
          tester.getSemantics(find.widgetWithText(SwitchListTile, label)),
          isSemantics(label: label, hasToggledState: true, isToggled: true),
        );
      }
      semantics.dispose();
    });

    testWidgets('shows privacy policy URL', (tester) async {
      await openSheet(tester, onSubmit: _noSubmit);

      expect(find.textContaining(kPrivacyPolicyUrl), findsOneWidget);
    });

    testWidgets('copy button puts privacy policy URL on clipboard',
        (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      await openSheet(tester, onSubmit: _noSubmit);

      final copyButton = find.byTooltip('Copy privacy policy link');
      await tester.ensureVisible(copyButton);
      await tester.pumpAndSettle();
      await tester.tap(copyButton);
      await tester.pump();

      expect(copied, kPrivacyPolicyUrl);
      expect(find.byIcon(Icons.check), findsOneWidget);
    });
  });
}

const FeedbackResult _sentResult =
    (outcome: FeedbackOutcome.sent, issueNumber: null);

Future<FeedbackResult> _noSubmit({
  required String type,
  required String message,
  required String screenshotB64,
  required bool includeDevice,
}) async =>
    _sentResult;

Future<int> _noCooldown() async => 0;

// Opaque random noise barely compresses, so its base64 PNG exceeds
// kMaxScreenshotB64Bytes once the sheet re-encodes it.
Future<Uint8List> _noisyPng(int width, int height) async {
  final random = Random(373);
  final pixels = Uint8List(width * height * 4);
  for (var i = 0; i < pixels.length; i++) {
    pixels[i] = i % 4 == 3 ? 0xFF : random.nextInt(256);
  }
  return _encodePng(pixels, width, height);
}

Future<Uint8List> _solidBlackPng(int width, int height) {
  final pixels = Uint8List(width * height * 4);
  for (var i = 3; i < pixels.length; i += 4) {
    pixels[i] = 0xFF;
  }
  return _encodePng(pixels, width, height);
}

bool _isRed(ByteData pixels, int offset) =>
    pixels.getUint8(offset) > 200 && pixels.getUint8(offset + 1) < 100;

Future<Uint8List> _encodePng(Uint8List pixels, int width, int height) async {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
      pixels, width, height, ui.PixelFormat.rgba8888, completer.complete);
  final image = await completer.future;
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return png!.buffer.asUint8List();
}

// A valid 1×1 transparent PNG, so the sheet's screenshot render succeeds and
// submit reaches `onSubmit`.
final _decodablePng = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0B, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x60, 0x00, 0x02, 0x00,
  0x00, 0x05, 0x00, 0x01, 0x7A, 0x5E, 0xAB, 0x3F, 0x00, 0x00, 0x00, 0x00,
  0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);
