import 'dart:async' show unawaited;

import 'package:flame_riverpod/flame_riverpod.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cosmic_match/game/match3_game.dart';
import 'package:cosmic_match/game/world/grid_world.dart';
import 'package:cosmic_match/models/level_progress.dart';
import 'package:cosmic_match/models/tile_type.dart';
import 'package:cosmic_match/services/progress_service.dart';

import '../golden/golden_test_helpers.dart';

class _FakeProgressService extends ProgressService {
  _FakeProgressService(this.stored);

  LevelProgress stored;
  bool throwOnSave = false;
  final saved = <LevelProgress>[];

  @override
  Future<LevelProgress> load(int level) async => stored;

  @override
  Future<void> save(LevelProgress p) async {
    if (throwOnSave) throw StateError('disk full');
    saved.add(p);
  }
}

/// Mirrors integration_test/scripted_match_test.dart's _buildTestGrid(): an
/// 8×8 checkerboard rigged so swapping (2,7)↔(3,7) creates a guaranteed
/// 3-in-a-row at (0,7),(1,7),(2,7).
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

Future<Match3Game> _pumpThroughForcedMatch(
  WidgetTester tester,
  ProgressService progressService,
) async {
  suppressFlameRiverpodDisposeError();
  final gameKey = GlobalKey<RiverpodAwareGameWidgetState<Match3Game>>();
  final game = Match3Game(progressService: progressService, testGrid: _buildTestGrid());
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        home: SizedBox(
          width: 1080,
          height: 2244,
          child: RiverpodAwareGameWidget(key: gameKey, game: game),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(seconds: 1));

  unawaited(game.world.runSwap(
    game.world.tileAt(2, 7)!,
    game.world.tileAt(3, 7)!,
  ));

  const steps = [
    GridWorld.swapSettleMs,
    GridWorld.gravitySettleMs,
    GridWorld.refillSettleMs,
  ];
  bool settled() => game.phase == GamePhase.idle && game.world.score.value > 0;
  for (var i = 0; i < 100 && !settled(); i++) {
    await tester.pump(Duration(milliseconds: steps[i % steps.length]));
  }
  // Give _persistScore()'s save() call's microtasks a chance to flush.
  await tester.pump();
  return game;
}

void main() {
  group('GridWorld score persistence', () {
    testWidgets('a new score lower than the stored best score keeps the stored best',
        (tester) async {
      final progressService =
          _FakeProgressService(const LevelProgress(level: 1, starsEarned: 0, bestScore: 5000));
      final game = await _pumpThroughForcedMatch(tester, progressService);

      expect(game.phase, GamePhase.idle);
      expect(progressService.saved.last.bestScore, 5000);
      expect(game.scoreNotifier.value.best, 5000);
    });

    testWidgets('a new score higher than the stored best score is saved', (tester) async {
      final progressService =
          _FakeProgressService(const LevelProgress(level: 1, starsEarned: 0, bestScore: 0));
      final game = await _pumpThroughForcedMatch(tester, progressService);

      expect(game.world.score.value, greaterThan(0));
      expect(progressService.saved.last.bestScore, game.world.score.value);
    });

    testWidgets('a failing save does not crash the cascade and the score still updates',
        (tester) async {
      final progressService =
          _FakeProgressService(const LevelProgress(level: 1, starsEarned: 0, bestScore: 0))
            ..throwOnSave = true;
      final game = await _pumpThroughForcedMatch(tester, progressService);

      expect(game.phase, GamePhase.idle);
      expect(tester.takeException(), isNull);
      expect(game.world.score.value, greaterThan(0));
    });
  });
}
