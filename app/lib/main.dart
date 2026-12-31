import 'package:cunning_document_scanner/cunning_document_scanner.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app/app_root.dart';
import 'core/accounts/account_store.dart';
import 'core/storage/cache_cipher.dart';
import 'core/storage/local_storage.dart';
import 'features/pick/pick_bridge.dart';
import 'features/push/push_bootstrap.dart';
import 'features/security/app_lock.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // UnifiedPush starts a headless Flutter engine for background delivery.
  if (args.contains("--unifiedpush-bg")) return unifiedPushBackground();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  final prefs = await SharedPreferences.getInstance();
  // Non-null when another app's file chooser opened us (PickActivity).
  final pick = await initialPickRequest();
  await applyLockDefault(prefs);
  // A pick runs beside the app that may be open already: what lies in the cache can still be in use there.
  final storage = LocalStorage(
    preferences: prefs,
    keys: CacheKeyStore(PlatformSecureKeyValue()),
    sweep: pick == null,
  );
  final opening = storage.open();
  // Usually open within a moment: keep the splash screen until then instead of flashing a spinner.
  await Future.any<void>([opening.then((_) {}, onError: (Object _) {}), Future.delayed(const Duration(seconds: 1))]);
  // Scans a cut-off process left behind are readable.
  if (pick == null) CunningDocumentScanner.cleanCache().ignore();
  runApp(AppRoot(preferences: prefs, opening: opening, open: storage.open, pick: pick));
}
