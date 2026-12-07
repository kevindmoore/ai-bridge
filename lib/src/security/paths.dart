import 'dart:io';

class PathDeniedException implements Exception {
  PathDeniedException(this.message);
  final String message;
  @override
  String toString() => message;
}

final _secretPatterns = <RegExp>[
  RegExp(r'(^|/)\.env(\..*)?$'),
  RegExp(r'(^|/)env/'),
  RegExp(r'(^|/)\.git/'),
  RegExp(r'(^|/)\.ssh/'),
  RegExp(r'\.(pem|key|p8|p12|pfx|jks|keystore|mobileprovision)$'),
  RegExp(r'(^|/)(id_rsa|id_ed25519)[^/]*$'),
  RegExp(
    r'(credentials?|secrets?|service[-_]?account)[^/]*\.(json|ya?ml|txt|plist)$',
    caseSensitive: false,
  ),
  RegExp(r'(^|/)google-services\.json$'),
  RegExp(r'(^|/)GoogleService-Info\.plist$'),
];

/// True when a project-relative path looks like it holds credentials.
bool looksSecret(String relativePath) =>
    _secretPatterns.any((p) => p.hasMatch(relativePath));

/// Resolves [relative] inside [root] and returns the canonical absolute path.
///
/// Rejects absolute paths, `..` escapes, symlinks that leave the project and
/// files that look like credentials.
String resolveInside(String root, String relative) {
  if (relative.isEmpty ||
      relative.startsWith('/') ||
      relative.contains('\u0000')) {
    throw PathDeniedException('Path "$relative" must be project-relative.');
  }
  final segments = relative.split('/');
  if (segments.contains('..')) {
    throw PathDeniedException('Path "$relative" may not contain "..".');
  }
  if (looksSecret(relative)) {
    throw PathDeniedException(
      'Path "$relative" looks like a credentials file and is never read.',
    );
  }
  final joined = '$root/$relative';
  final type = FileSystemEntity.typeSync(joined);
  if (type == FileSystemEntityType.notFound) return joined;
  final canonical = File(joined).resolveSymbolicLinksSync();
  if (canonical != root && !canonical.startsWith('$root/')) {
    throw PathDeniedException('Path "$relative" resolves outside the project.');
  }
  final target = canonical == root ? '' : canonical.substring(root.length + 1);
  if (looksSecret(target)) {
    throw PathDeniedException(
      'Path "$relative" resolves to a credentials file and is never read.',
    );
  }
  return canonical;
}
