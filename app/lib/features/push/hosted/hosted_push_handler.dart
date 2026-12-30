import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

import '../../../core/accounts/account_store.dart';
import '../../../core/accounts/session.dart';
import '../../../core/storage/cache_db.dart';
import '../../../core/storage/local_storage.dart';
import '../push_notifications.dart';
import '../push_payload.dart';
import '../push_server_client.dart';
import 'hosted_config.dart';
import 'hosted_keep_alive.dart';
import 'hosted_notifications.dart';
import 'hosted_platform.dart';
import 'hosted_push_client.dart';
import 'hosted_store.dart';

Future<void> _show(
  PushPayload payload,
  SecureKeyValue kv,
  Future<CacheDb> Function() db,
) async {
  final accounts = AccountStore(kv);
  final notice = await hostedNotice(
    payload,
    accounts: accounts,
    hosted: HostedStore(kv),
    clientFor: (account) => paperlessClientFor(accounts, account),
    rules: (id) async => (await db()).reminderRules(id),
    l: await notificationLanguage(),
  );
  final id = payload.id;
  if (notice == null || id == null) return;
  await showNotification(
    id: id,
    category: payload.category,
    title: notice.title,
    body: notice.body,
    tapData: payload.tapData,
  );
}

/// Relay push while the app is running.
Future<void> showHostedPush(Ref ref, Json data) async {
  final payload = PushPayload(data);
  if (payload.type == 'test') ref.read(hostedTestArrivalsProvider).add('${data['instance']}');
  await _show(payload, ref.read(secureKeyValueProvider), () async => ref.read(cacheDbProvider));
}

/// Relay push in the Firebase background isolate. Also keeps a rarely opened installation alive on the relay.
Future<void> showHostedPushInBackground(Json data) async {
  final kv = PlatformSecureKeyValue();
  CacheDb? opened;
  Future<void> show() => _show(
    PushPayload(data),
    kv,
    () async {
      final path = p.join(await getDatabasesPath(), LocalStorage.cacheDatabase);
      return opened = await CacheDb.open(path, cipher: await sideCipher(path, kv));
    },
  );
  try {
    await show();
  } finally {
    // The app may replace the file while this isolate lives on.
    await opened?.close();
  }
  final url = hostedBuildConfig().url;
  if (url.isEmpty) return;
  try {
    await hostedKeepAlive(
      HostedStore(kv),
      (credentials) => HostedPushClient(baseUrl: url, credentials: credentials),
      now: DateTime.now(),
    ).timeout(const Duration(seconds: 15));
  } catch (_) {
    return; // Repeated with the next push or app start.
  }
}
