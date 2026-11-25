import 'package:flutter/painting.dart';

/// The strokes a player draws over the feedback screenshot preview, and how
/// far they panned the screenshot under them. Points are in preview space:
/// the square preview box the screenshot is shown in, before the pan.
class ScreenshotAnnotation {
  final List<List<Offset>> _strokes = [];
  bool _strokeOpen = false;
  Offset _pan = Offset.zero;

  Offset get pan => _pan;

  void startStroke(Offset point) {
    _strokes.add([point]);
    _strokeOpen = true;
  }

  /// Continues the open stroke, or starts one if the last stroke has ended.
  void extendStroke(Offset point) {
    if (_strokeOpen) {
      _strokes.last.add(point);
    } else {
      startStroke(point);
    }
  }

  void endStroke() => _strokeOpen = false;

  void panBy(Offset delta) => _pan += delta;

  /// Every line to draw: consecutive points of the same stroke.
  Iterable<(Offset, Offset)> segments() sync* {
    for (final stroke in _strokes) {
      for (var i = 0; i < stroke.length - 1; i++) {
        yield (stroke[i], stroke[i + 1]);
      }
    }
  }

  /// Where the whole [image] is shown in [preview] after the pan
  /// (BoxFit.contain, centred before panning).
  Rect shownImageRect(Size preview, Size image) =>
      _unpannedImageRect(preview, image).shift(_pan);

  /// Maps preview-space points onto the full-size [image] shown in [preview].
  PreviewToImage toImageSpace(Size preview, Size image) {
    final shown = shownImageRect(preview, image);
    return PreviewToImage._(
      origin: shown.topLeft,
      scale: image.width / shown.width,
      preview: preview,
    );
  }

  static Rect _unpannedImageRect(Size preview, Size image) {
    final previewBox = Offset.zero & preview;
    return Alignment.center.inscribe(
      applyBoxFit(BoxFit.contain, image, preview).destination,
      previewBox,
    );
  }
}

/// The transform from preview space to image pixels for one preview size,
/// image size and pan.
class PreviewToImage {
  final Offset _origin;
  final Size _preview;

  /// Image pixels per preview pixel.
  final double scale;

  const PreviewToImage._({
    required Offset origin,
    required this.scale,
    required Size preview,
  })  : _origin = origin,
        _preview = preview;

  Offset map(Offset point) => (point - _origin) * scale;

  /// The preview box in image pixels: strokes outside it were never shown.
  Rect get previewBounds => Rect.fromPoints(
      map(Offset.zero), map(_preview.bottomRight(Offset.zero)));
}
