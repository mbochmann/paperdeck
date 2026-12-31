import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:paperdeck/core/storage/app_settings.dart';
import 'package:paperdeck/features/security/app_lock.dart';
import 'package:paperdeck/l10n/gen/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('the first start turns the lock on with a secure device lock and later respects the setting', () async {
    for (final secured in [true, false]) {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await applyLockDefault(prefs, secured: () async => secured);
      expect(AppSettings.load(prefs).biometricLock, secured);
      await prefs.setBool('biometricLock', false);
      await applyLockDefault(prefs, secured: () async => true);
      expect(AppSettings.load(prefs).biometricLock, isFalse);
    }
  });

  testWidgets('covers first frame, retries and only relocks after more than 30 seconds', (tester) async {
    var now = DateTime(2026);
    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppLocalizations.delegate],
        home: AppLock(
          enabled: true,
          now: () => now,
          authenticate: (_) async => ++attempts == 2,
          child: const Text('private'),
        ),
      ),
    );
    expect(find.text('private'), findsNothing);
    await tester.pumpAndSettle();
    expect(attempts, 1);
    expect(find.text('private'), findsNothing);
    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    expect(find.text('private'), findsOneWidget);

    Future<void> background(int seconds) async {
      final change = tester.binding.handleAppLifecycleStateChanged;
      change(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.text('private').hitTestable(), findsNothing);
      change(AppLifecycleState.hidden);
      change(AppLifecycleState.paused);
      now = now.add(Duration(seconds: seconds));
      change(AppLifecycleState.hidden);
      change(AppLifecycleState.inactive);
      change(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
    }

    await background(30);
    expect(attempts, 2);
    expect(find.text('private'), findsOneWidget);
    await background(31);
    expect(attempts, 3);
    expect(find.text('private'), findsNothing);
  });

  testWidgets('cold start while inactive waits for the foreground and avoids repeated prompts', (tester) async {
    final change = tester.binding.handleAppLifecycleStateChanged;
    change(AppLifecycleState.inactive);
    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppLocalizations.delegate],
        home: AppLock(enabled: true, authenticate: (_) async => ++attempts > 1, child: const Text('private')),
      ),
    );
    expect(attempts, 0);
    expect(find.text('private'), findsNothing);
    change(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(attempts, 1);
    change(AppLifecycleState.inactive);
    change(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(attempts, 1);
    expect(find.text('private'), findsNothing);
    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    expect(find.text('private'), findsOneWidget);
  });

  testWidgets('a short interruption covers the content but keeps the focus of a text field', (tester) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppLocalizations.delegate],
        home: AppLock(
          enabled: true,
          authenticate: (_) async => true,
          child: Scaffold(body: TextField(focusNode: focus)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    focus.requestFocus();
    await tester.pump();
    final change = tester.binding.handleAppLifecycleStateChanged;
    change(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.byType(TextField).hitTestable(), findsNothing);
    expect(focus.hasFocus, isTrue);
    change(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    expect(focus.hasFocus, isTrue);
  });

  testWidgets('screen privacy hides inactive routes without requiring an app lock', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: [AppLocalizations.delegate],
        home: AppLock(enabled: false, protectScreen: true, child: Text('private')),
      ),
    );
    final change = tester.binding.handleAppLifecycleStateChanged;
    change(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.text('private').hitTestable(), findsNothing);
    change(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.text('private').hitTestable(), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('applies FLAG_SECURE on start and when changed', (tester) async {
    const channel = MethodChannel('paperdeck/security');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'setSecure');
      calls.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    for (final secure in [true, false]) {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppLocalizations.delegate],
          home: AppLock(enabled: false, protectScreen: secure, child: const Text('private')),
        ),
      );
      await tester.pumpAndSettle();
    }
    expect(calls, [true, false]);
  });
}
