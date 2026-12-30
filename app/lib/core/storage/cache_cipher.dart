import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';

import '../accounts/account_store.dart';

/// A cached file that cannot be decrypted: damaged, cut short, plain, or written with another key.
class BrokenCacheFile implements Exception {
  const BrokenCacheFile();
}

/// Encrypts cached files with libsodium's `crypto_secretstream_xchacha20poly1305`: authenticated chunks with a random
/// header per file and a final tag, so changed, reordered or missing parts are detected.
class CacheCipher {
  CacheCipher(this.key) : assert(key.length == keyLength);

  static const keyLength = 32;
  static const chunkSize = 64 * 1024;

  /// Written in front of the stream to tell encrypted files from plain ones.
  static final magic = Uint8List.fromList(ascii.encode('PDCACHE1'));

  final Uint8List key;

  static Sodium? _sodium;
  static Future<Sodium> _init() async => _sodium ??= await SodiumInit.init();

  static Future<Uint8List> newKey() async => (await _init()).randombytes.buf(keyLength);

  Stream<List<int>> encrypt(Stream<List<int>> plain) async* {
    final sodium = await _init();
    final secure = sodium.secureCopy(key);
    try {
      yield magic;
      yield* sodium.crypto.secretStream.pushChunked(messageStream: plain, key: secure, chunkSize: chunkSize);
    } finally {
      secure.dispose();
    }
  }

  /// Decrypted content. Ends with [BrokenCacheFile] when anything does not verify; what was emitted before is
  /// authentic but may be incomplete.
  Stream<List<int>> openRead(File file) async* {
    if (!await isEncrypted(file)) throw const BrokenCacheFile();
    final sodium = await _init();
    final secure = sodium.secureCopy(key);
    try {
      final content = sodium.crypto.secretStream.pullChunked(
        cipherStream: file.openRead(magic.length),
        key: secure,
        chunkSize: chunkSize,
      );
      // Not `yield*`, which would hand errors on without passing the handlers below.
      await for (final chunk in content) {
        yield chunk;
      }
    } on FileSystemException {
      rethrow;
    } catch (_) {
      throw const BrokenCacheFile();
    } finally {
      secure.dispose();
    }
  }

  /// The whole content, decrypted in memory. Large files are handled off the UI isolate.
  Future<Uint8List> read(File file) async {
    if (await file.length() < 256 * 1024) return _collect(this, file);
    final cipher = CacheCipher(key);
    final path = file.path;
    return Isolate.run(() => _collect(cipher, File(path)));
  }

  static Future<Uint8List> _collect(CacheCipher cipher, File file) async {
    final out = BytesBuilder(copy: false);
    await cipher.openRead(file).forEach(out.add);
    return out.takeBytes();
  }

  static Future<bool> isEncrypted(File file) async {
    final head = await file.openRead(0, magic.length).expand((c) => c).toList();
    if (head.length != magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (head[i] != magic[i]) return false;
    }
    return true;
  }
}

/// The random cache key, kept in the platform keystore next to the account secrets.
class CacheKeyStore {
  const CacheKeyStore(this._kv);
  final SecureKeyValue _kv;

  static const storageKey = 'cache_key';

  /// Null when there is no usable key.
  Future<Uint8List?> load() async {
    final raw = await _kv.read(storageKey);
    if (raw == null) return null;
    try {
      final key = base64Decode(raw);
      return key.length == CacheCipher.keyLength ? key : null;
    } on FormatException {
      return null;
    }
  }

  Future<Uint8List> create() async {
    final key = await CacheCipher.newKey();
    await _kv.write(storageKey, base64Encode(key));
    return key;
  }

  Future<void> delete() => _kv.delete(storageKey);
}
