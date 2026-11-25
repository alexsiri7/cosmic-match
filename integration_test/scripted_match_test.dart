import 'dart:io';
import 'package:flame/components.dart';
import 'package:flame_riverpod/flame_riverpod.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:cosmic_match/game/match3_game.dart';
import 'package:cosmic_match/game/world/grid_world.dart';
import 'package:cosmic_match/models/level_progress.dart';
import 'package:cosmic_match/models/tile_type.dart';
import 'package:cosmic_match/services/progress_service.dart';
import 'package:cosmic_match/main.dart';

/// Build an 8×8 testGrid.
/// Background is a checkerboard of orange/yellow (parity of x+y) to guarantee
/// zero pre-existing 3-in-a-row matches across any row or column.
/// Tiles [0][7], [1][7], [3][7] = red; [2][7] = blue.
/// Swapping (2,7) ↔ (3,7) creates [0][7],[1][7],[2][7] = red → 3-match.
List<List<TileType?>> _buildTestGrid() {
  final g = List.generate(
    GridWorld.cols,
    (x) => List<TileType?>.generate(
      GridWorld.rows,
      (y) => (x + y).isEven ? TileType.orange : TileType.yellow,
    ),
  );
  g[0][7] = TileType.red;
  g[1][7] = TileType.red;
  g[2][7] = TileType.blue;
  g[3][7] = TileType.red;
  return g;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late ProgressService progressService;
  late Match3Game game;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('hive_integration_');
    Hive.init(tempDir.path);
    // Use fixed 32-byte test keys (all-zero is fine here — ephemeral temp Hive dir,
    // no real user data involved; see #202 for context). Both cipher and hmacKey
    // must be present or ProgressService treats storage as unavailable (#317).
    progressService = ProgressService(
      cipher: HiveAesCipher(List<int>.filled(32, 0)),
      hmacKey: List<int>.filled(32, 0),
    );
    game = Match3Game(
      progressService: progressService,
      testGrid: _buildTestGrid(),
    );
  });

  tearDown(() async {
    game.pauseEngine(); // Stop Flame game loop before Hive shutdown to avoid async write race
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  testWidgets('scripted 3-match: score increments, FSM returns to idle, score persists', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: CosmicMatchApp(
          progressService: progressService,
          gameOverride: game,
        ),
      ),
    );

    // Let the app render the home screen.
    await tester.pump(const Duration(seconds: 2));

    // Tap the play button to navigate to the game screen.
    await tester.tap(find.textContaining('PLAY'));
    await tester.pump(const Duration(seconds: 2));

    // The RiverpodAwareGameWidget should now be visible.
    final gameWidgetFinder = find.byType(RiverpodAwareGameWidget<Match3Game>);
    expect(gameWidgetFinder, findsOneWidget);

    final gameWidgetOrigin = tester.getTopLeft(gameWidgetFinder);

    // Get world-space top-left positions for tiles (2,7) and (3,7).
    final world = game.world;
    final half = world.tileSize / 2;

    // Convert world top-left position to screen-space centre.
    // tilePositionAt returns top-left; add half tileSize for centre.
    Offset toScreenCentre(Vector2 pos) =>
        Offset(gameWidgetOrigin.dx + pos.x + half, gameWidgetOrigin.dy + pos.y + half);

    final screenA = toScreenCentre(world.tilePositionAt(2, 7));
    final screenB = toScreenCentre(world.tilePositionAt(3, 7));

    // Tap tile A, wait for FSM to register, tap tile B.
    await tester.tapAt(screenA);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(screenB);

    // Poll through the full cascade: swapping → matching → falling → cascading
    // → idle. Both conditions are needed — phase is already idle before the
    // swap starts, so idle alone would pass immediately.
    for (int i = 0; i < 150 &&
            !(game.phase == GamePhase.idle && game.scoreNotifier.value.score > 0);
        i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    if (!(game.phase == GamePhase.idle && game.scoreNotifier.value.score > 0)) {
      fail('cascade did not finish within 15 s; phase=${game.phase}');
    }

    // Assert score increased.
    expect(game.scoreNotifier.value.score, greaterThan(0));

    // Assert FSM returned to idle.
    expect(game.phase, GamePhase.idle);

    // Poll for _persistScore()'s async Hive write to flush before asserting.
    LevelProgress loaded = await progressService.load(1);
    for (int i = 0; i < 20 && loaded.bestScore == 0; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      loaded = await progressService.load(1);
    }
    expect(loaded.bestScore, greaterThan(0));
  });
}
