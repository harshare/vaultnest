import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:vault/src/rust/api/documents.dart';

/// What is printed across a copy, such as "For tenancy application, 22 Dec
/// 2026", or null without a [purpose].
String? stampText(String purpose, DateTime day) {
  final text =
      purpose.trim().replaceFirst(RegExp(r'^for\s+', caseSensitive: false), '');
  if (text.isEmpty || text.toLowerCase() == 'for') return null;
  // The month as a word, so that it can't be read in two ways.
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return 'For $text, ${day.day} ${months[day.month - 1]} ${day.year}';
}

const _fontSize = 96.0;

/// Wider pictures than this can't be drawn on every phone.
const _maxWidth = 4000.0;

/// Draws [text] for Rust to print. It is drawn here because the phone has
/// fonts for every script, and Rust has none.
Future<StampPicture> drawStamp(String text) async {
  TextPainter layout(double size) => TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontSize: size,
            fontWeight: FontWeight.w600,
            color: const Color(0xFFFFFFFF),
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();

  var painter = layout(_fontSize);
  if (painter.width > _maxWidth) {
    final size = _fontSize * _maxWidth / painter.width;
    painter.dispose();
    painter = layout(size);
  }
  final recorder = ui.PictureRecorder();
  painter.paint(Canvas(recorder), Offset.zero);
  final width = painter.width.ceil();
  final height = painter.height.ceil();
  painter.dispose();
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  final pixels = (await image.toByteData())!;
  image.dispose();
  final opacity = Uint8List(width * height);
  for (var i = 0; i < opacity.length; i++) {
    opacity[i] = pixels.getUint8(i * 4 + 3);
  }
  return StampPicture(width: width, height: height, opacity: opacity);
}
