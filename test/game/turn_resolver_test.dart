import 'dart:math';

import 'package:cosmic_match/game/cascade_controller.dart';
import 'package:cosmic_match/game/grid_logic.dart';
import 'package:cosmic_match/game/pattern_detector.dart';
import 'package:cosmic_match/game/turn_resolver.dart';
import 'package:cosmic_match/models/tile_type.dart';
import 'package:flutter_test/flutter_test.dart';

const _cols = 8;
const _rows = 8;

// Adjacent cells differ along both axes, so the base board holds no match.
List<List<TileType?>> _matchFreeGrid() => List.generate(
    _cols,
    (x) => List<TileType?>.generate(
        _rows, (y) => TileType.values[(x + 2 * y) % TileType.values.length]));

List<List<TileType?>> _copy(List<List<TileType?>> grid) =>
    [for (final col in grid) List.of(col)];

MatchResult _match(int tileCount) => MatchResult(
    tiles: [for (var x = 0; x < tileCount; x++) TilePosition(x, 0)]);

void main() {
  late GridLogic logic;
  late TurnResolver resolver;

  setUp(() {
    logic = GridLogic(cols: _cols, rows: _rows, rng: Random(1))
      ..grid = _matchFreeGrid();
    resolver = TurnResolver(logic);
    expect(PatternDetector().detectAll(logic.grid), isEmpty);
  });

  void plantRowMatch() {
    for (var x = 0; x < 3; x++) {
      logic.grid[x][0] = TileType.white;
    }
  }

  group('pointsFor (CM-011)', () {
    test('applies the cascade multiplier at depths 0, 1 and 2', () {
      expect(TurnResolver.pointsFor(_match(3), 0), 30);
      expect(TurnResolver.pointsFor(_match(3), 1), 45);
      expect(TurnResolver.pointsFor(_match(3), 2), 60);
    });

    test('rounds half-points', () {
      expect(TurnResolver.pointsFor(_match(5), 1), 75);
      expect(TurnResolver.pointsFor(_match(3), 3), 75);
    });
  });

  group('clearMatches', () {
    test('scores at the current cascade depth and empties the cells', () {
      plantRowMatch();
      resolver.cascade
        ..increment()
        ..increment();
      final matches = resolver.detector.detectAll(logic.grid);

      final cleared = resolver.clearMatches(matches);

      expect(resolver.score.value, 60);
      expect(cleared, matches.single.tiles);
      for (final pos in cleared) {
        expect(logic.grid[pos.x][pos.y], isNull);
      }
    });
  });

  group('resolveSwap', () {
    test('reverts a swap that makes no match', () {
      final before = _copy(logic.grid);

      final matches =
          resolver.resolveSwap(const TilePosition(0, 0), const TilePosition(1, 0));

      expect(matches, isEmpty);
      expect(logic.grid, before);
      expect(resolver.score.value, 0);
    });

    test('keeps a matching swap and starts a new cascade', () {
      // Swapping (2,1) up into (2,0) completes a white run along row 0.
      logic.grid[0][0] = TileType.white;
      logic.grid[1][0] = TileType.white;
      logic.grid[2][1] = TileType.white;
      expect(resolver.detector.detectAll(logic.grid), isEmpty);
      resolver.cascade
        ..increment()
        ..increment();
      final above = logic.grid[2][0];

      final matches =
          resolver.resolveSwap(const TilePosition(2, 0), const TilePosition(2, 1));

      expect(matches, isNotEmpty);
      expect(logic.grid[2][0], TileType.white);
      expect(logic.grid[2][1], above);
      expect(resolver.cascade.depth, 0);
    });
  });

  group('nextCascade', () {
    test('ends the turn when the board holds no match', () {
      resolver.cascade.increment();

      expect(resolver.nextCascade(), isNull);
      expect(resolver.cascade.depth, 1);
    });

    test('returns new matches and deepens the cascade', () {
      plantRowMatch();

      expect(resolver.nextCascade(), isNotEmpty);
      expect(resolver.cascade.depth, 1);
    });

    test('ends the turn at CascadeController.maxDepth', () {
      plantRowMatch();
      for (var i = 0; i < CascadeController.maxDepth; i++) {
        resolver.cascade.increment();
      }

      expect(resolver.nextCascade(), isNull);
      expect(resolver.cascade.depth, CascadeController.maxDepth);
    });
  });

  group('endTurn (CM-015)', () {
    test('raises the best score when the session score beats it', () {
      resolver.bestScore = 20;
      resolver.score.add(45);

      final progress = resolver.endTurn();

      expect(resolver.bestScore, 45);
      expect(progress.level, 1);
      expect(progress.starsEarned, 0);
      expect(progress.bestScore, 45);
    });

    test('keeps a higher stored best score', () {
      resolver.bestScore = 100;
      resolver.score.add(45);

      expect(resolver.endTurn().bestScore, 100);
      expect(resolver.bestScore, 100);
    });
  });
}
