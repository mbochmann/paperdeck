import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'cache_cipher.dart';
import 'file_vault.dart';

/// Disk cache for thumbnails: `<cache>/thumbs/<account>/<doc>-<modified>.img`. A changed `modified`
/// timestamp yields a new file name, so edited documents never show stale previews.
class ThumbnailCache {
  ThumbnailCache._();

  static Future<Directory> root() async {
    final base = await getApplicationCacheDirectory();
    return Directory(p.join(base.path, 'thumbs')).create(recursive: true);
  }

  static String fileName(int docId, String version) => '$docId-${version.hashCode.toUnsigned(32)}.img';

  static Future<File> fileFor(String accountId, int docId, String version) async {
    final dir = Directory(p.join((await root()).path, accountId));
    await dir.create(recursive: true);
    return File(p.join(dir.path, fileName(docId, version)));
  }

  /// The stored thumbnail, else the one [download]ed now. A damaged file counts as missing.
  static Future<Uint8List> load(
    FileVault vault,
    String accountId,
    int docId,
    String version,
    Future<Uint8List> Function() download,
  ) async {
    final file = await fileFor(accountId, docId, version);
    if (await file.exists()) {
      try {
        final bytes = await vault.read(file);
        if (bytes.isNotEmpty) return bytes;
      } on BrokenCacheFile {
        // Replaced below.
      } on FileSystemException {
        // Removed meanwhile.
      }
    }
    final bytes = await download();
    try {
      await vault.writeBytes(file, bytes);
    } on FileSystemException {
      // No space left or storage closed: it is still shown.
    }
    return bytes;
  }

  static Future<Directory> _directory(String? accountId) async {
    final base = await root();
    return accountId == null ? base : Directory(p.join(base.path, accountId));
  }

  /// Names of the stored thumbnails of an account.
  static Future<Set<String>> names(String accountId) async {
    final dir = await _directory(accountId);
    if (!await dir.exists()) return {};
    return {await for (final e in dir.list()) p.basename(e.path)};
  }

  static Future<void> remove(String accountId, Set<int> docIds) =>
      _removeWhere(accountId, (id, _) => docIds.contains(id));

  /// Drops thumbnails of earlier versions and of documents missing in [current] (id → version).
  static Future<void> prune(String accountId, Map<int, String> current) => _removeWhere(accountId, (id, name) {
    final version = current[id];
    return version == null || fileName(id, version) != name;
  });

  static Future<void> _removeWhere(String accountId, bool Function(int id, String name) test) async {
    for (final name in await names(accountId)) {
      final id = int.tryParse(name.split('-').first);
      if (id == null || !test(id, name)) continue;
      try {
        await File(p.join((await _directory(accountId)).path, name)).delete();
      } on FileSystemException {
        continue; // Already gone.
      }
    }
  }

  static Future<int> sizeBytes({String? accountId}) async {
    final dir = await _directory(accountId);
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final e in dir.list(recursive: true)) {
      if (e is File) total += await e.length();
    }
    return total;
  }

  static Future<void> clear({String? accountId}) async {
    final dir = await _directory(accountId);
    if (await dir.exists()) await dir.delete(recursive: true);
    if (accountId == null) await dir.create(recursive: true);
  }
}
