import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:cosmic_match/services/feedback_launcher.dart';
import 'package:cosmic_match/services/feedback_service.dart';

void main() {
  group('launchFeedback', () {
    testWidgets(
        'opens the sheet with the transparent-PNG fallback when no RepaintBoundary is attached',
        (tester) async {
      final service = FeedbackService(workerUrl: 'http://test');
      final screenshotKey = GlobalKey();

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => launchFeedback(
                context: context,
                service: service,
                screenshotKey: screenshotKey,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('SEND FEEDBACK'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('does nothing when the context is unmounted', (tester) async {
      final service = FeedbackService(workerUrl: 'http://test');
      final screenshotKey = GlobalKey();
      late BuildContext storedContext;

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              storedContext = context;
              return const Text('placeholder');
            },
          ),
        ),
      ));

      // Dispose the widget tree so storedContext is no longer mounted.
      await tester.pumpWidget(const SizedBox());

      await launchFeedback(
        context: storedContext,
        service: service,
        screenshotKey: screenshotKey,
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('SEND FEEDBACK'), findsNothing);
    });

    group('device sent to the worker', () {
      Future<String?> submitAndCaptureDevice(WidgetTester tester,
          {required bool includeDevice}) async {
        PackageInfo.setMockInitialValues(
          appName: 'cosmic_match',
          packageName: 'com.example.cosmic_match',
          version: '1.0.0',
          buildNumber: '1',
          buildSignature: '',
        );
        String? sentDevice;
        final service = FeedbackService(
          workerUrl: 'https://worker.test',
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            sentDevice =
                (body['context'] as Map<String, dynamic>)['device'] as String;
            return http.Response('', 201);
          }),
        );

        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => launchFeedback(
                  context: context,
                  service: service,
                  screenshotKey: GlobalKey(),
                  deviceName: () async => 'Pixel 9',
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ));
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        Future<void> turnOff(String label) async {
          final toggle = find.widgetWithText(SwitchListTile, label);
          await tester.ensureVisible(toggle);
          await tester.pumpAndSettle();
          await tester.tap(toggle);
        }

        await tester.enterText(find.byType(TextField), 'the board froze');
        // Without a screenshot to render, the submit completes in fake async.
        await turnOff('Attach screenshot');
        if (!includeDevice) await turnOff('Include device model');
        await tester.ensureVisible(find.byType(Checkbox));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(Checkbox));
        await tester.pump();
        final submit = find.widgetWithText(ElevatedButton, 'Submit');
        await tester.ensureVisible(submit);
        await tester.pumpAndSettle();
        await tester.tap(submit);
        await tester.pumpAndSettle();

        return sentDevice;
      }

      testWidgets('is the device model when the player includes it',
          (tester) async {
        expect(await submitAndCaptureDevice(tester, includeDevice: true),
            'Pixel 9');
      });

      testWidgets('is only the OS name when the player leaves it out',
          (tester) async {
        expect(await submitAndCaptureDevice(tester, includeDevice: false),
            Platform.operatingSystem);
      });
    });
  });
}
