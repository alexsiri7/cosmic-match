import '../core/logger.dart';
import '../models/level_progress.dart';
import '../models/score.dart';
import 'cascade_controller.dart';
import 'grid_logic.dart';
import 'pattern_detector.dart';

/// Flame-free home of the turn rules: the CM-011 scoring formula, swap revert
/// on no match, cascade continuation and best-score bookkeeping.
///
/// `GridWorld` drives it one synchronous step at a time and owns everything
/// around the steps: component bookkeeping, animations, delays and FSM
/// transitions.
class TurnResolver {
  TurnResolver(this._gridLogic);

  // Read `grid` through this on every call: callers may replace the list.
  final GridLogic _gridLogic;
  final Score score = Score();
  final CascadeController cascade = CascadeController();
  final PatternDetector detector = PatternDetector();

  /// Best score for level 1; seeded from the stored [LevelProgress] on load.
  int bestScore = 0;

  /// CM-011: `round(10 × tiles × (1 + 0.5 × cascadeDepth))`.
  static int pointsFor(MatchResult match, int cascadeDepth) =>
      (10 * match.tiles.length * (1.0 + cascadeDepth * 0.5)).round();

  /// Swaps the types at [a] and [b]. When that makes no match, swaps them back
  /// and returns an empty list; otherwise starts a new cascade and returns the
  /// matches to clear.
  List<MatchResult> resolveSwap(TilePosition a, TilePosition b) {
    _gridLogic.swapTypes(a.x, a.y, b.x, b.y);
    final matches = detector.detectAll(_gridLogic.grid);
    gameLogger.t('${matches.length} match(es) found after swap');
    if (matches.isEmpty) {
      _gridLogic.swapTypes(a.x, a.y, b.x, b.y);
      return const [];
    }
    cascade.reset();
    return matches;
  }

  /// Scores [matches] at the current cascade depth and empties their cells.
  /// Returns the cleared positions.
  List<TilePosition> clearMatches(List<MatchResult> matches) {
    final grid = _gridLogic.grid;
    final cleared = <TilePosition>[];
    for (final match in matches) {
      score.add(pointsFor(match, cascade.depth));
      for (final pos in match.tiles) {
        grid[pos.x][pos.y] = null;
        cleared.add(pos);
      }
    }
    return cleared;
  }

  /// Called once the board is repacked. Returns the next matches to clear and
  /// deepens the cascade, or null when the turn ends: no new match, or the
  /// cascade reached [CascadeController.maxDepth].
  List<MatchResult>? nextCascade() {
    final matches = detector.detectAll(_gridLogic.grid);
    if (matches.isEmpty || !cascade.canContinue) return null;
    gameLogger.t('Cascade depth: ${cascade.depth}');
    cascade.increment();
    return matches;
  }

  /// Raises [bestScore] to the session score if it is higher and returns the
  /// level-1 progress to save.
  LevelProgress endTurn() {
    if (score.value > bestScore) bestScore = score.value;
    return LevelProgress(level: 1, starsEarned: 0, bestScore: bestScore);
  }
}
