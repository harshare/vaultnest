import 'package:material_ui/material_ui.dart';

/// Kinds of documents, as in `scan/src/recognise/kind.rs` and in the order the list shows them.
enum DocumentType {
  passport('passport', 'Passport', 'Passports', Icons.menu_book_outlined),
  nationalId(
    'national id',
    'National ID',
    'National IDs',
    Icons.badge_outlined,
  ),
  drivingLicence(
    'driving licence',
    'Driving licence',
    'Driving licences',
    Icons.directions_car_outlined,
  ),
  residencePermit(
    'residence permit visa',
    'Residence permit or visa',
    'Residence permits and visas',
    Icons.public,
  ),
  insurance(
    'insurance',
    'Insurance',
    'Insurance',
    Icons.health_and_safety_outlined,
  ),
  vehicle(
    'vehicle',
    'Vehicle document',
    'Vehicle documents',
    Icons.commute_outlined,
  ),
  receipt(
    'warranty receipt',
    'Warranty or receipt',
    'Warranties and receipts',
    Icons.receipt_long_outlined,
  ),
  other('other', 'Other', 'Other', Icons.description_outlined);

  const DocumentType(this.stored, this.label, this.plural, this.icon);

  /// How it is stored in the vault. These words also find the document, so
  /// they must never change.
  final String stored;
  final String label;
  final String plural;
  final IconData icon;

  /// Whether it is about a person, who has a nationality and a date of birth.
  bool get isPersonal => switch (this) {
        passport || nationalId || drivingLicence || residencePermit => true,
        insurance || vehicle || receipt || other => false,
      };

  /// What is stored for a document that still has to be recognised.
  static const String unknown = '';

  /// The opposite of [stored]. A type from a newer version is [other].
  static DocumentType of(String? stored) =>
      values.where((type) => type.stored == stored).firstOrNull ?? other;
}
