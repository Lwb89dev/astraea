/// What an import did, so the user can be told plainly instead of just being
/// given a number.
class ImportSummary {
  const ImportSummary({
    this.added = 0,
    this.alreadyPresent = 0,
    this.recurrencesSimplified = 0,
  });

  /// Events written to the calendar.
  final int added;

  /// Events that were already here (imported before, edited or deleted since)
  /// and were left exactly as they are.
  final int alreadyPresent;

  /// Added events whose recurrence rule Astraea cannot expand (such as every
  /// Monday and Wednesday), so they were imported as a single event on their
  /// first date rather than with the wrong dates.
  final int recurrencesSimplified;

  int get total => added + alreadyPresent;

  /// Sums two summaries, e.g. several calendars imported in one go.
  ImportSummary operator +(ImportSummary other) => ImportSummary(
    added: added + other.added,
    alreadyPresent: alreadyPresent + other.alreadyPresent,
    recurrencesSimplified: recurrencesSimplified + other.recurrencesSimplified,
  );

  @override
  bool operator ==(Object other) =>
      other is ImportSummary &&
      other.added == added &&
      other.alreadyPresent == alreadyPresent &&
      other.recurrencesSimplified == recurrencesSimplified;

  @override
  int get hashCode => Object.hash(added, alreadyPresent, recurrencesSimplified);

  @override
  String toString() =>
      'ImportSummary(added: $added, alreadyPresent: $alreadyPresent, '
      'recurrencesSimplified: $recurrencesSimplified)';
}
