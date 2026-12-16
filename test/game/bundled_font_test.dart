import 'dart:convert';

import 'package:cosmic_match/game/theme/cosmic_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('IBM Plex Mono is bundled at weights 400 and 500', () async {
    final manifest = jsonDecode(await rootBundle.loadString('FontManifest.json'))
        as List<dynamic>;
    final family = manifest.cast<Map<String, dynamic>>().singleWhere(
          (f) => f['family'] == kMonoFontFamily,
        );
    final fonts = (family['fonts'] as List).cast<Map<String, dynamic>>();
    expect(fonts.map((f) => f['weight'] ?? 400).toSet(), {400, 500});
    for (final f in fonts) {
      final data = await rootBundle.load(f['asset'] as String);
      expect(data.lengthInBytes, greaterThan(0));
    }
  });
}
