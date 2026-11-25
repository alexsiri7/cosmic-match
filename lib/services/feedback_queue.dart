import 'package:hive_ce/hive_ce.dart';

import '../core/constants.dart';
import '../core/crc_integrity.dart';
import '../core/logger.dart';
import '../models/pending_feedback.dart';
import 'key_service.dart';

/// The encrypted Hive box holding feedback that is waiting to be sent, under
/// the HMAC-SHA256 persistence contract: a row that is not a map or fails its
/// HMAC is never returned, and the expiry sweep deletes it.
///
/// Every operation is a no-op (null, false or empty) without opening the box
/// when the storage keys are unavailable or the box cannot be used.
class FeedbackQueue {
  static const _boxName = 'feedback_worker_queue';
  static const _maxQueueSize = 20;

  /// The box is read whole on open, dead frames included, so compact after any
  /// delete or overwrite to keep the file near its live size (#495).
  static bool _compactWhenAnyDeleted(int entries, int deletedEntries) => deletedEntries > 0;

  final StorageKeys? _keys;

  const FeedbackQueue(this._keys);

  Future<T?> _withBox<T>(
    String opLabel,
    Future<T> Function(Box box, List<int> hmacKey) action,
  ) async {
    final keys = _keys;
    if (keys == null) {
      gameLogger.w('FeedbackQueue.$opLabel: storage keys unavailable — skipping');
      return null;
    }
    try {
      final box = await Hive.openBox(
        _boxName,
        encryptionCipher: keys.cipher,
        compactionStrategy: _compactWhenAnyDeleted,
      );
      return await action(box, keys.hmacKey);
    } catch (e, stack) {
      gameLogger.e('FeedbackQueue.$opLabel failed', error: e, stackTrace: stack);
      return null;
    }
  }

  static PendingFeedback? _readValid(Box box, Object key, List<int> hmacKey) {
    final raw = box.get(key);
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    if (!isValidHmac(map, canonicalize: canonicalizeMap, key: hmacKey)) return null;
    return PendingFeedback.fromMap(map);
  }

  /// The item stored under [key], or null when it is gone or invalid.
  Future<PendingFeedback?> read(Object key) =>
      _withBox<PendingFeedback?>('read', (box, hmacKey) async => _readValid(box, key, hmacKey));

  /// Deletes every item created before [cutoff] or with invalid integrity,
  /// and returns the keys of the items left. A full pass of its own, so a
  /// caller's early stop cannot shield an expired item from deletion.
  Future<List<Object>> expireOlderThan(DateTime cutoff) async {
    final kept = await _withBox('expireOlderThan', (box, hmacKey) async {
      final keysToDelete = <Object>[];
      final keysKept = <Object>[];
      for (final Object key in box.keys) {
        final item = _readValid(box, key, hmacKey);
        if (item == null || item.createdAt.isBefore(cutoff)) {
          keysToDelete.add(key);
        } else {
          keysKept.add(key);
        }
      }
      await box.deleteAll(keysToDelete);
      if (keysToDelete.isNotEmpty) {
        gameLogger.i('FeedbackQueue: deleted ${keysToDelete.length} stale item(s)');
      }
      // Heals a file bloated by dead frames before #495; a no-op when none are dead.
      await box.compact();
      return keysKept;
    });
    return kept ?? const [];
  }

  /// Queues [item], first dropping the oldest items until it fits within
  /// [_maxQueueSize] and [kMaxFeedbackQueueBytes]. Returns whether it was
  /// persisted.
  Future<bool> add(PendingFeedback item) async {
    final stored = await _withBox<bool>('add', (box, hmacKey) async {
      // Hive iterates box.keys in sorted-key order, not insertion order, so
      // the oldest is found by createdAt rather than box.deleteAt(0): ids are
      // random hex (SEC-01/C1), not monotonically increasing timestamps.
      final entry = item.toMap(hmacKey);
      final entryBytes = _approxBytes(entry);
      while (true) {
        dynamic oldestKey;
        DateTime? oldestCreatedAt;
        var queuedBytes = 0;
        for (final key in box.keys) {
          final raw = box.get(key);
          if (raw is! Map) continue;
          queuedBytes += _approxBytes(raw);
          final createdAt = DateTime.tryParse(raw['createdAt'] as String? ?? '');
          if (createdAt == null) continue;
          if (oldestCreatedAt == null || createdAt.isBefore(oldestCreatedAt)) {
            oldestKey = key;
            oldestCreatedAt = createdAt;
          }
        }
        if (box.length < _maxQueueSize &&
            queuedBytes + entryBytes <= kMaxFeedbackQueueBytes) {
          break;
        }
        if (oldestKey == null) break;
        await box.delete(oldestKey);
      }

      await box.put(item.id, entry);
      gameLogger.d('FeedbackQueue: queued item ${item.id}');
      return true;
    });
    return stored ?? false;
  }

  /// Overwrites the item stored under [key].
  Future<void> put(Object key, PendingFeedback item) =>
      _withBox('put', (box, hmacKey) => box.put(key, item.toMap(hmacKey)));

  Future<void> delete(Object key) => _withBox('delete', (box, _) => box.delete(key));

  /// Returns whether the queue was cleared.
  Future<bool> clear() async {
    final cleared = await _withBox<bool>('clear', (box, _) async {
      await box.clear();
      return true;
    });
    return cleared ?? false;
  }

  /// Approximate stored size of a queue entry: its string fields, dominated by
  /// the base64 screenshot.
  static int _approxBytes(Map entry) =>
      entry.values.fold(0, (sum, v) => v is String ? sum + v.length : sum);
}
