import 'package:vault/src/rust/api/documents.dart';

/// Changes to what is known about a document. The generated class can't be
/// copied with changes.
extension DocumentDetailsChanges on DocumentDetails {
  /// With the given values in place of the present ones. A null leaves the
  /// present one.
  DocumentDetails copyWith({
    int? birthDate,
    int? issueDate,
    int? expiryDate,
    List<DateQuestion>? dateQuestions,
    bool? unchecked,
  }) =>
      DocumentDetails(
        docType: docType,
        holder: holder,
        number: number,
        nationality: nationality,
        birthDate: birthDate ?? this.birthDate,
        issueDate: issueDate ?? this.issueDate,
        expiryDate: expiryDate ?? this.expiryDate,
        dateQuestions: dateQuestions ?? this.dateQuestions,
        unchecked: unchecked ?? this.unchecked,
      );

  /// With every unclear date filled in, now that the user said how to read
  /// them. A document writes all of its dates the same way.
  DocumentDetails withDates({required bool dayFirst}) {
    int? answer(DateField field) {
      final question = dateQuestions.where((q) => q.field == field).firstOrNull;
      return dayFirst ? question?.dayFirst : question?.monthFirst;
    }

    return copyWith(
      birthDate: answer(DateField.birth),
      issueDate: answer(DateField.issue),
      expiryDate: answer(DateField.expiry),
      dateQuestions: const [],
    );
  }
}
