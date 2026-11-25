import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'core/constants.dart';
import 'core/logger.dart';
import 'core/sentry_filters.dart';
import 'game/match3_game.dart';
import 'game/theme/cosmic_theme.dart';
import 'screens/game_screen.dart';
import 'screens/home_screen.dart';
import 'services/feedback_launcher.dart';
import 'services/feedback_queue.dart';
import 'services/feedback_service.dart';
import 'services/rate_limit_service.dart';
import 'services/in_app_update_service.dart';
import 'services/key_service.dart';
import 'services/progress_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Silence Flutter framework's own debugPrint in release — gameLogger handles game-level logs.
  if (kReleaseMode) {
    debugPrint = (String? message, {int? wrapWidth}) {};
  }

  await Hive.initFlutter();
  final keyService = KeyService();
  final cipher = await keyService.getCipher();
  final hmacKey = await keyService.getHmacKey();
  final progressService = ProgressService(cipher: cipher, hmacKey: hmacKey);
  gameLogger.i('CosmicMatch initialised — hive ready, progressService ready');

  const feedbackWorkerUrl = String.fromEnvironment(
    'FEEDBACK_WORKER_URL',
    defaultValue: 'https://feedback.alexsiri7.workers.dev/',
  );
  const feedbackHmacSecret = String.fromEnvironment('FEEDBACK_HMAC_SECRET', defaultValue: '');
  final rateLimitService = RateLimitService();
  final feedbackService = FeedbackService(
    workerUrl: feedbackWorkerUrl,
    workerHmacSecret: feedbackHmacSecret,
    rateLimitService: rateLimitService,
    queue: FeedbackQueue(StorageKeys.of(cipher, hmacKey)),
  );
  await feedbackService.expireOldItems(kFeedbackQueueTtlDays);
  feedbackService.listenConnectivity();

  void launch() => runApp(ProviderScope(
    child: CosmicMatchApp(
      progressService: progressService,
      feedbackService: feedbackService,
    ),
  ));

  const sentryDsn = String.fromEnvironment('SENTRY_DSN', defaultValue: '');
  if (sentryDsn.isEmpty) {
    debugPrint('Sentry disabled: SENTRY_DSN not set at compile time.');
    launch();
    return;
  }

  await launchWithSentry(
    initSentry: (appRunner) async {
      final packageInfo = await PackageInfo.fromPlatform();
      await SentryFlutter.init(
        (options) {
          options.dsn = sentryDsn;
          options.environment = kReleaseMode ? 'release' : 'debug';
          options.release =
              '${packageInfo.packageName}@${packageInfo.version}+${packageInfo.buildNumber}';
          // V1 privacy defaults: no performance tracing, no PII, no screenshots.
          // Revisit tracesSampleRate when the app has a backend (post-V1).
          // enableAutoSessionTracking is intentionally left at its default (true): session
          // start/stop events and the SDK's random per-install id are disclosed in
          // docs/privacy.html and SECURITY.md (#312). Update both if this changes.
          options.tracesSampleRate = 0.0;
          // Not sufficient on its own to keep IP addresses out of Sentry: that also needs
          // the Sentry project's "Prevent Storing of IP Addresses" setting (SECURITY.md §1, SEC-16).
          options.sendDefaultPii = false;
          options.attachScreenshot = false;
          // sentry_flutter 9+ turned ANR reporting on by default; keep it off so the
          // dependency bump (#329) does not change what crash reporting sends.
          options.anrEnabled = false;
          options.beforeSend = dropUnactionableEvents;
        },
        appRunner: appRunner,
      );
    },
    launch: launch,
  );
}

/// Runs [initSentry] with [launch] as its app runner, falling back to calling
/// [launch] directly if Sentry initialisation throws — crash reporting must
/// never prevent the app from launching.
@visibleForTesting
Future<void> launchWithSentry({
  required Future<void> Function(void Function() appRunner) initSentry,
  required void Function() launch,
}) async {
  try {
    await initSentry(launch);
  } catch (e, stack) {
    gameLogger.w('Sentry init failed — crash reporting disabled', error: e, stackTrace: stack);
    launch();
  }
}

enum _Screen { home, game }

class CosmicMatchApp extends StatefulWidget {
  final ProgressService progressService;
  final FeedbackService? feedbackService;

  /// Overrides the [Match3Game] instance used by the app.
  /// For testing only — bypasses Hive-backed [ProgressService] initialisation.
  @visibleForTesting
  final Match3Game? gameOverride;

  const CosmicMatchApp({
    super.key,
    required this.progressService,
    this.feedbackService,
    this.gameOverride,
  });

  @override
  State<CosmicMatchApp> createState() => _CosmicMatchAppState();
}

class _CosmicMatchAppState extends State<CosmicMatchApp> {
  _Screen _currentScreen = _Screen.home;
  late final Match3Game _game;
  final _repaintBoundaryKey = GlobalKey();
  final _navigatorKey = GlobalKey<NavigatorState>();
  final _scaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>();
  final _updateService = InAppUpdateService();

  @override
  void initState() {
    super.initState();
    _game = widget.gameOverride ?? Match3Game(progressService: widget.progressService);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _updateService.checkAndStartFlexibleUpdate(
        onUpdateDownloaded: _onUpdateDownloaded,
      );
    });
  }

  void _onUpdateDownloaded() {
    _scaffoldMessengerKey.currentState?.showSnackBar(
      SnackBar(
        content: const Text('Update ready'),
        duration: const Duration(days: 1),
        action: SnackBarAction(
          label: 'Restart',
          onPressed: () => _updateService.completeFlexibleUpdate(),
        ),
      ),
    );
  }

  Future<void> _showFeedback() async {
    final service = widget.feedbackService;
    if (service == null) return;
    if (!mounted) return;
    final navContext = _navigatorKey.currentContext;
    if (navContext == null || !navContext.mounted) {
      gameLogger.w('_showFeedback: navigator context unavailable');
      return;
    }
    await launchFeedback(
      context: navContext,
      service: service,
      screenshotKey: _repaintBoundaryKey,
    );
  }

  Future<void> _clearFeedbackQueue() async {
    final ok = await widget.feedbackService?.clearQueue() ?? false;
    if (!mounted) return;
    _scaffoldMessengerKey.currentState?.showSnackBar(
      SnackBar(
        content: Text(ok ? 'Feedback queue cleared' : 'Could not clear queue'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Widget _buildScreen() {
    switch (_currentScreen) {
      case _Screen.home:
        return HomeScreen(
          onPlay: () => setState(() => _currentScreen = _Screen.game),
          onMap: () {}, // Map not yet implemented
          onFeedback: _showFeedback,
          onClearFeedbackQueue: _clearFeedbackQueue,
        );
      case _Screen.game:
        return GameScreen(
          game: _game,
          onBack: () => setState(() => _currentScreen = _Screen.home),
          onFeedback: _showFeedback,
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigatorKey,
      scaffoldMessengerKey: _scaffoldMessengerKey,
      title: 'Cosmic Match',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: kCosmicInk,
      ),
      home: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: RepaintBoundary(
            key: _repaintBoundaryKey,
            child: _buildScreen(),
          ),
        ),
      ),
    );
  }
}
