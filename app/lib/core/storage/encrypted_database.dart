import 'dart:io';
import 'dart:typed_data';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'cache_cipher.dart';

/// How a database file on disk is stored.
enum DatabaseState {
  missing,
  plain,
  encrypted;

  static Future<DatabaseState> of(File file) async {
    if (!await file.exists() || await file.length() == 0) return missing;
    final head = await file.openRead(0, 15).expand((c) => c).toList();
    return String.fromCharCodes(head) == 'SQLite format 3' ? plain : encrypted;
  }
}

String _rawKey(CacheCipher cipher) => "x'${cipher.key.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}'";

/// Prepares a connection. Must run before anything else touches the database.
///
/// Encryption is SQLite3 Multiple Ciphers in its SQLCipher 4 format (AES-256-CBC with HMAC-SHA512 per page). The key is
/// already random, so no passphrase derivation is involved.
Future<void> configureDatabase(Database db, CacheCipher? cipher) async {
  if (cipher != null) {
    await db.execute("PRAGMA cipher = 'sqlcipher'");
    await db.execute('PRAGMA key = "${_rawKey(cipher)}"');
    // A plain SQLite build ignores both and would write readable data: fail before anything is written.
    await db.rawQuery('SELECT sqlite3mc_version()');
  }
  // Pushes are handled in an isolate of their own while the app may be running.
  await db.rawQuery('PRAGMA busy_timeout = 5000');
}

/// Whether an exception means that the file cannot be read with the given key.
bool isUnreadableDatabase(Object error) {
  if (error is! DatabaseException) return false;
  final code = error.getResultCode();
  // SQLITE_CORRUPT and SQLITE_NOTADB, also as extended codes.
  return code != null && const {11, 26}.contains(code & 0xff);
}

/// Rewrites the database at [path] from cipher [from] to cipher [to] (null = plain). The original stays untouched until
/// the converted copy is complete.
Future<void> convertDatabase(String path, {required CacheCipher? from, required CacheCipher? to}) async {
  final copy = File('$path.convert');
  await deleteDatabaseFiles(copy.path);
  final source = await _connect(path, from);
  try {
    // Nobody may write between the copy and the swap.
    await source.rawQuery('PRAGMA journal_mode = DELETE');
    await source.execute('BEGIN EXCLUSIVE');
    await File(path).copy(copy.path);
    final target = await _connect(copy.path, from);
    try {
      if (from == null) await target.execute("PRAGMA cipher = 'sqlcipher'");
      await target.rawQuery(to == null ? "PRAGMA rekey = ''" : 'PRAGMA rekey = "${_rawKey(to)}"');
    } finally {
      await target.close();
    }
    final expected = to == null ? DatabaseState.plain : DatabaseState.encrypted;
    if (await DatabaseState.of(copy) != expected) throw const BrokenCacheFile();
    final check = await _connect(copy.path, to);
    try {
      await check.rawQuery('SELECT COUNT(*) FROM sqlite_master');
    } finally {
      await check.close();
    }
    await _flush(copy);
    await source.execute('COMMIT');
  } finally {
    await source.close();
  }
  await copy.rename(path);
}

Future<Database> _connect(String path, CacheCipher? cipher) => databaseFactoryFfi.openDatabase(
  path,
  options: OpenDatabaseOptions(singleInstance: false, onConfigure: (db) => configureDatabase(db, cipher)),
);

Future<void> _flush(File file) async {
  final handle = await file.open(mode: FileMode.append);
  try {
    await handle.writeFrom(Uint8List(0));
    await handle.flush();
  } finally {
    await handle.close();
  }
}

Future<void> deleteDatabaseFiles(String path) async {
  for (final suffix in ['', '-journal', '-wal', '-shm']) {
    final file = File('$path$suffix');
    if (await file.exists()) await file.delete();
  }
}
