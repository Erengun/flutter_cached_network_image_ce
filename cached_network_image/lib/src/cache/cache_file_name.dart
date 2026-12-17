import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Builds the relative file name under which the entry for [key] is stored.
///
/// The name is the SHA-256 of [key] in hex, followed by [fileExtension].
/// Entries stored by earlier versions keep the name recorded in their
/// metadata, so they still load.
String cacheFileName(String key, String fileExtension) {
  final hash = sha256.convert(utf8.encode(key)).toString();
  return '$hash.$fileExtension';
}
