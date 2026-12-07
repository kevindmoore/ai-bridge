import 'dart:convert';

import 'package:crypto/crypto.dart';

/// The sha256 of [bytes] as lowercase hex.
String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// A stable sha256 of a JSON-like value: map keys are sorted at every level,
/// so two values with the same content always hash the same. Used to bind
/// approvals and authorizations to the exact record they were given for.
String canonicalSha256(Object? value) =>
    sha256Hex(utf8.encode(jsonEncode(_sorted(value))));

Object? _sorted(Object? value) => value is Map
    ? {
        for (final key in value.keys.map((x) => '$x').toList()..sort())
          key: _sorted(value[key]),
      }
    : value is List
    ? value.map(_sorted).toList()
    : value;
