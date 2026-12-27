/// Safety gates shared by theme pack import/export: ZIP structure inspection,
/// strict UTF-8 JSON, PNG integrity and Unicode name aliases. The same rules
/// were previously kept next to the pet pack format.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:image/image.dart' as image;

import 'theme_name_alias.dart';

part 'theme_archive_zip.dart';
part 'theme_archive_json.dart';
part 'theme_archive_png.dart';

const archiveJsonCap = 262144;
const archiveSheetByteCap = 8388608;
const archiveSheetSideCap = 4096;
const archiveSheetDecodedCap = 16777216;
const themeArchiveByteCap = 67108864;
const archiveExpandedCap = 67108864;
const archiveEntryCap = 256;
const archiveJsonDepthCap = 64;
const archivePngMetadataChunkCap = 1048576;
const archivePngMetadataTotalCap = 67108864;

class ThemeArchiveException implements Exception {
  const ThemeArchiveException(this.code, [this.path]);
  final String code;
  final String? path;

  @override
  String toString() => 'ThemeArchiveException($code${path == null ? '' : ': $path'})';
}

void _require(bool condition, String code, [String? path]) {
  if (!condition) throw ThemeArchiveException(code, path);
}
