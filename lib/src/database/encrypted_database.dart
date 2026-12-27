import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_sqlcipher/sqflite.dart' as cipher;

import '../utils/sdk_log.dart';
import 'app_database.dart' show DatabaseFactoryResolver;
import 'cipher_database_factory.dart';

/// First 16 bytes of every unencrypted SQLite file. An SQLCipher file starts
/// with random salt instead, so this header means "plain".
const List<int> _plainSqliteHeader = <int>[
  0x53, 0x51, 0x4c, 0x69, 0x74, 0x65, 0x20, 0x66, // "SQLite f"
  0x6f, 0x72, 0x6d, 0x61, 0x74, 0x20, 0x33, 0x00, // "ormat 3\0"
];

/// Secure-storage key that holds the database password for [appName] (the
/// `databaseAppName` given to `FrappeSDK`).
@visibleForTesting
String databaseKeyName(String? appName) {
  final name = (appName == null || appName.trim().isEmpty)
      ? 'default'
      : appName.trim();
  return 'frappe_mobile_sdk.db_key.$name';
}

/// Thrown by `FrappeSDK.initialize` when an encrypted local database exists but
/// its key is no longer in secure storage, for example after a device restore
/// or an Android Keystore reset.
///
/// The records in the file cannot be read again. The file is left in place and
/// no new key is made, so the app can tell the user that unsynced records are
/// lost before it deletes anything.
class DatabaseKeyMissingException implements Exception {
  final String path;
  const DatabaseKeyMissingException(this.path);

  @override
  String toString() =>
      'DatabaseKeyMissingException: the encrypted database at $path has no '
      'key in secure storage, so its records cannot be read.';
}

/// A new database password: 32 random bytes (base64url) from [Random.secure].
String _newDatabaseKey() {
  final rnd = Random.secure();
  return base64UrlEncode(List<int>.generate(32, (_) => rnd.nextInt(256)));
}

/// Stores the new [key] for the database at [path].
///
/// Refuses when a database is already there: it was encrypted with a key that
/// is now gone, and a new one would only hide that.
@visibleForTesting
Future<void> storeNewDatabaseKey(
  FlutterSecureStorage storage, {
  required String keyName,
  required String key,
  required String path,
}) async {
  final file = File(path);
  if (await file.exists() && await file.length() > 0) {
    throw DatabaseKeyMissingException(path);
  }
  await storage.write(key: keyName, value: key);
}

/// True when the file at [path] exists and starts with the plain SQLite
/// header (`"SQLite format 3\0"`), i.e. it is not encrypted.
Future<bool> isPlainSqliteFile(String path) async {
  final file = File(path);
  if (!await file.exists()) return false;
  final raf = await file.open();
  try {
    final head = await raf.read(_plainSqliteHeader.length);
    return listEquals(head, _plainSqliteHeader);
  } finally {
    await raf.close();
  }
}

/// Clears a plain database at [path] so it can be recreated encrypted.
///
/// Does nothing when there is no plain file. If the plain file still holds
/// unsynced work ([countUnsynced] > 0) it is kept and a [StateError] is
/// thrown: the app must sync (or sign out) before turning encryption on.
Future<void> clearPlainDatabaseIfSafe(
  String path, {
  required Future<int> Function(String path) countUnsynced,
  required Future<void> Function(String path) delete,
}) async {
  if (!await isPlainSqliteFile(path)) return;
  final unsynced = await countUnsynced(path);
  if (unsynced > 0) {
    throw StateError(
      'FrappeSDK(encryptDatabase: true): an unencrypted local database exists '
      'with $unsynced unsynced change(s). It cannot be converted in place. '
      'Sync (or sign out) with encryptDatabase: false first, then turn '
      'encryption on.',
    );
  }
  sdkLog(
    'FrappeSDK: replacing plain local database with an encrypted one '
    '(no unsynced changes).',
  );
  await delete(path);
}

/// Counts outbox rows not yet pushed plus pending attachment uploads in the
/// plain database at [path], opened through [factory] without a password.
Future<int> _countUnsyncedInPlainDb(
  cipher.DatabaseFactory factory,
  String path,
) async {
  final db = await factory.openDatabase(
    path,
    options: cipher.OpenDatabaseOptions(singleInstance: false),
  );
  try {
    final tables = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' "
      "AND name IN ('outbox', 'pending_attachments')",
    )).map((r) => r['name']).toSet();
    var n = 0;
    if (tables.contains('outbox')) {
      final r = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM outbox WHERE state != 'done'",
      );
      n += (r.first['c'] as int?) ?? 0;
    }
    if (tables.contains('pending_attachments')) {
      final r = await db.rawQuery(
        // `done` rows stay in the table after their file has uploaded.
        "SELECT COUNT(*) AS c FROM pending_attachments WHERE state != 'done'",
      );
      n += (r.first['c'] as int?) ?? 0;
    }
    return n;
  } finally {
    await db.close();
  }
}

Future<void> _deleteWithSiblings(
  cipher.DatabaseFactory factory,
  String path,
) async {
  await factory.deleteDatabase(path);
  for (final suffix in const ['', '-wal', '-shm', '-journal']) {
    final f = File('$path$suffix');
    if (await f.exists()) await f.delete();
  }
}

/// The [DatabaseFactoryResolver] `FrappeSDK(encryptDatabase: true)` uses:
/// SQLCipher with a per-install key from [storage].
DatabaseFactoryResolver encryptedDatabaseResolver({
  String? appName,
  FlutterSecureStorage storage = const FlutterSecureStorage(),
  cipher.DatabaseFactory? delegate,
}) {
  return (_) async {
    final keyName = databaseKeyName(appName);
    final stored = await storage.read(key: keyName);
    final hasKey = stored != null && stored.isNotEmpty;
    final password = hasKey ? stored : _newDatabaseKey();
    final engine = delegate ?? cipher.databaseFactory;
    return CipherDatabaseFactory(
      password,
      delegate: engine,
      beforeOpen: (path) async {
        await clearPlainDatabaseIfSafe(
          path,
          countUnsynced: (p) => _countUnsyncedInPlainDb(engine, p),
          delete: (p) => _deleteWithSiblings(engine, p),
        );
        if (!hasKey) {
          await storeNewDatabaseKey(
            storage,
            keyName: keyName,
            key: password,
            path: path,
          );
        }
      },
    );
  };
}
