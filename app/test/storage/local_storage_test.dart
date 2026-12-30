import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperdeck/core/accounts/account_store.dart';
import 'package:paperdeck/core/storage/cache_cipher.dart';
import 'package:paperdeck/core/storage/cache_db.dart';
import 'package:paperdeck/core/storage/encrypted_database.dart';
import 'package:paperdeck/core/storage/file_vault.dart';
import 'package:paperdeck/core/storage/local_storage.dart';
import 'package:paperdeck/core/storage/thumbnail_cache.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

const secret = 'Kündigung Mietvertrag';

class _BrokenKeystore extends MemorySecureKeyValue {
  _BrokenKeystore({this.writable = true});
  final bool writable;

  @override
  Future<String?> read(String key) async =>
      writable ? throw PlatformException(code: 'AEADBadTagException') : super.read(key);

  @override
  Future<void> write(String key, String value) async =>
      writable ? await super.write(key, value) : throw PlatformException(code: 'KeyStoreException');
}

/// Whether [needle] can be read anywhere below [dir].
bool readable(Directory dir, String needle) {
  final wanted = latin1.decode(utf8.encode(needle));
  return dir
      .listSync(recursive: true)
      .whereType<File>()
      .any((f) => latin1.decode(f.readAsBytesSync()).contains(wanted) || f.path.contains(needle));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late SharedPreferences prefs;
  late MemorySecureKeyValue keystore;
  CacheDb? db;

  LocalStorage storage([SecureKeyValue? keys]) => LocalStorage(
    preferences: prefs,
    keys: CacheKeyStore(keys ?? keystore),
    databases: () async => p.join(root.path, 'databases'),
    support: () async => root,
    cache: () async => Directory(p.join(root.path, 'cache')),
  );

  Future<CacheDb> open([SecureKeyValue? keys]) async => db = await storage(keys).open();

  Future<CacheDb> reopen({bool? encrypt, SecureKeyValue? keys}) async {
    await db?.files.close();
    await db?.close();
    if (encrypt != null) await prefs.setBool(LocalStorage.encryptKey, encrypt);
    LocalStorage.forgetFailure(); // As in a new process.
    return open(keys);
  }

  File copy(int id) => File(p.join(root.path, 'offline', 'a', '$id.pdf'));
  File upload() => File(p.join(root.path, 'uploads', 'a', 'pending'));

  Future<void> fill(CacheDb db) async {
    await db.put('a', 'labels.tags', [secret]);
    for (final (id, cached) in [(1, false), (2, true)]) {
      final size = await db.files.writeBytes(copy(id), utf8.encode('%PDF $secret $id'));
      await db.putOffline('a', id, copy(id).path, size, null, cached: cached);
    }
    await ThumbnailCache.load(db.files, 'a', 1, 'v', () async => utf8.encode(secret));
    await db.files.writeBytes(upload(), utf8.encode('upload $secret'));
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('storage');
    await Directory(p.join(root.path, 'databases')).create();
    await Directory(p.join(root.path, 'cache')).create();
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    keystore = MemorySecureKeyValue();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => p.join(root.path, 'cache'),
    );
  });
  tearDown(() async {
    await db?.close();
    db = null;
    await root.delete(recursive: true);
  });

  group('cipher', () {
    late CacheCipher cipher;
    late File file;
    setUp(() async {
      cipher = CacheCipher(await CacheCipher.newKey());
      file = File(p.join(root.path, 'file'));
    });

    test('round trip for empty, small, chunk-sized and large content', () async {
      for (final size in [0, 1, CacheCipher.chunkSize - 1, CacheCipher.chunkSize, 3 * CacheCipher.chunkSize + 7]) {
        final content = Uint8List.fromList(List.generate(size, (i) => i % 251));
        await FileVault(cipher).writeBytes(file, content);
        expect(await cipher.read(file), content, reason: '$size bytes');
      }
    });

    test('damaged, shortened, extended, plain and foreign files are refused', () async {
      final content = Uint8List(2 * CacheCipher.chunkSize + 100);
      await FileVault(cipher).writeBytes(file, content);
      final good = await file.readAsBytes();
      final flipped = Uint8List.fromList(good)..[good.length ~/ 2] ^= 1;
      final chunk = CacheCipher.chunkSize + 17;
      for (final (name, bytes) in [
        ('flipped bit', flipped),
        ('cut inside a chunk', good.sublist(0, good.length - 1)),
        ('last chunk missing', good.sublist(0, 8 + 24 + 2 * chunk)),
        ('chunk dropped', [...good.sublist(0, 32), ...good.sublist(32 + chunk)]),
        ('appended', [...good, 1, 2, 3]),
        ('plain', content),
        ('empty', <int>[]),
      ]) {
        await file.writeAsBytes(bytes);
        await expectLater(cipher.read(file), throwsA(isA<BrokenCacheFile>()), reason: name);
      }
      await file.writeAsBytes(good);
      await expectLater(CacheCipher(await CacheCipher.newKey()).read(file), throwsA(isA<BrokenCacheFile>()));
    });

    test('a failed write leaves the previous file and no partial one', () async {
      final vault = FileVault(cipher);
      await vault.writeBytes(file, [1, 2, 3]);
      Stream<List<int>> failing() async* {
        yield [4];
        throw const SocketException('gone');
      }

      await expectLater(vault.write(file, failing()), throwsA(isA<SocketException>()));
      expect(await vault.read(file), [1, 2, 3]);
      expect(root.listSync().whereType<File>(), hasLength(1));
    });

    test('a closed vault finishes running writes and refuses new ones', () async {
      final vault = FileVault(cipher);
      final running = vault.write(file, Stream.fromFuture(Future.delayed(const Duration(milliseconds: 20), () => [1])));
      final failed = expectLater(running, throwsA(isA<FileSystemException>()));
      await vault.close();
      await failed;
      expect(await file.exists(), isFalse, reason: 'nothing in the old format appears after closing');
      expect(() => vault.writeBytes(file, [1]), throwsA(isA<FileSystemException>()));
    });
  });

  test('encrypted by default: nothing stored is readable, and it is all there after a restart', () async {
    await fill(await open());
    expect(readable(root, 'Mietvertrag'), isFalse);
    expect(await DatabaseState.of(File(p.join(root.path, 'databases', 'paperdeck_cache.db'))), DatabaseState.encrypted);
    final again = await reopen();
    expect((await again.get('a', 'labels.tags'))!.value, [secret]);
    expect(utf8.decode(await again.files.read(copy(1))), '%PDF $secret 1');
    expect(utf8.decode(await again.files.read(copy(2))), '%PDF $secret 2');
  });

  test('turning encryption off and on converts kept data and leaves nothing readable behind', () async {
    await fill(await open());
    var now = await reopen(encrypt: false);
    expect(keystore.data, isEmpty, reason: 'the key is not needed any more');
    expect(await DatabaseState.of(File(p.join(root.path, 'databases', 'paperdeck_cache.db'))), DatabaseState.plain);
    expect(copy(1).readAsStringSync(), '%PDF $secret 1');
    expect(upload().readAsStringSync(), 'upload $secret');
    expect((await now.offline('a', 1))!.size, copy(1).lengthSync());
    expect(await now.offline('a', 2), isNull, reason: 'cached documents are loaded again');
    expect(copy(2).existsSync(), isFalse);
    expect(await ThumbnailCache.sizeBytes(), 0);
    expect((await now.get('a', 'labels.tags'))!.value, [secret]);

    // An aborted download of the plain time must not survive either.
    File(p.join(root.path, 'offline', 'a', '.9-1.part')).writeAsStringSync(secret);
    now = await reopen(encrypt: true);
    expect(readable(root, 'Mietvertrag'), isFalse);
    expect((await now.get('a', 'labels.tags'))!.value, [secret]);
    expect(utf8.decode(await now.files.read(copy(1))), '%PDF $secret 1');
    expect((await now.offline('a', 1))!.size, copy(1).lengthSync());
    expect(utf8.decode(await now.files.read(upload())), 'upload $secret');
  });

  test('an interrupted conversion is finished by the next start', () async {
    await prefs.setBool(LocalStorage.encryptKey, false);
    await fill(await open());
    await reopen(encrypt: true);
    // As if the app had been killed with one file still plain and the marker not yet written.
    await prefs.remove('cacheEncryption.applied');
    copy(1).writeAsStringSync('%PDF $secret 1');
    File(p.join(root.path, 'databases', 'paperdeck_cache.db.convert')).writeAsStringSync(secret);
    final now = await reopen();
    expect(readable(root, 'Mietvertrag'), isFalse);
    expect(utf8.decode(await now.files.read(copy(1))), '%PDF $secret 1');
  });

  test('a keystore that fails for a while costs nothing', () async {
    await fill(await open());
    for (var i = 0; i < 4; i++) {
      await expectLater(reopen(keys: _BrokenKeystore()), throwsA(isA<PlatformException>()));
      db = null;
    }
    final now = await reopen();
    expect(await now.get('a', 'labels.tags'), isNotNull);
    expect(utf8.decode(await now.files.read(copy(1))), contains(secret));
    expect(prefs.containsKey('cacheKey.failures'), isFalse);
  });

  test('trying again within one start does not count as another failure', () async {
    await fill(await open());
    await expectLater(reopen(keys: _BrokenKeystore()), throwsA(isA<PlatformException>()));
    db = null;
    for (var i = 0; i < 6; i++) {
      await expectLater(open(_BrokenKeystore()), throwsA(isA<PlatformException>()));
    }
    expect(utf8.decode(await (await reopen()).files.read(copy(1))), contains(secret));
  });

  test('a change that cannot be carried out is taken back', () async {
    await prefs.setBool(LocalStorage.encryptKey, false);
    await fill(await open());
    await LocalStorage.change(prefs, encrypt: true);
    final now = await reopen(keys: _BrokenKeystore(writable: false));
    expect(LocalStorage.encrypted(prefs), isFalse);
    expect(prefs.getBool(LocalStorage.revertedKey), isTrue);
    expect((await now.get('a', 'labels.tags'))!.value, [secret]);
    expect(utf8.decode(await now.files.read(copy(1))), contains(secret));
  });

  test('taken back halfway, nothing written afterwards is lost', () async {
    await prefs.setBool(LocalStorage.encryptKey, false);
    await fill(await open());
    await LocalStorage.change(prefs, encrypt: true);
    await db!.files.close();
    await db!.close();
    var failed = false;
    final now = db = await LocalStorage(
      preferences: prefs,
      keys: CacheKeyStore(keystore),
      databases: () async => p.join(root.path, 'databases'),
      // First asked for after the databases were converted.
      support: () async {
        if (failed) return root;
        failed = true;
        throw const FileSystemException('no space');
      },
      cache: () async => Directory(p.join(root.path, 'cache')),
    ).open();
    expect(failed, isTrue);
    expect(LocalStorage.encrypted(prefs), isFalse);
    await now.put('a', 'x', secret);
    final later = await reopen();
    expect((await later.get('a', 'x'))!.value, secret);
    expect((await later.get('a', 'labels.tags'))!.value, [secret]);
    expect(utf8.decode(await later.files.read(copy(1))), contains(secret));
  });

  test('search terms of earlier versions move out of the preferences', () async {
    await prefs.setStringList('docs.recent.a', [secret]);
    final now = await open();
    expect((await now.get('a', searchHistoryKey))!.value, [secret]);
    expect(prefs.containsKey('docs.recent.a'), isFalse);
  });

  for (final (name, lost) in [('missing', MemorySecureKeyValue()), ('permanently unreadable', _BrokenKeystore())]) {
    test('a $name key starts over with an empty cache', () async {
      await fill(await open());
      if (lost is _BrokenKeystore) await prefs.setInt('cacheKey.failures', 4);
      final now = await reopen(keys: lost);
      expect(await now.get('a', 'labels.tags'), isNull);
      expect(await now.offlineDocs('a'), isEmpty);
      expect(copy(1).existsSync(), isFalse);
      expect(await ThumbnailCache.sizeBytes(), 0);
      await now.put('a', 'x', 1);
      expect((await now.get('a', 'x'))!.value, 1);
    });
  }

  test('another key in the keystore starts over as well', () async {
    await fill(await open());
    await CacheKeyStore(keystore).create();
    final now = await reopen();
    expect(await now.get('a', 'labels.tags'), isNull);
    expect(copy(1).existsSync(), isFalse);
  });

  test('readable copies for sharing are removed at the next start', () async {
    final cache = Directory(p.join(root.path, 'cache'));
    for (final path in ['paperdeck-x/doc.pdf', 'share_plus/doc.pdf', 'file_picker/doc.pdf', 'other/keep']) {
      File(p.join(cache.path, path))
        ..createSync(recursive: true)
        ..writeAsStringSync(secret);
    }
    File shared(String batch) => File(p.join(cache.path, 'shared', batch, 'doc.pdf'));
    for (final batch in ['old', 'new']) {
      shared(batch).createSync(recursive: true);
    }
    await Process.run('touch', ['-d', '1 hour ago', shared('old').parent.path]);
    await open();
    expect(shared('old').existsSync(), isFalse);
    expect(shared('new').existsSync(), isTrue, reason: 'the app may have been started for it');
    expect(cache.listSync().map((e) => p.basename(e.path)), unorderedEquals(['other', 'shared', 'thumbs']));
    expect(readable(Directory(p.join(cache.path, 'thumbs')), secret), isFalse);
  });
}
