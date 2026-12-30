import 'package:cunning_document_scanner/cunning_document_scanner.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app/app_root.dart';
import 'core/accounts/account_store.dart';
import 'core/storage/cache_cipher.dart';
import 'core/storage/local_storage.dart';
import 'features/push/push_bootstrap.dart';
import 'features/security/app_lock.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // UnifiedPush starts a headless Flutter engine for background delivery.
  if (args.contains("--unifiedpush-bg")) return unifiedPushBackground();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  final prefs = await SharedPreferences.getInstance();
  await applyLockDefault(prefs);
  final storage = LocalStorage(preferences: prefs, keys: CacheKeyStore(PlatformSecureKeyValue()));
  final opening = storage.open();
  // Usually open within a moment: keep the splash screen until then instead of flashing a spinner.
  await Future.any<void>([opening.then((_) {}, onError: (Object _) {}), Future.delayed(const Duration(seconds: 1))]);
  // Scans a cut-off process left behind are readable.
  CunningDocumentScanner.cleanCache().ignore();
  runApp(AppRoot(preferences: prefs, opening: opening, open: storage.open));
}
