/// The version of one recorded independent review, and the comparison callers are held to.
///
/// A review is identified by the `at` stamp of the stored review. The claim that fenced the review carries the same
/// stamp for reviews recorded now; reviews recorded before the two were unified carry a slightly later stamp on the
/// claim (`reviewed.at`), which is still the same review and is therefore accepted as an alias. Nothing else matches:
/// a version from an earlier review, a truncated time or a made-up value is reported as exactly that.
class ReviewVersionCheck {
  ReviewVersionCheck(this.ok, this.problem, this.current);
  final bool ok;
  final String? problem;
  final String? current;
}

ReviewVersionCheck checkReviewVersion({
  required String? supplied,
  required Map<String, Object?> review,
  required Map<String, Object?> claim,
  String parameter = 'expected_review_at',
}) {
  final stored = review['at'] is String ? review['at'] as String : null;
  if (stored == null) {
    return ReviewVersionCheck(false, 'This execution has no recorded independent review to bind to (review status ${review['status']}).', null);
  }
  final reviewed = claim['reviewed'] as Map?;
  final alias = claim['state'] == 'reviewed' && reviewed != null && reviewed['status'] == review['status'] && reviewed['at'] is String ? reviewed['at'] as String : null;
  final given = supplied?.trim() ?? '';
  if (given.isEmpty) {
    return ReviewVersionCheck(false, '$parameter is required and was not supplied. The stored independent review is version $stored; send exactly that value.', stored);
  }
  if (given == stored || given == alias) return ReviewVersionCheck(true, null, stored);
  final earlier = [
    for (final h in (claim['history'] as List? ?? const []).whereType<Map>())
      if ('${h['event']}'.startsWith('review recorded') && h['at'] is String) h['at'] as String,
  ];
  final superseded = earlier.contains(given) && given != stored;
  return ReviewVersionCheck(
    false,
    superseded
        ? '$parameter $given identifies an earlier review that a later review superseded. The stored independent review is version $stored.'
        : '$parameter $given does not identify the stored independent review of this execution (version $stored). Send the stored value exactly, with its full fractional seconds.',
    stored,
  );
}
