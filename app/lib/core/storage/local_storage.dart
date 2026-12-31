import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../accounts/account_store.dart';
import 'cache_cipher.dart';
import 'cache_db.dart';
import 'encrypted_database.dart';
import 'file_vault.dart';
import 'thumbnail_cache.dart';

/// Opens everything the app stores on the device and keeps it in the wanted form (encrypted or plain).
///
/// Works from what is on disk, not from what a previous start intended, so an interrupted change is finished by the
/// next start.
class LocalStorage {
  LocalStorage({
    required this.preferences,
    required this.keys,
    this.sweep = true,
    Future<String> Function()? databases,
    Future<Directory> Function()? support,
    Future<Directory> Function()? cache,
  }) : databases = databases ?? getDatabasesPath,
       support = support ?? getApplicationSupportDirectory,
       cache = cache ?? getApplicationCacheDirectory;

  final SharedPreferences preferences;
  final CacheKeyStore keys;

  /// Whether [open] removes the readable files a former run left in the cache.
  final bool sweep;
  final Future<String> Function() databases;
  final Future<Directory> Function() support;
  final Future<Directory> Function() cache;

  static const encryptKey = 'cacheEncryption';

  /// The form all files are known to be in; missing while a change is under way.
  static const _appliedKey = 'cacheEncryption.applied';

  static const _keyFailures = 'cacheKey.failures';
  static const _keyAttempts = 5;
  static bool _failureCounted = false;

  /// The former value of [encryptKey] while a change is under way: if it fails, it is taken back.
  static const _changingKey = 'cacheEncryption.changing';

  /// Set when a change was taken back, until the user has seen it.
  static const revertedKey = 'cacheEncryption.reverted';

  static const cacheDatabase = 'paperdeck_cache.db';
  static const pushDatabase = 'push_events.db';

  /// Asks for another form of storage; the next [open] carries it out.
  static Future<void> change(SharedPreferences preferences, {required bool encrypt}) async {
    await preferences.setBool(_changingKey, encrypted(preferences));
    await preferences.setBool(encryptKey, encrypt);
  }

  static bool encrypted(SharedPreferences preferences) => preferences.getBool(encryptKey) ?? true;

  Future<String> _path(String name) async => p.join(await databases(), name);

  @visibleForTesting
  static void forgetFailure() => _failureCounted = false;

  Future<CacheDb> open() async {
    try {
      final db = await _open();
      await preferences.remove(_changingKey);
      return db;
    } catch (_) {
      final former = preferences.getBool(_changingKey);
      if (former == null) rethrow;
      await preferences.remove(_changingKey);
      if (former == encrypted(preferences)) rethrow;
      await preferences.setBool(encryptKey, former);
      await preferences.setBool(revertedKey, true);
      return await _open();
    }
  }

  Future<CacheDb> _open() async {
    await closeSideDatabases();
    if (sweep) await sweepTemporaryFiles(await cache());
    final encrypt = encrypted(preferences);
    var key = await _loadKey();
    if (key == null) {
      if (await _anyEncryptedDatabase()) await _wipe();
      if (encrypt) key = await keys.create();
    }
    final cipher = key == null ? null : CacheCipher(key);
    final target = encrypt ? cipher : null;
    for (final name in [cacheDatabase, pushDatabase]) {
      await _convert(await _path(name), cipher, encrypt: encrypt);
    }

    final path = await _path(cacheDatabase);
    CacheDb db;
    try {
      db = await CacheDb.open(path, cipher: target);
    } catch (e) {
      if (!isUnreadableDatabase(e)) rethrow;
      await _wipe();
      db = await CacheDb.open(path, cipher: target);
    }
    try {
      if (preferences.getBool(_appliedKey) != encrypt) {
        await preferences.remove(_appliedKey);
        await _convertFiles(db, FileVault(cipher), encrypt: encrypt);
        await preferences.setBool(_appliedKey, encrypt);
      }
      if (!encrypt && key != null) await keys.delete();
      await _moveSearchHistory(db);
      return db;
    } catch (_) {
      // The next attempt may replace the file: nobody may be left with a connection to the old one.
      await db.files.close();
      await db.close();
      rethrow;
    }
  }

  /// Null when the key is gone. The secure storage drops an entry it cannot decrypt any more, so an error usually
  /// passes: it is thrown, and only after [_keyAttempts] starts in a row does the key count as lost.
  Future<Uint8List?> _loadKey() async {
    for (var attempt = 0; ; attempt++) {
      try {
        final key = await keys.load();
        if (preferences.containsKey(_keyFailures)) await preferences.remove(_keyFailures);
        return key;
      } catch (_) {
        if (attempt < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          continue;
        }
        // Trying again within the same process says nothing new.
        if (_failureCounted) rethrow;
        _failureCounted = true;
        final failures = (preferences.getInt(_keyFailures) ?? 0) + 1;
        if (failures >= _keyAttempts) {
          await preferences.remove(_keyFailures);
          return null;
        }
        await preferences.setInt(_keyFailures, failures);
        rethrow;
      }
    }
  }

  /// Search terms can be as private as documents. Earlier versions kept them in the preferences.
  Future<void> _moveSearchHistory(CacheDb db) async {
    const prefix = 'docs.recent.';
    for (final name in preferences.getKeys().where((k) => k.startsWith(prefix)).toList()) {
      final account = name.substring(prefix.length);
      if (await db.get(account, searchHistoryKey) == null) {
        await db.put(account, searchHistoryKey, preferences.getStringList(name) ?? const <String>[]);
      }
      await preferences.remove(name);
    }
  }

  Future<bool> _anyEncryptedDatabase() async =>
      await DatabaseState.of(File(await _path(cacheDatabase))) == DatabaseState.encrypted;

  Future<void> _convert(String path, CacheCipher? cipher, {required bool encrypt}) async {
    final state = await DatabaseState.of(File(path));
    await deleteDatabaseFiles('$path.convert');
    if (state == DatabaseState.missing || state == (encrypt ? DatabaseState.encrypted : DatabaseState.plain)) return;
    await ThumbnailCache.clear(); // Dropped anyway, and the copy needs space.
    await closeSideDatabases(); // A push may have opened them again.
    try {
      await convertDatabase(path, from: encrypt ? null : cipher, to: encrypt ? cipher : null);
    } catch (e) {
      if (!isUnreadableDatabase(e) && e is! BrokenCacheFile) rethrow;
      await deleteDatabaseFiles(path);
    }
  }

  /// Everything is unreadable without its key: start over, the server has it all.
  Future<void> _wipe() async {
    for (final name in [cacheDatabase, pushDatabase]) {
      await deleteDatabaseFiles(await _path(name));
    }
    final root = await support();
    for (final dir in [
      Directory(p.join(root.path, 'offline')),
      Directory(p.join(root.path, 'uploads')),
      Directory(p.join((await cache()).path, 'thumbs')),
    ]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }

  /// Thumbnails and cached documents are dropped; what the user chose to keep is rewritten.
  Future<void> _convertFiles(CacheDb db, FileVault source, {required bool encrypt}) async {
    await ThumbnailCache.clear();
    final root = await support();
    final known = <String>{};
    // Cached copies first: they make room.
    for (final row in await db.raw.query('offline_docs', orderBy: 'cached DESC')) {
      final copy = OfflineDoc.fromRow(row);
      final file = File(copy.path);
      if (copy.cached) {
        await db.removeOffline(copy.accountId, copy.docId);
        continue;
      }
      if (!await file.exists()) continue;
      if (!await _convertFile(file, source, db.files, encrypt: encrypt)) continue;
      known.add(p.normalize(file.path));
      await db.raw.update(
        'offline_docs',
        {'size': await file.length()},
        where: 'account_id = ? AND doc_id = ?',
        whereArgs: [copy.accountId, copy.docId],
      );
    }
    final offline = Directory(p.join(root.path, 'offline'));
    if (await offline.exists()) {
      for (final entry in await offline.list(recursive: true).toList()) {
        if (entry is File && !known.contains(p.normalize(entry.path))) await entry.delete();
      }
    }
    final uploads = Directory(p.join(root.path, 'uploads'));
    if (await uploads.exists()) {
      for (final entry in await uploads.list(recursive: true).toList()) {
        if (entry is! File) continue;
        if (FileVault.isPartial(entry.path)) {
          await entry.delete();
        } else {
          await _convertFile(entry, source, db.files, encrypt: encrypt);
        }
      }
    }
  }

  /// False when the file could not be read; it is gone then.
  Future<bool> _convertFile(File file, FileVault source, FileVault target, {required bool encrypt}) async {
    if (await CacheCipher.isEncrypted(file) == encrypt) return true;
    try {
      await target.write(file, encrypt ? file.openRead() : source.openRead(file));
      return true;
    } on BrokenCacheFile {
      await file.delete();
      return false;
    }
  }
}

final _sideDatabases = <Database>{};

/// The headless isolate that receives pushes calls this after each one: the main isolate may replace the files.
Future<void> closeSideDatabases() async {
  final open = _sideDatabases.toList();
  _sideDatabases.clear();
  for (final db in open) {
    await db.close();
  }
}

/// Opens [name] next to the cache database from any isolate, in the form it currently has. Never converts anything.
Future<Database> openSideDatabase(
  String name,
  SecureKeyValue secure, {
  required int version,
  required OnDatabaseCreateFn onCreate,
  OnDatabaseOpenFn? onOpen,
}) async {
  final path = p.join(await getDatabasesPath(), name);
  final cipher = await sideCipher(path, secure);
  Future<Database> open() => databaseFactoryFfi.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: version,
      onConfigure: (db) => configureDatabase(db, cipher),
      onCreate: onCreate,
      onOpen: onOpen,
    ),
  );
  Database db;
  try {
    db = await open();
  } catch (e) {
    if (!isUnreadableDatabase(e)) rethrow;
    await deleteDatabaseFiles(path);
    db = await open();
  }
  _sideDatabases.add(db);
  return db;
}

/// The cipher for an existing database, or for a new one according to the setting.
Future<CacheCipher?> sideCipher(String path, SecureKeyValue secure) async {
  final state = await DatabaseState.of(File(path));
  if (state == DatabaseState.plain) return null;
  final keys = CacheKeyStore(secure);
  final key = await keys.load();
  if (key != null) return CacheCipher(key);
  if (state == DatabaseState.encrypted) throw const BrokenCacheFile();
  final encrypt = LocalStorage.encrypted(await SharedPreferences.getInstance());
  return encrypt ? CacheCipher(await keys.create()) : null;
}

const _temporaryNames = {'share_plus', 'file_picker', 'file_picker_save', 'girocode.png'};

/// Removes plain copies made for sharing, exporting or picking files.
Future<void> sweepTemporaryFiles(Directory cache) async {
  if (!await cache.exists()) return;
  final incoming = Directory(p.join(cache.path, 'shared'));
  final picked = Directory(p.join(cache.path, 'picked'));
  for (final entry in [
    ...await cache.list(followLinks: false).toList(),
    if (await incoming.exists()) ...await incoming.list(followLinks: false).toList(),
    if (await picked.exists()) ...await picked.list(followLinks: false).toList(),
  ]) {
    final name = p.basename(entry.path);
    if (p.equals(entry.parent.path, incoming.path)) {
      // Files shared into the app; the newest may be what it was just started for.
      if (DateTime.now().difference((await entry.stat()).modified) < const Duration(minutes: 10)) continue;
    } else if (p.equals(entry.parent.path, picked.path)) {
      // Handed to another app, which may read them again while its form or draft is open.
      if (DateTime.now().difference((await entry.stat()).modified) < const Duration(days: 1)) continue;
    } else if (!name.startsWith('paperdeck-') && !_temporaryNames.contains(name)) {
      continue;
    }
    try {
      await entry.delete(recursive: true);
    } on FileSystemException {
      continue;
    }
  }
}

/// The receiving app may still be reading a shared file: remove it a while later, or with the next start.
Future<void> sweepSharedFilesLater([Duration delay = const Duration(minutes: 10)]) async {
  final cache = await getApplicationCacheDirectory();
  await Future<void>.delayed(delay);
  final shared = Directory(p.join(cache.path, 'share_plus'));
  if (!await shared.exists()) return;
  final before = DateTime.now().subtract(delay);
  for (final entry in await shared.list(recursive: true, followLinks: false).toList()) {
    if (entry is! File) continue;
    try {
      if (!(await entry.stat()).modified.isAfter(before)) await entry.delete();
    } on FileSystemException {
      continue; // Already gone.
    }
  }
}
