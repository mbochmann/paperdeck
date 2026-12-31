import 'dart:async';

import 'package:flutter_localizations/flutter_localizations.dart' show GlobalWidgetsLocalizations;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/accounts/session.dart';
import '../core/data/retry_policy.dart';
import '../core/storage/app_settings.dart';
import '../core/storage/cache_db.dart';
import '../core/storage/local_storage.dart';
import '../core/theme/app_theme.dart';
import '../core/widgets/common.dart';
import '../features/pick/pick_bridge.dart';
import '../l10n/gen/app_localizations.dart';
import 'app.dart';

/// Closes the local storage, opens it again as the settings ask for, and starts the app anew on top of it.
final reopenStorageProvider = Provider<Future<void> Function()>(
  (ref) => throw StateError('reopenStorageProvider must be overridden by AppRoot'),
);

/// Holds the app back until the local storage is open. Only a conversion takes long enough to be seen.
class AppRoot extends StatefulWidget {
  const AppRoot({
    super.key,
    required this.preferences,
    required this.open,
    this.opening,
    this.pick,
    this.child = const PaperdeckApp(),
  });

  final SharedPreferences preferences;
  final Future<CacheDb> Function() open;

  /// A call of [open] that is already under way.
  final Future<CacheDb>? opening;

  /// What another app's file chooser asked for, if it opened the app.
  final PickRequest? pick;
  final Widget child;

  @override
  State<AppRoot> createState() => _AppRootState();
}

class _AppRootState extends State<AppRoot> {
  CacheDb? _db;
  Object? _error;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _wait(widget.opening ?? widget.open());
  }

  Future<void> _wait(Future<CacheDb> opening) async {
    try {
      final db = await opening;
      if (!mounted) return await db.close();
      setState(() {
        _db = db;
        _generation++;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  void _retry() {
    setState(() => _error = null);
    _wait(widget.open());
  }

  Future<void> _reopen() async {
    final old = _db;
    if (old == null) return;
    // The whole app goes first: nothing may use the storage while it is converted.
    setState(() => _db = null);
    await WidgetsBinding.instance.endOfFrame;
    await old.files.close();
    await old.close();
    await _wait(widget.open());
  }

  @override
  Widget build(BuildContext context) {
    final db = _db;
    final reverted = widget.preferences.getBool(LocalStorage.revertedKey) ?? false;
    if (db == null || reverted) {
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        darkTheme: AppTheme.dark(),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        home: Scaffold(
          body: Center(
            child: _error != null
                ? ErrorView(error: _error!, onRetry: _retry)
                : db == null
                ? const CircularProgressIndicator()
                : _Reverted(
                    onContinue: () async {
                      await widget.preferences.remove(LocalStorage.revertedKey);
                      if (mounted) setState(() {});
                    },
                  ),
          ),
        ),
      );
    }
    return ProviderScope(
      key: ValueKey(_generation),
      retry: paperdeckRetry,
      overrides: [
        sharedPreferencesProvider.overrideWithValue(widget.preferences),
        cacheDbProvider.overrideWithValue(db),
        reopenStorageProvider.overrideWithValue(_reopen),
        pickRequestProvider.overrideWithValue(widget.pick),
      ],
      child: widget.child,
    );
  }
}

/// The user asked for a change of the encryption that could not be carried out.
class _Reverted extends StatelessWidget {
  const _Reverted({required this.onContinue});
  final VoidCallback onContinue;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(24),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 16,
      children: [
        Text(AppLocalizations.of(context).settingsEncryptionReverted, textAlign: TextAlign.center),
        FilledButton(onPressed: onContinue, child: Text(MaterialLocalizations.of(context).continueButtonLabel)),
      ],
    ),
  );
}
