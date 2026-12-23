import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:vault/src/rust/api/documents.dart';

/// What a copy of a document hides: black boxes, and pages that are left out.
@immutable
class Redactions {
  const Redactions({
    this.drawn = const [],
    this.accepted = const {},
    this.leftOut = const {},
  });

  /// Boxes the user drew.
  final List<DrawnBox> drawn;

  /// Suggestions the user took. They stay even if they are no longer
  /// suggested.
  final Set<SensitiveArea> accepted;

  /// Pages that aren't in the copy.
  final Set<int> leftOut;

  bool get hasBoxes => drawn.isNotEmpty || accepted.isNotEmpty;

  bool get isEmpty => !hasBoxes && leftOut.isEmpty;

  /// Everything that is black on [page], from 0 to 1 of its size.
  List<Rect> boxesOn(int page) => [
        for (final box in drawn)
          if (box.page == page) box.rect,
        for (final area in accepted)
          if (area.page == page) area.rect,
      ];

  Redactions draw(DrawnBox box) => _with(drawn: [...drawn, box]);

  Redactions erase(DrawnBox box) =>
      _with(drawn: [...drawn.where((b) => b != box)]);

  Redactions accept(Iterable<SensitiveArea> areas) =>
      _with(accepted: {...accepted, ...areas});

  Redactions dismiss(Iterable<SensitiveArea> areas) =>
      _with(accepted: accepted.difference(areas.toSet()));

  Redactions include(int page, {required bool included}) => _with(
        leftOut: included ? leftOut.difference({page}) : {...leftOut, page},
      );

  Redactions _with({
    List<DrawnBox>? drawn,
    Set<SensitiveArea>? accepted,
    Set<int>? leftOut,
  }) =>
      Redactions(
        drawn: drawn ?? this.drawn,
        accepted: accepted ?? this.accepted,
        leftOut: leftOut ?? this.leftOut,
      );
}

/// A box on a page, from 0 to 1 of the page's size.
@immutable
class DrawnBox {
  const DrawnBox(this.page, this.rect);

  final int page;
  final Rect rect;

  @override
  bool operator ==(Object other) =>
      other is DrawnBox && other.page == page && other.rect == rect;

  @override
  int get hashCode => Object.hash(page, rect);
}

extension SensitiveAreaRect on SensitiveArea {
  Rect get rect => Rect.fromLTRB(area.left, area.top, area.right, area.bottom);
}

extension SensitiveKindLabel on SensitiveKind {
  String get label => switch (this) {
        SensitiveKind.number => 'Document number',
        SensitiveKind.machineReadable => 'Machine-readable lines',
        SensitiveKind.birth => 'Date of birth',
        SensitiveKind.signature => 'Signature',
      };
}

/// For Rust.
extension RectArea on Rect {
  PageArea get area =>
      PageArea(left: left, top: top, right: right, bottom: bottom);
}
