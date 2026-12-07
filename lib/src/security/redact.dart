final _patterns = <RegExp>[
  // Bearer tokens and OAuth artefacts.
  RegExp(r'(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}', caseSensitive: false),
  RegExp(r'((?:access|refresh)_token["=:\s]+)[A-Za-z0-9._~+/=-]{8,}'),
  RegExp(r'((?:code|code_verifier|client_secret|passphrase)=)[^&\s]+'),
  // Provider API keys.
  RegExp(r'()sk-ant-[A-Za-z0-9_-]{10,}'),
  RegExp(r'()sk-(?:proj-)?[A-Za-z0-9_-]{20,}'),
  RegExp(r'()gh[pousr]_[A-Za-z0-9]{20,}'),
  RegExp(r'()eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'),
];

/// Removes tokens and API keys from text before it is logged or returned.
String redact(String input) {
  var out = input;
  for (final p in _patterns) {
    out = out.replaceAllMapped(p, (m) => '${m[1]}[REDACTED]');
  }
  return out;
}
