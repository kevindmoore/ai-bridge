/// Comparison of one failing test's complete error text with the texts the same test failed with in retained baseline runs.
///
/// It is EXACT and nothing else: the current text matches only when a retained baseline text is identical, character for
/// character. No value is ever treated as harmless because it looks like a timestamp, digest, id or path, and variation between
/// baseline runs proves nothing about what a current difference means (an expected value can be fixed while the actual value
/// varies, and a different actual value is precisely the defect a baseline must not hide). Any difference is a mismatch and the
/// failure stays unverified.
library;

/// Whether [current] is identical to one of [baselines].
bool failureTextMatchesBaseline(String current, List<String> baselines) =>
    baselines.contains(current);

/// Why [current] does not match, for the refusal message.
String failureTextMismatchReason(String current, List<String> baselines) =>
    baselines.isEmpty
    ? 'The test has no retained baseline text.'
    : 'The complete error text differs from every retained baseline text; only an identical text matches.';
