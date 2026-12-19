import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

abstract interface class SecureKeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

final class FlutterSecureKeyValueStore implements SecureKeyValueStore {
  const FlutterSecureKeyValueStore();

  static const _store = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  // Widget tests run on a fake clock where an unregistered plugin channel
  // never answers, which would hang settings loading forever. Tests that
  // exercise credentials inject an in-memory SecureKeyValueStore instead.
  static bool get _isFlutterTest =>
      Platform.environment['FLUTTER_TEST'] == 'true';

  @override
  Future<String?> read(String key) async {
    if (_isFlutterTest) return null;
    return _store.read(key: key);
  }

  @override
  Future<void> write(String key, String value) async {
    if (_isFlutterTest) {
      throw StateError('secure storage unavailable in flutter test');
    }
    await _store.write(key: key, value: value);
  }

  @override
  Future<void> delete(String key) async {
    if (_isFlutterTest) return;
    await _store.delete(key: key);
  }
}

/// S3/OSS access credentials. Device-only secrets, never written to
/// preference_rows, portable settings, whole-zip backups or sync objects.
final class S3Credentials {
  const S3Credentials({
    this.accessKeyId = '',
    this.secretAccessKey = '',
    this.sessionToken = '',
  });

  final String accessKeyId;
  final String secretAccessKey;
  final String sessionToken;

  bool get isEmpty => accessKeyId.isEmpty && secretAccessKey.isEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
    'access_key_id': accessKeyId,
    'secret_access_key': secretAccessKey,
    'session_token': sessionToken,
  };

  static S3Credentials? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final accessKeyId = raw['access_key_id'];
    final secretAccessKey = raw['secret_access_key'];
    final sessionToken = raw['session_token'];
    if (accessKeyId is! String || secretAccessKey is! String) return null;
    return S3Credentials(
      accessKeyId: accessKeyId,
      secretAccessKey: secretAccessKey,
      sessionToken: sessionToken is String ? sessionToken : '',
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is S3Credentials &&
          other.accessKeyId == accessKeyId &&
          other.secretAccessKey == secretAccessKey &&
          other.sessionToken == sessionToken;

  @override
  int get hashCode => Object.hash(accessKeyId, secretAccessKey, sessionToken);
}

final class S3CredentialStore {
  const S3CredentialStore(this._store);

  static const key = 'kelivo.s3.credentials';

  final SecureKeyValueStore _store;

  Future<S3Credentials?> read() async {
    final value = await _store.read(key);
    if (value == null || value.isEmpty) return null;
    try {
      return S3Credentials.fromJson(jsonDecode(value));
    } on FormatException {
      return null;
    }
  }

  Future<void> write(S3Credentials credentials) async {
    if (credentials.isEmpty) {
      await delete();
      return;
    }
    await _store.write(key, jsonEncode(credentials.toJson()));
  }

  Future<void> delete() => _store.delete(key);
}
