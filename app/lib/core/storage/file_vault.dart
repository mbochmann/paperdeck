import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'cache_cipher.dart';

/// Reads and writes the files behind the cache database (offline copies, thumbnails, queued uploads), encrypted when a
/// [cipher] is set. A file only appears under its final name once it is complete.
class FileVault {
  FileVault([this.cipher]);

  final CacheCipher? cipher;
  final _writes = <Future<void>>{};
  bool _closed = false;

  /// Replaces [target] with [content] and returns the size on disk.
  Future<int> write(File target, Stream<List<int>> content) {
    if (_closed) throw const FileSystemException('Storage is closed');
    final task = _write(target, content);
    final done = task.then<void>((_) {}, onError: (Object _) {});
    _writes.add(done);
    unawaited(done.whenComplete(() => _writes.remove(done)));
    return task;
  }

  Future<int> writeBytes(File target, List<int> bytes) => write(target, Stream.value(bytes));

  static var _sequence = 0;

  Future<int> _write(File target, Stream<List<int>> content) async {
    await target.parent.create(recursive: true);
    final name = '.${p.basename(target.path)}-${DateTime.now().microsecondsSinceEpoch}-${_sequence++}.part';
    final partial = File(p.join(target.parent.path, name));
    try {
      final out = await partial.open(mode: FileMode.writeOnly);
      try {
        await for (final chunk in cipher?.encrypt(content) ?? content) {
          await out.writeFrom(chunk);
        }
        await out.flush();
      } finally {
        await out.close();
      }
      // Storage was closed for a migration meanwhile: nothing written in the old format may turn up afterwards.
      if (_closed) throw const FileSystemException('Storage is closed');
      final size = await partial.length();
      await partial.rename(target.path);
      return size;
    } finally {
      if (await partial.exists()) await partial.delete();
    }
  }

  /// Throws [BrokenCacheFile] when an encrypted file does not verify.
  Future<Uint8List> read(File file) => cipher?.read(file) ?? file.readAsBytes();

  Stream<List<int>> openRead(File file) => cipher?.openRead(file) ?? file.openRead();

  /// Refuses further writes and waits for the running ones.
  Future<void> close() async {
    _closed = true;
    await Future.wait(_writes.toList());
  }

  static bool isPartial(String path) => p.basename(path).startsWith('.') && path.endsWith('.part');
}
