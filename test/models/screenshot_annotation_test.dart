import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:cosmic_match/models/screenshot_annotation.dart';

void main() {
  group('ScreenshotAnnotation.segments', () {
    test('joins consecutive points of a stroke but never two strokes', () {
      final annotation = ScreenshotAnnotation()
        ..startStroke(const Offset(0, 0))
        ..extendStroke(const Offset(1, 0))
        ..extendStroke(const Offset(2, 0))
        ..endStroke()
        ..startStroke(const Offset(5, 5))
        ..extendStroke(const Offset(6, 5));

      expect(annotation.segments(), [
        (const Offset(0, 0), const Offset(1, 0)),
        (const Offset(1, 0), const Offset(2, 0)),
        (const Offset(5, 5), const Offset(6, 5)),
      ]);
    });

    test('a single point draws nothing', () {
      final annotation = ScreenshotAnnotation()
        ..startStroke(const Offset(3, 3))
        ..endStroke();

      expect(annotation.segments(), isEmpty);
    });

    test('extending after a stroke ended starts a new stroke', () {
      final annotation = ScreenshotAnnotation()
        ..startStroke(const Offset(0, 0))
        ..extendStroke(const Offset(1, 0))
        ..endStroke()
        ..extendStroke(const Offset(9, 9))
        ..extendStroke(const Offset(9, 8));

      expect(annotation.segments(), [
        (const Offset(0, 0), const Offset(1, 0)),
        (const Offset(9, 9), const Offset(9, 8)),
      ]);
    });
  });

  group('ScreenshotAnnotation.toImageSpace', () {
    // A 600x1200 image fitted into a 300x300 preview is shown 150x300,
    // centred: 75 px of empty band either side, 4 image px per preview px.
    const preview = Size(300, 300);
    const image = Size(600, 1200);

    test('maps the shown image corners onto the image corners', () {
      final toImage = ScreenshotAnnotation().toImageSpace(preview, image);

      expect(toImage.scale, 4);
      expect(toImage.map(const Offset(75, 0)), Offset.zero);
      expect(toImage.map(const Offset(225, 300)), const Offset(600, 1200));
    });

    test('follows the pan', () {
      final annotation = ScreenshotAnnotation()..panBy(const Offset(10, -20));
      final toImage = annotation.toImageSpace(preview, image);

      expect(toImage.map(const Offset(85, -20)), Offset.zero);
      expect(annotation.shownImageRect(preview, image),
          const Rect.fromLTWH(85, -20, 150, 300));
    });

    test('previewBounds is the preview box in image pixels', () {
      final toImage = ScreenshotAnnotation().toImageSpace(preview, image);

      expect(toImage.previewBounds, const Rect.fromLTRB(-300, 0, 900, 1200));
    });
  });
}
