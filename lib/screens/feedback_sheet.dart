import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';

import '../core/constants.dart';
import '../core/logger.dart';
import '../game/theme/cosmic_theme.dart';
import '../models/feedback_result.dart';
import '../models/screenshot_annotation.dart';
import '../services/feedback_policy.dart';

/// Shows the feedback bottom sheet. When the user taps Submit, [onSubmit] is
/// called with the selected type, description, annotated screenshot, and
/// whether the player chose to include their device model. The player can
/// also leave out the screenshot, in which case `screenshotB64` is empty.
/// When the report was sent or queued for later, the sheet is dismissed and a
/// SnackBar says which (with an action to copy the issue link when the filed
/// issue's number is known). When it was rate-limited, not sent, or the
/// submit failed, the sheet stays open with the description kept and says why
/// above the Submit button (in a SnackBar instead if the player dismissed the
/// sheet while waiting); a rate-limited or not-sent result also refreshes the
/// cooldown.
Future<void> showFeedbackSheet(
  BuildContext context, {
  required Uint8List screenshotBytes,
  required Future<FeedbackResult> Function({
    required String type,
    required String message,
    required String screenshotB64,
    required bool includeDevice,
  }) onSubmit,
  Future<int> Function()? checkCooldown,
}) {
  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _FeedbackSheet(
      screenshotBytes: screenshotBytes,
      onSubmit: onSubmit,
      checkCooldown: checkCooldown,
    ),
  );
}

class _FeedbackSheet extends StatefulWidget {
  final Uint8List screenshotBytes;
  final Future<FeedbackResult> Function({
    required String type,
    required String message,
    required String screenshotB64,
    required bool includeDevice,
  }) onSubmit;
  final Future<int> Function()? checkCooldown;

  const _FeedbackSheet({
    required this.screenshotBytes,
    required this.onSubmit,
    this.checkCooldown,
  });

  @override
  State<_FeedbackSheet> createState() => _FeedbackSheetState();
}

class _FeedbackSheetState extends State<_FeedbackSheet> {
  final _descController = TextEditingController();
  final _annotation = ScreenshotAnnotation();
  // On the square preview box, whose size the annotation's preview space is.
  final _previewKey = GlobalKey();
  String _selectedType = 'bug';
  bool _submitting = false;
  int _cooldownSeconds = 0;
  Timer? _cooldownTimer;
  bool _drawMode = true;
  bool _privacyAccepted = false;
  bool _includeScreenshot = true;
  bool _includeDevice = true;
  String? _submitError;
  // Null until the screenshot's header is read; the preview waits for it so
  // strokes can be clipped to the image as it is shown.
  Size? _imageSize;
  bool _screenshotUnreadable = false;

  @override
  void initState() {
    super.initState();
    _initCooldown();
    _loadImageSize();
  }

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _descController.dispose();
    super.dispose();
  }

  Future<void> _initCooldown() async {
    final fn = widget.checkCooldown;
    if (fn == null) return;
    final secs = await fn();
    if (!mounted) return;
    if (secs > 0) {
      setState(() => _cooldownSeconds = secs);
      _startCooldownTimer();
    }
  }

  Future<void> _loadImageSize() async {
    try {
      final buffer =
          await ui.ImmutableBuffer.fromUint8List(widget.screenshotBytes);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      final size =
          Size(descriptor.width.toDouble(), descriptor.height.toDouble());
      descriptor.dispose();
      buffer.dispose();
      if (mounted) setState(() => _imageSize = size);
    } catch (e, stack) {
      FlutterError.reportError(FlutterErrorDetails(
        exception: e,
        stack: stack,
        library: 'feedback sheet',
        context: ErrorDescription('while reading the screenshot'),
      ));
      if (mounted) setState(() => _screenshotUnreadable = true);
    }
  }

  bool get _attachScreenshot => _includeScreenshot && !_screenshotUnreadable;

  void _startCooldownTimer() {
    _cooldownTimer?.cancel();
    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        _cooldownTimer?.cancel();
        return;
      }
      setState(() {
        if (_cooldownSeconds > 0) _cooldownSeconds--;
      });
      if (_cooldownSeconds == 0) _cooldownTimer?.cancel();
    });
  }

  // Only the minimum gates Submit: TextField.maxLength counts grapheme clusters,
  // not the UTF-16 units checkFeedbackMessage counts, so an over-long message is
  // left for FeedbackService.submit to reject.
  bool get _canSubmit =>
      checkFeedbackMessage(_descController.text) != FeedbackMessageCheck.tooShort &&
      !_submitting &&
      _cooldownSeconds == 0 &&
      _privacyAccepted;

  Future<void> _handleSubmit() async {
    if (!_canSubmit) return;
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    // Captured before the sheet pops so the confirmation lands on the page
    // underneath rather than on the dismissed sheet. Outcomes that keep the
    // sheet open are shown in the sheet itself, since the modal route covers
    // the page's SnackBars — unless the player has already dismissed it.
    final messenger = ScaffoldMessenger.of(context);

    try {
      final annotatedB64 = _attachScreenshot
          ? await _renderAnnotatedScreenshot(
              widget.screenshotBytes,
              _annotation,
              _previewKey.currentContext!.size!,
            )
          : '';
      if (!mounted) return;
      final result = await widget.onSubmit(
        type: _selectedType,
        message: _descController.text.trim(),
        screenshotB64: annotatedB64,
        includeDevice: _includeDevice,
      );
      switch (feedbackOutcomeMessage(
        result,
        screenshotLost: _includeScreenshot && annotatedB64.isEmpty,
      )) {
        case FeedbackConfirmation(:final text, :final issueNumber):
          if (mounted) Navigator.pop(context);
          messenger.showSnackBar(_confirmationSnackBar(text, issueNumber));
        case FeedbackRefusal(:final text):
          _showSubmitError(messenger, text);
          await _initCooldown();
      }
    } catch (e, stack) {
      gameLogger.e('FeedbackSheet: submit failed', error: e, stackTrace: stack);
      _showSubmitError(messenger, 'Failed to send feedback.');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _showSubmitError(ScaffoldMessengerState messenger, String text) {
    if (mounted) {
      setState(() => _submitError = text);
    } else {
      messenger.showSnackBar(SnackBar(content: Text(text)));
    }
  }

  @override
  Widget build(BuildContext context) {
    return _SheetFrame(
      children: [
        const _SheetHeader(),
        const SizedBox(height: 16),
        if (_includeScreenshot) ...[
          _AnnotationCanvas(
            previewKey: _previewKey,
            screenshotBytes: widget.screenshotBytes,
            annotation: _annotation,
            imageSize: _imageSize,
            unreadable: _screenshotUnreadable,
            drawMode: _drawMode,
            onToggleMode: () => setState(() => _drawMode = !_drawMode),
          ),
          const SizedBox(height: 16),
        ],
        _TypePicker(
          selected: _selectedType,
          onSelected: (type) => setState(() => _selectedType = type),
        ),
        const SizedBox(height: 16),
        _DescriptionField(
          controller: _descController,
          onChanged: () => setState(() {}),
        ),
        const SizedBox(height: 20),
        _IncludeSwitch(
          label: 'Attach screenshot',
          value: _includeScreenshot,
          onChanged: _submitting
              ? null
              : (value) => setState(() => _includeScreenshot = value),
        ),
        _IncludeSwitch(
          label: 'Include device model',
          value: _includeDevice,
          onChanged: _submitting
              ? null
              : (value) => setState(() => _includeDevice = value),
        ),
        const SizedBox(height: 8),
        _PrivacyConsent(
          accepted: _privacyAccepted,
          onChanged: (value) => setState(() => _privacyAccepted = value),
          attachScreenshot: _attachScreenshot,
          includeDevice: _includeDevice,
        ),
        _SubmitSection(
          error: _submitError,
          cooldownSeconds: _cooldownSeconds,
          submitting: _submitting,
          onSubmit: _canSubmit ? _handleSubmit : null,
        ),
      ],
    );
  }
}

SnackBar _confirmationSnackBar(String text, int? issueNumber) {
  if (issueNumber == null) return SnackBar(content: Text(text));
  return SnackBar(
    content: Text(text),
    duration: const Duration(seconds: 10),
    action: SnackBarAction(
      label: 'COPY LINK',
      onPressed: () => Clipboard.setData(ClipboardData(
        text: 'https://github.com/$kFeedbackIssuesRepo/issues/$issueNumber',
      )),
    ),
  );
}

Future<String> _renderAnnotatedScreenshot(
  Uint8List screenshotBytes,
  ScreenshotAnnotation annotation,
  Size previewSize,
) async {
  final codec = await ui.instantiateImageCodec(screenshotBytes);
  final frame = await codec.getNextFrame();
  final image = frame.image;

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawImage(image, Offset.zero, Paint());

  final toImage = annotation.toImageSpace(
    previewSize,
    Size(image.width.toDouble(), image.height.toDouble()),
  );
  // Strokes dragged past the preview box are hidden there, so keep them out
  // of the upload too.
  canvas.clipRRect(RRect.fromRectAndRadius(
    toImage.previewBounds,
    const Radius.circular(_previewCornerRadius) * toImage.scale,
  ));
  final paint = _strokeAnnotationPaint();
  for (final (a, b) in annotation.segments()) {
    canvas.drawLine(toImage.map(a), toImage.map(b), paint);
  }

  final picture = recorder.endRecording();
  final rendered = await picture.toImage(image.width, image.height);
  final byteData = await rendered.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  rendered.dispose();

  if (byteData == null) return '';
  final encoded = base64Encode(byteData.buffer.asUint8List());
  if (!screenshotFits(encoded)) {
    gameLogger.w(
      '_renderAnnotatedScreenshot: screenshot exceeds ${kMaxScreenshotB64Bytes}B '
      '(actual=${encoded.length}) — omitting screenshot',
    );
    return '';
  }
  return encoded;
}

class _SheetFrame extends StatelessWidget {
  final List<Widget> children;

  const _SheetFrame({required this.children});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: const Alignment(0.0, -1.0),
          radius: 1.2,
          colors: [kCosmicNebulaA.withValues(alpha: 0.6), kCosmicInk],
        ),
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: children,
            ),
          ),
        ),
      ),
    );
  }
}

class _SheetHeader extends StatelessWidget {
  const _SheetHeader();

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Center(
          child: Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'SEND FEEDBACK',
          style: GoogleFonts.ibmPlexMono(
            fontSize: 11,
            letterSpacing: 2.5,
            color: Colors.white.withValues(alpha: 0.65),
          ),
        ),
      ],
    );
  }
}

/// The square screenshot preview the player draws on or pans, with the
/// draw/pan toggle above it.
class _AnnotationCanvas extends StatefulWidget {
  final Key previewKey;
  final Uint8List screenshotBytes;
  final ScreenshotAnnotation annotation;
  final Size? imageSize;
  final bool unreadable;
  final bool drawMode;
  final VoidCallback onToggleMode;

  const _AnnotationCanvas({
    required this.previewKey,
    required this.screenshotBytes,
    required this.annotation,
    required this.imageSize,
    required this.unreadable,
    required this.drawMode,
    required this.onToggleMode,
  });

  @override
  State<_AnnotationCanvas> createState() => _AnnotationCanvasState();
}

class _AnnotationCanvasState extends State<_AnnotationCanvas> {
  @override
  Widget build(BuildContext context) {
    final drawMode = widget.drawMode;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        IconButton(
          icon: Icon(
            drawMode ? Icons.edit : Icons.pan_tool,
            color: drawMode ? kCosmicAccent : Colors.white.withValues(alpha: 0.6),
            size: 18,
          ),
          tooltip: drawMode ? 'Switch to pan mode' : 'Switch to draw mode',
          onPressed: widget.onToggleMode,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(),
        ),
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(_previewCornerRadius),
          child: AspectRatio(
            key: widget.previewKey,
            aspectRatio: 1,
            child: _buildPreview(),
          ),
        ),
      ],
    );
  }

  Widget? _buildPreview() {
    if (widget.unreadable) {
      return Center(
        child: Text(
          "The screenshot couldn't be loaded, so it won't be attached.",
          textAlign: TextAlign.center,
          style: GoogleFonts.ibmPlexMono(fontSize: 12, color: kCosmicWarning),
        ),
      );
    }
    final imageSize = widget.imageSize;
    if (imageSize == null) return null;
    final annotation = widget.annotation;
    return GestureDetector(
      onPanStart: (d) {
        if (widget.drawMode) {
          setState(() => annotation.startStroke(d.localPosition));
        }
      },
      onPanUpdate: (d) => setState(() {
        if (widget.drawMode) {
          annotation.extendStroke(d.localPosition);
        } else {
          annotation.panBy(d.delta);
        }
      }),
      onPanEnd: (_) {
        if (widget.drawMode) annotation.endStroke();
      },
      child: CustomPaint(
        foregroundPainter: _DrawPainter(annotation, imageSize),
        child: Transform.translate(
          offset: annotation.pan,
          child: Image.memory(widget.screenshotBytes, fit: BoxFit.contain),
        ),
      ),
    );
  }
}

class _TypePicker extends StatelessWidget {
  final String selected;
  final ValueChanged<String> onSelected;

  const _TypePicker({required this.selected, required this.onSelected});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        for (final (i, (label, type)) in [
          ('Bug', 'bug'),
          ('Feature', 'feature'),
          ('Other', 'other'),
        ].indexed) ...[
          if (i > 0) const SizedBox(width: 8),
          _TypeButton(
            label: label,
            selected: selected == type,
            onTap: () => onSelected(type),
          ),
        ],
      ],
    );
  }
}

class _DescriptionField extends StatelessWidget {
  final TextEditingController controller;
  final VoidCallback onChanged;

  const _DescriptionField({required this.controller, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      maxLines: 3,
      maxLength: kMaxFeedbackMessageLength,
      style: GoogleFonts.ibmPlexMono(fontSize: 13, color: Colors.white),
      decoration: InputDecoration(
        hintText: 'Describe the issue...',
        hintStyle: GoogleFonts.ibmPlexMono(
          fontSize: 13,
          color: Colors.white.withValues(alpha: 0.4),
        ),
        helperText: 'At least $kMinFeedbackMessageLength characters',
        helperStyle: GoogleFonts.ibmPlexMono(
          fontSize: 11,
          color: Colors.white.withValues(alpha: 0.5),
        ),
        filled: true,
        fillColor: Colors.white.withValues(alpha: 0.06),
        border: _unfocusedBorder,
        enabledBorder: _unfocusedBorder,
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: kCosmicAccent.withValues(alpha: 0.5)),
        ),
      ),
      onChanged: (_) => onChanged(),
    );
  }
}

/// The consent checkbox, naming what will be sent, and the privacy policy link.
class _PrivacyConsent extends StatefulWidget {
  final bool accepted;
  final ValueChanged<bool> onChanged;
  final bool attachScreenshot;
  final bool includeDevice;

  const _PrivacyConsent({
    required this.accepted,
    required this.onChanged,
    required this.attachScreenshot,
    required this.includeDevice,
  });

  @override
  State<_PrivacyConsent> createState() => _PrivacyConsentState();
}

class _PrivacyConsentState extends State<_PrivacyConsent> {
  bool _policyLinkCopied = false;

  String get _sentFieldsText {
    final fields = [
      'feedback type',
      'description',
      if (widget.attachScreenshot) 'annotated screenshot',
      'app version',
      'OS',
      if (widget.includeDevice) 'device model',
    ];
    return '${fields.sublist(0, fields.length - 1).join(', ')}, '
        'and ${fields.last}';
  }

  @override
  Widget build(BuildContext context) {
    final noteStyle = GoogleFonts.ibmPlexMono(
      fontSize: 11,
      color: Colors.white.withValues(alpha: 0.55),
    );
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Checkbox(
                value: widget.accepted,
                activeColor: kCosmicAccent,
                checkColor: kCosmicInk,
                onChanged: (value) => widget.onChanged(value!),
              ),
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    'Your $_sentFieldsText will be sent to our '
                    'server and filed as an issue on the public GitHub '
                    'repository github.com/$kFeedbackIssuesRepo, where it '
                    'stays until deleted. Do not include personal information. '
                    'If it cannot be sent right away it is kept on this device '
                    'for up to $kFeedbackQueueTtlDays days.',
                    style: noteStyle,
                  ),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Row(
            children: [
              Flexible(
                child: Text(
                  'Privacy policy: $kPrivacyPolicyUrl',
                  style: noteStyle,
                ),
              ),
              IconButton(
                icon: Icon(
                  _policyLinkCopied ? Icons.check : Icons.copy,
                  color: Colors.white.withValues(alpha: 0.6),
                  size: 18,
                ),
                tooltip: 'Copy privacy policy link',
                onPressed: () async {
                  await Clipboard.setData(
                    const ClipboardData(text: kPrivacyPolicyUrl),
                  );
                  if (mounted) setState(() => _policyLinkCopied = true);
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The submit error, the cooldown countdown, and the Submit button.
class _SubmitSection extends StatelessWidget {
  final String? error;
  final int cooldownSeconds;
  final bool submitting;
  final VoidCallback? onSubmit;

  const _SubmitSection({
    required this.error,
    required this.cooldownSeconds,
    required this.submitting,
    required this.onSubmit,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        if (error case final error?)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Center(
              child: Text(
                error,
                textAlign: TextAlign.center,
                style: GoogleFonts.ibmPlexMono(
                  fontSize: 12,
                  color: Colors.redAccent,
                ),
              ),
            ),
          ),
        if (cooldownSeconds > 0)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Center(
              child: Text(
                'Try again in $cooldownSeconds seconds',
                style: GoogleFonts.ibmPlexMono(
                  fontSize: 12,
                  color: Colors.white.withValues(alpha: 0.5),
                ),
              ),
            ),
          ),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton(
            onPressed: onSubmit,
            style: ElevatedButton.styleFrom(
              backgroundColor: kCosmicAccent,
              foregroundColor: kCosmicInk,
              disabledBackgroundColor: kCosmicAccent.withValues(alpha: 0.3),
              disabledForegroundColor: kCosmicInk.withValues(alpha: 0.5),
              padding: const EdgeInsets.symmetric(vertical: 16),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(100),
              ),
              textStyle: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.3,
              ),
            ),
            child: submitting
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2, color: kCosmicInk),
                  )
                : const Text('Submit'),
          ),
        ),
      ],
    );
  }
}

class _IncludeSwitch extends StatelessWidget {
  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;

  const _IncludeSwitch({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return SwitchListTile(
      title: Text(
        label,
        style: GoogleFonts.ibmPlexMono(
          fontSize: 12,
          color: Colors.white.withValues(alpha: 0.7),
        ),
      ),
      value: value,
      activeThumbColor: kCosmicAccent,
      onChanged: onChanged,
      contentPadding: EdgeInsets.zero,
      dense: true,
    );
  }
}

class _TypeButton extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _TypeButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: selected ? kCosmicAccent.withValues(alpha: 0.2) : Colors.white.withValues(alpha: 0.06),
            border: Border.all(
              color: selected ? kCosmicAccent : Colors.white.withValues(alpha: 0.1),
            ),
            borderRadius: BorderRadius.circular(10),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            style: GoogleFonts.ibmPlexMono(
              fontSize: 12,
              letterSpacing: 1,
              color: selected ? kCosmicAccent : Colors.white.withValues(alpha: 0.6),
            ),
          ),
        ),
      ),
    );
  }
}

const _previewCornerRadius = 12.0;

final _unfocusedBorder = OutlineInputBorder(
  borderRadius: BorderRadius.circular(12),
  borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.1)),
);

Paint _strokeAnnotationPaint() => Paint()
  ..color = Colors.red
  ..strokeWidth = 3.0
  ..strokeCap = StrokeCap.round
  ..style = PaintingStyle.stroke;

class _DrawPainter extends CustomPainter {
  final ScreenshotAnnotation annotation;
  final Size imageSize;
  _DrawPainter(this.annotation, this.imageSize);

  @override
  void paint(Canvas canvas, Size size) {
    // Clipped to the image: strokes beside it fall outside the sent screenshot.
    canvas.clipRect(annotation.shownImageRect(size, imageSize));
    final paint = _strokeAnnotationPaint();
    for (final (a, b) in annotation.segments()) {
      canvas.drawLine(a, b, paint);
    }
  }

  // The annotation is changed in place, so a rebuild may carry new strokes.
  @override
  bool shouldRepaint(covariant _DrawPainter oldDelegate) => true;
}
