import 'package:cosmic_match/services/rate_limit_service.dart';

/// In-memory [RateLimitStore] over [values]; pass a ThrowingStorage to
/// simulate a FlutterSecureStorage backend failure.
class MapRateLimitStore implements RateLimitStore {
  final Map<String, String> values;
  MapRateLimitStore([Map<String, String>? values]) : values = values ?? {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}
