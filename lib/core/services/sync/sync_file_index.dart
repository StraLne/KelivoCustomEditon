import 'dart:convert';
import 'dart:io';

final class SyncFileIndexEntry {
  const SyncFileIndexEntry({
    required this.path,
    required this.size,
    required this.mtimeMs,
    required this.objectKey,
    required this.version,
  });

  final String path;
  final int size;
  final int mtimeMs;
  final String objectKey;
  final int version;

  Map<String, Object?> toJson() => <String, Object?>{
    'size': size,
    'mtime_ms': mtimeMs,
    'object': objectKey,
    'version': version,
  };

  static SyncFileIndexEntry fromJson(String path, Object? raw) {
    if (raw is! Map) throw const FormatException('file_index_entry');
    final size = raw['size'];
    final mtimeMs = raw['mtime_ms'];
    final objectKey = raw['object'];
    final version = raw['version'];
    if (size is! int ||
        mtimeMs is! int ||
        objectKey is! String ||
        version is! int) {
      throw const FormatException('file_index_entry');
    }
    return SyncFileIndexEntry(
      path: path,
      size: size,
      mtimeMs: mtimeMs,
      objectKey: objectKey,
      version: version,
    );
  }
}

final class SyncFileDeletion {
  const SyncFileDeletion({
    required this.path,
    required this.deletedAtMs,
    required this.version,
    this.objectKey,
  });

  final String path;
  final int deletedAtMs;
  final int version;
  final String? objectKey;

  Map<String, Object?> toJson() => <String, Object?>{
    'deleted_at_ms': deletedAtMs,
    'version': version,
    'object': objectKey,
  };

  static SyncFileDeletion fromJson(String path, Object? raw) {
    if (raw is! Map) throw const FormatException('file_deletion');
    final deletedAtMs = raw['deleted_at_ms'];
    final version = raw['version'];
    final objectKey = raw['object'];
    if (deletedAtMs is! int ||
        version is! int ||
        (objectKey != null && objectKey is! String)) {
      throw const FormatException('file_deletion');
    }
    return SyncFileDeletion(
      path: path,
      deletedAtMs: deletedAtMs,
      version: version,
      objectKey: objectKey as String?,
    );
  }
}

final class SyncFileSkip {
  const SyncFileSkip({
    required this.path,
    required this.reason,
    required this.atMs,
  });

  final String path;
  final String reason;
  final int atMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'reason': reason,
    'at_ms': atMs,
  };

  static SyncFileSkip fromJson(String path, Object? raw) {
    if (raw is! Map) throw const FormatException('file_skip');
    final reason = raw['reason'];
    final atMs = raw['at_ms'];
    if (reason is! String || atMs is! int) {
      throw const FormatException('file_skip');
    }
    return SyncFileSkip(path: path, reason: reason, atMs: atMs);
  }
}

final class SyncFileIndex {
  SyncFileIndex({
    this.formatVersion = currentFormatVersion,
    this.version = 0,
    Map<String, SyncFileIndexEntry>? files,
    Map<String, SyncFileDeletion>? deletions,
    Map<String, SyncFileSkip>? skipped,
  }) : files = files ?? <String, SyncFileIndexEntry>{},
       deletions = deletions ?? <String, SyncFileDeletion>{},
       skipped = skipped ?? <String, SyncFileSkip>{};

  static const currentFormatVersion = 1;
  static const remoteKey = 'sync/files/index.json';

  final int formatVersion;
  int version;
  final Map<String, SyncFileIndexEntry> files;
  final Map<String, SyncFileDeletion> deletions;
  final Map<String, SyncFileSkip> skipped;

  Map<String, Object?> toJson() => <String, Object?>{
    'format_version': formatVersion,
    'version': version,
    'files': <String, Object?>{
      for (final entry in files.entries) entry.key: entry.value.toJson(),
    },
    'deletions': <String, Object?>{
      for (final entry in deletions.entries) entry.key: entry.value.toJson(),
    },
    'skipped': <String, Object?>{
      for (final entry in skipped.entries) entry.key: entry.value.toJson(),
    },
  };

  static SyncFileIndex fromJson(Map<String, Object?> json) {
    final formatVersion = json['format_version'];
    if (formatVersion is! int || formatVersion > currentFormatVersion) {
      throw const FormatException('file_index_version');
    }
    final version = json['version'];
    if (version is! int) throw const FormatException('file_index_version');
    Map<String, Object?> mapOf(String key) {
      final raw = json[key];
      if (raw == null) return const <String, Object?>{};
      if (raw is! Map) throw const FormatException('file_index');
      return Map<String, Object?>.from(raw);
    }

    return SyncFileIndex(
      formatVersion: formatVersion,
      version: version,
      files: <String, SyncFileIndexEntry>{
        for (final entry in mapOf('files').entries)
          entry.key: SyncFileIndexEntry.fromJson(entry.key, entry.value),
      },
      deletions: <String, SyncFileDeletion>{
        for (final entry in mapOf('deletions').entries)
          entry.key: SyncFileDeletion.fromJson(entry.key, entry.value),
      },
      skipped: <String, SyncFileSkip>{
        for (final entry in mapOf('skipped').entries)
          entry.key: SyncFileSkip.fromJson(entry.key, entry.value),
      },
    );
  }
}

final class SyncFileBaselineEntry {
  const SyncFileBaselineEntry({
    required this.path,
    required this.size,
    required this.mtimeMs,
    required this.version,
  });

  final String path;
  final int size;
  final int mtimeMs;
  final int version;

  Map<String, Object?> toJson() => <String, Object?>{
    'size': size,
    'mtime_ms': mtimeMs,
    'version': version,
  };

  static SyncFileBaselineEntry fromJson(String path, Object? raw) {
    if (raw is! Map) throw const FormatException('file_baseline_entry');
    final size = raw['size'];
    final mtimeMs = raw['mtime_ms'];
    final version = raw['version'];
    if (size is! int || mtimeMs is! int || version is! int) {
      throw const FormatException('file_baseline_entry');
    }
    return SyncFileBaselineEntry(
      path: path,
      size: size,
      mtimeMs: mtimeMs,
      version: version,
    );
  }
}

final class SyncFileBaseline {
  SyncFileBaseline({
    required this.backendKey,
    required this.deviceId,
    this.formatVersion = currentFormatVersion,
    this.indexVersion = 0,
    Map<String, SyncFileBaselineEntry>? files,
    Map<String, String>? skipped,
  }) : files = files ?? <String, SyncFileBaselineEntry>{},
       skipped = skipped ?? <String, String>{};

  static const currentFormatVersion = 1;

  final int formatVersion;
  final String backendKey;
  final String deviceId;
  int indexVersion;
  final Map<String, SyncFileBaselineEntry> files;
  final Map<String, String> skipped;

  Map<String, Object?> toJson() => <String, Object?>{
    'format_version': formatVersion,
    'backend_key': backendKey,
    'device_id': deviceId,
    'index_version': indexVersion,
    'files': <String, Object?>{
      for (final entry in files.entries) entry.key: entry.value.toJson(),
    },
    'skipped': skipped,
  };

  static SyncFileBaseline fromJson(Map<String, Object?> json) {
    final formatVersion = json['format_version'];
    if (formatVersion is! int || formatVersion > currentFormatVersion) {
      throw const FormatException('file_baseline_version');
    }
    final backendKey = json['backend_key'];
    final deviceId = json['device_id'];
    final indexVersion = json['index_version'];
    final rawFiles = json['files'];
    final rawSkipped = json['skipped'];
    if (backendKey is! String ||
        deviceId is! String ||
        indexVersion is! int ||
        rawFiles is! Map ||
        (rawSkipped != null && rawSkipped is! Map)) {
      throw const FormatException('file_baseline');
    }
    return SyncFileBaseline(
      formatVersion: formatVersion,
      backendKey: backendKey,
      deviceId: deviceId,
      indexVersion: indexVersion,
      files: <String, SyncFileBaselineEntry>{
        for (final entry in rawFiles.entries)
          entry.key.toString(): SyncFileBaselineEntry.fromJson(
            entry.key.toString(),
            entry.value,
          ),
      },
      skipped: <String, String>{
        if (rawSkipped is Map)
          for (final entry in rawSkipped.entries)
            if (entry.value is String)
              entry.key.toString(): entry.value as String,
      },
    );
  }
}

abstract interface class SyncFileBaselineStore {
  Future<SyncFileBaseline?> read();

  Future<void> write(SyncFileBaseline baseline);

  /// Drops the device baseline, e.g. after a restore replaced local data.
  Future<void> clear();
}

final class FileSyncBaselineStore implements SyncFileBaselineStore {
  const FileSyncBaselineStore(this.file);

  final File file;

  @override
  Future<SyncFileBaseline?> read() async {
    if (!await file.exists()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) throw const FormatException('file_baseline');
      return SyncFileBaseline.fromJson(Map<String, Object?>.from(decoded));
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> write(SyncFileBaseline baseline) async {
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(baseline.toJson()));
  }

  @override
  Future<void> clear() async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Best-effort removal; a missing baseline is equivalent to an empty one.
    }
  }
}
