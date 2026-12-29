import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'data_package_models.dart';

const int _cs2PackagePasswordXorKey = 73;
const List<int> _obfuscatedCs2PackagePassword = [
  14,
  59,
  44,
  39,
  40,
  45,
  44,
  1,
  44,
  37,
  57,
  44,
  59,
  100,
  10,
  26,
  123,
  25,
  34,
  46,
];
final String _cs2PackagePassword = String.fromCharCodes(
  _obfuscatedCs2PackagePassword
      .map((value) => value ^ _cs2PackagePasswordXorKey),
);
final List<int> _cs2PackageIntegrityKey =
    sha256.convert(utf8.encode(_cs2PackagePassword)).bytes;

const int exportArchiveCompressionLevel = DeflateLevel.bestCompression;
const Set<String> alreadyCompressedArchiveExtensions = {
  '.jpg',
  '.jpeg',
  '.png',
  '.gif',
  '.webp',
  '.heic',
  '.heif',
  '.mp4',
  '.mov',
  '.m4v',
  '.avi',
  '.mkv',
  '.webm',
};

const Set<String> trackedImageExtensions = {
  '.jpg',
  '.jpeg',
  '.jfif',
  '.png',
  '.gif',
  '.webp',
  '.bmp',
  '.svg',
  '.heic',
  '.heif',
  '.avif',
};

const Set<String> trackedVideoExtensions = {
  '.mp4',
  '.mov',
  '.m4v',
  '.avi',
  '.mkv',
  '.webm',
  '.wmv',
  '.flv',
  '.ts',
  '.3gp',
};

const Set<String> trackedMediaExtensions = {
  ...trackedImageExtensions,
  ...trackedVideoExtensions,
};

bool isTrackedExistingMediaPath(String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) return false;
  final extension = p.extension(trimmed).toLowerCase();
  return trackedMediaExtensions.contains(extension) &&
      File(trimmed).existsSync();
}

String formatPackageBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  double size = bytes.toDouble();
  var unitIndex = -1;
  while (size >= 1024 && unitIndex < units.length - 1) {
    size /= 1024;
    unitIndex++;
  }
  final fractionDigits = size >= 100 ? 0 : 1;
  return '${size.toStringAsFixed(fractionDigits)} ${units[unitIndex]}';
}

int compressionLevelForArchiveEntry(String filePath) {
  final extension = p.extension(filePath).toLowerCase();
  if (alreadyCompressedArchiveExtensions.contains(extension)) {
    return DeflateLevel.none;
  }
  return exportArchiveCompressionLevel;
}

Object? canonicalizePackageJsonValue(Object? value) {
  if (value is Map) {
    final entries = value.entries.toList()
      ..sort((a, b) => a.key.toString().compareTo(b.key.toString()));
    final normalized = <String, Object?>{};
    for (final entry in entries) {
      normalized[entry.key.toString()] =
          canonicalizePackageJsonValue(entry.value);
    }
    return normalized;
  }
  if (value is List) {
    return value.map(canonicalizePackageJsonValue).toList(growable: false);
  }
  return value;
}

String sha256BytesHex(List<int> bytes) {
  return sha256.convert(bytes).toString();
}

Future<String> sha256FileHex(String localPath) async {
  final normalized = localPath.trim();
  if (normalized.isEmpty) return '';
  final file = File(normalized);
  if (!await file.exists()) return '';
  return sha256BytesHex(await file.readAsBytes());
}

String computePackageContentHmac({
  required int schemaVersion,
  required String packageType,
  required int createdAtMs,
  required List<Map<String, dynamic>> files,
}) {
  final canonical = canonicalizePackageJsonValue({
    'manifestVersion': packageManifestVersion,
    'schemaVersion': schemaVersion,
    'packageType': packageType,
    'createdAt': createdAtMs,
    'files': files,
  });
  final encoded = utf8.encode(jsonEncode(canonical));
  return Hmac(sha256, _cs2PackageIntegrityKey).convert(encoded).toString();
}

Future<T> withOpenedCs2PackageArchive<T>(
  String filePath,
  Future<T> Function(Archive? archive) action,
) async {
  if (filePath.trim().isEmpty || !File(filePath).existsSync()) {
    return await action(null);
  }
  InputFileStream? openedInput;
  Archive? openedArchive;
  for (final password in [_cs2PackagePassword, null]) {
    InputFileStream? input;
    try {
      input = InputFileStream(filePath);
      openedArchive = ZipDecoder().decodeStream(input, password: password);
      openedInput = input;
      break;
    } catch (_) {
      input?.closeSync();
    }
  }
  try {
    return await action(openedArchive);
  } finally {
    openedArchive?.clearSync();
    openedInput?.closeSync();
  }
}

String normalizePackageArchivePath(String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) return '';
  final segments = trimmed
      .replaceAll('\\', '/')
      .split('/')
      .where((segment) => segment.isNotEmpty && segment != '.')
      .toList(growable: false);
  return segments.join('/');
}

// 按四级回退规则从归档候选中匹配目标路径或文件名
T? resolveArchivePathCandidate<T>(
  String rawPath,
  Iterable<T> candidates,
  String Function(T item) keyOf, {
  bool matchRawBasename = false,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) return null;
  final targetBase = extractArchiveFileNameFromPackagePath(trimmed);
  if (targetBase.isEmpty) return null;
  final trimmedNorm = normalizePackageArchivePath(trimmed);
  final trimmedNormLower = trimmedNorm.toLowerCase();
  final targetLower = targetBase.toLowerCase();

  T? normalizedFullPathMatch;
  T? exactFileNameMatch;
  T? exactBasenameMatch;
  T? caseInsensitiveMatch;
  var caseInsensitiveCount = 0;

  for (final candidate in candidates) {
    final name = keyOf(candidate);
    if (name == trimmed) return candidate;
    final nameNorm = normalizePackageArchivePath(name);
    if (normalizedFullPathMatch == null &&
        trimmedNorm.isNotEmpty &&
        nameNorm == trimmedNorm) {
      normalizedFullPathMatch = candidate;
    }
    if (exactFileNameMatch == null &&
        (name == targetBase || nameNorm == targetBase)) {
      exactFileNameMatch = candidate;
    }
    final nameBase = extractArchiveFileNameFromPackagePath(name);
    if (exactBasenameMatch == null &&
        (nameBase == targetBase ||
            (matchRawBasename &&
                (nameBase == trimmed || p.basename(name) == trimmed)))) {
      exactBasenameMatch = candidate;
    }
    final nameLower = name.toLowerCase();
    final nameNormLower = nameNorm.toLowerCase();
    final nameBaseLower = nameBase.toLowerCase();
    if ((trimmedNormLower.isNotEmpty && nameNormLower == trimmedNormLower) ||
        nameLower == targetLower ||
        nameBaseLower == targetLower) {
      if (caseInsensitiveCount == 0) {
        caseInsensitiveMatch = candidate;
      }
      caseInsensitiveCount++;
    }
  }

  if (normalizedFullPathMatch != null) return normalizedFullPathMatch;
  if (exactFileNameMatch != null) return exactFileNameMatch;
  if (exactBasenameMatch != null) return exactBasenameMatch;
  // 仅当大小写无关候选唯一时才回退，防止同包大小写并存时随机命中
  return caseInsensitiveCount == 1 ? caseInsensitiveMatch : null;
}

ArchiveFile? findArchiveFileByNameOrBasename(Archive archive, String fileName) {
  final trimmed = fileName.trim();
  if (trimmed.isEmpty) return null;
  final direct = archive.find(trimmed);
  if (direct != null && direct.isFile) {
    return direct;
  }
  return resolveArchivePathCandidate<ArchiveFile>(
    trimmed,
    archive.where((entry) => entry.isFile),
    (entry) => entry.name,
    matchRawBasename: true,
  );
}

String extractArchiveFileNameFromPackagePath(String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) return '';
  final lastSegment = trimmed.replaceAll('\\', '/').split('/').last.trim();
  if (lastSegment.isEmpty || lastSegment == '.' || lastSegment == '..') {
    return '';
  }
  return lastSegment;
}

({ArchiveFile archiveFile, List<int> bytes})? extractValidatedArchiveMediaEntry(
  Archive archive,
  String lookupPath, {
  int? expectedSizeBytes,
  String? expectedSha256,
}) {
  final archiveFile = findArchiveFileByNameOrBasename(
    archive,
    lookupPath.trim(),
  );
  if (archiveFile == null ||
      !archiveFile.isFile ||
      archiveFile.size < 0 ||
      archiveFile.size > maxImportPackageEntrySizeBytes) {
    return null;
  }
  final bytes = archiveFile.content;
  if (expectedSizeBytes != null && expectedSizeBytes != bytes.length) {
    return null;
  }
  if (expectedSha256 != null &&
      expectedSha256.isNotEmpty &&
      sha256BytesHex(bytes) != expectedSha256) {
    return null;
  }
  return (archiveFile: archiveFile, bytes: bytes);
}

Future<List<int>?> readPackageMediaBytesFromArchive({
  required String packageFilePath,
  required String packageMediaPath,
  String? expectedSha256,
  int? expectedSizeBytes,
}) async {
  final fileName = extractArchiveFileNameFromPackagePath(packageMediaPath);
  if (fileName.isEmpty) return null;
  final extension = p.extension(fileName).toLowerCase();
  if (!trackedMediaExtensions.contains(extension)) {
    return null;
  }

  return withOpenedCs2PackageArchive(packageFilePath, (archive) async {
    if (archive == null) return null;
    return extractValidatedArchiveMediaEntry(
      archive,
      packageMediaPath,
      expectedSizeBytes: expectedSizeBytes,
      expectedSha256: expectedSha256,
    )?.bytes;
  });
}

int _tempArchiveBuildSeq = 0;

Future<String> buildPackageArchiveToTemp({
  required ExportBundle bundle,
  required int schemaVersion,
  required String packageType,
  required String tempDirPrefix,
  required String zipFilePrefix,
}) async {
  final tempDir = await getTemporaryDirectory();
  final token =
      '${DateTime.now().microsecondsSinceEpoch}_${++_tempArchiveBuildSeq}';
  final exportDirPath = p.join(tempDir.path, '${tempDirPrefix}_$token');
  final zipPath = p.join(tempDir.path, '${zipFilePrefix}_$token.cs2pkg');
  try {
    await compute(
      packageFilesInIsolate,
      PackageParams(
        exportDirPath: exportDirPath,
        zipPath: zipPath,
        jsonData: jsonEncode(bundle.toJson()),
        filesToCopy: bundle.filesToZip.toList(),
        schemaVersion: schemaVersion,
        packageType: packageType,
        archiveNameBySourcePath: bundle.archiveNameBySourcePath,
      ),
    );
    return zipPath;
  } catch (_) {
    try {
      final zipFile = File(zipPath);
      if (await zipFile.exists()) {
        await zipFile.delete();
      }
    } catch (_) {}
    rethrow;
  } finally {
    await cleanupPackageExportDir(exportDirPath);
  }
}

Future<void> cleanupPackageExportDir(String exportDirPath) async {
  final exportDir = Directory(exportDirPath);
  try {
    if (await exportDir.exists()) {
      await exportDir.delete(recursive: true);
    }
  } catch (_) {}
}

void _addFileToZipEncoder(
  ZipEncoder zipEncoder,
  File file,
  String archiveName,
  int level, {
  void Function(String archiveName)? onEntryStreamOpened,
}) {
  FileHandle? inputHandle;
  InputFileStream? fileStream;
  try {
    inputHandle = FileHandle(file.path);
    fileStream = InputFileStream.withFileHandle(inputHandle);
    onEntryStreamOpened?.call(archiveName);
    final normalizedName = p.posix.fromUri(p.toUri(archiveName));
    final archiveFile = ArchiveFile.stream(normalizedName, fileStream);
    archiveFile.lastModTime =
        file.lastModifiedSync().millisecondsSinceEpoch ~/ 1000;
    archiveFile.mode = file.statSync().mode;
    zipEncoder.add(archiveFile, level: level);
  } finally {
    try {
      fileStream?.closeSync();
    } catch (_) {}
    try {
      inputHandle?.closeSync();
    } catch (_) {}
  }
}

// 在独立 isolate 中复制媒体、计算哈希签名并生成加密 .cs2pkg 归档
Future<void> packageFilesInIsolate(PackageParams params) =>
    _packageFilesInternal(params);

@visibleForTesting
Future<void> packageFilesForTest(
  PackageParams params, {
  void Function(String archiveName)? onEntryStreamOpenedForTest,
  void Function()? onBeforeEndEncodeForTest,
}) =>
    _packageFilesInternal(
      params,
      onEntryStreamOpenedForTest: onEntryStreamOpenedForTest,
      onBeforeEndEncodeForTest: onBeforeEndEncodeForTest,
    );

Future<void> _packageFilesInternal(
  PackageParams params, {
  void Function(String archiveName)? onEntryStreamOpenedForTest,
  void Function()? onBeforeEndEncodeForTest,
}) async {
  final exportDir = Directory(params.exportDirPath);
  final createdAtMs = DateTime.now().millisecondsSinceEpoch;
  FileHandle? outputHandle;
  OutputFileStream? outputStream;
  var succeeded = false;

  try {
    if (exportDir.existsSync()) exportDir.deleteSync(recursive: true);
    exportDir.createSync(recursive: true);

    final jsonFile = File(p.join(exportDir.path, packageDataFileName));
    jsonFile.writeAsStringSync(params.jsonData);

    final uniqueEntries = <({String sourcePath, String archiveName})>[];
    final seenArchiveNamesLower = <String>{
      packageDataFileName.toLowerCase(),
      packageManifestFileName.toLowerCase(),
    };
    for (final filePath in params.filesToCopy) {
      final file = File(filePath);
      if (!file.existsSync()) continue;
      final rawArchiveName =
          params.archiveNameBySourcePath[filePath] ?? p.basename(filePath);
      final archiveName = extractArchiveFileNameFromPackagePath(rawArchiveName);
      final archiveKey = archiveName.toLowerCase();
      if (archiveName.isEmpty || !seenArchiveNamesLower.add(archiveKey)) {
        continue;
      }
      uniqueEntries.add((sourcePath: filePath, archiveName: archiveName));
    }

    for (final entry in uniqueEntries) {
      File(entry.sourcePath)
          .copySync(p.join(exportDir.path, entry.archiveName));
    }

    final manifestFiles = <Map<String, dynamic>>[];
    final stagedFiles = <File>[
      jsonFile,
      for (final entry in uniqueEntries)
        File(p.join(exportDir.path, entry.archiveName)),
    ]..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final stagedFile in stagedFiles) {
      final bytes = stagedFile.readAsBytesSync();
      final archiveName = p.basename(stagedFile.path);
      manifestFiles.add({
        'path': archiveName,
        'kind': archiveName == packageDataFileName ? 'data' : 'media',
        'sizeBytes': bytes.length,
        'sha256': sha256BytesHex(bytes),
      });
    }

    final manifest = PackageManifestData(
      manifestVersion: packageManifestVersion,
      schemaVersion: params.schemaVersion,
      packageType: params.packageType,
      createdAt: createdAtMs,
      files: manifestFiles
          .map((raw) => PackageManifestFileEntry.fromJson(raw))
          .toList(growable: false),
      contentHmac: computePackageContentHmac(
        schemaVersion: params.schemaVersion,
        packageType: params.packageType,
        createdAtMs: createdAtMs,
        files: manifestFiles,
      ),
    );
    final manifestJson =
        jsonEncode(canonicalizePackageJsonValue(manifest.toJson()));

    // 显式管理底层流与句柄，避免 ZipFileEncoder 异常时吞错或漏关 RandomAccessFile
    outputHandle = FileHandle(params.zipPath, mode: FileAccess.write);
    outputStream = OutputFileStream.withFileHandle(outputHandle);
    final zipEncoder = ZipEncoder(password: _cs2PackagePassword);
    zipEncoder.startEncode(outputStream, level: exportArchiveCompressionLevel);
    _addFileToZipEncoder(
      zipEncoder,
      jsonFile,
      packageDataFileName,
      exportArchiveCompressionLevel,
      onEntryStreamOpened: onEntryStreamOpenedForTest,
    );
    zipEncoder.add(ArchiveFile.string(packageManifestFileName, manifestJson));
    for (final entry in uniqueEntries) {
      final archivedFile = File(p.join(exportDir.path, entry.archiveName));
      if (!archivedFile.existsSync()) continue;
      _addFileToZipEncoder(
        zipEncoder,
        archivedFile,
        entry.archiveName,
        compressionLevelForArchiveEntry(entry.sourcePath),
        onEntryStreamOpened: onEntryStreamOpenedForTest,
      );
    }
    onBeforeEndEncodeForTest?.call();
    zipEncoder.endEncode();
    outputStream.closeSync();
    outputStream = null;
    outputHandle = null;
    succeeded = true;
  } finally {
    if (outputStream != null) {
      try {
        outputStream.closeSync();
      } catch (_) {}
    }
    if (outputHandle != null) {
      try {
        outputHandle.closeSync();
      } catch (_) {}
    }
    if (!succeeded) {
      final zipFile = File(params.zipPath);
      try {
        if (zipFile.existsSync()) {
          zipFile.deleteSync();
        }
      } catch (_) {}
    }
    final normalizedExportDir = p.normalize(exportDir.path);
    final normalizedZipPath = p.normalize(params.zipPath);
    if (!p.isWithin(normalizedExportDir, normalizedZipPath) &&
        !p.equals(normalizedExportDir, normalizedZipPath) &&
        exportDir.existsSync()) {
      try {
        exportDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}
