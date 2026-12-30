import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:paperdeck/app/app_root.dart';
import 'package:paperdeck/core/accounts/session.dart';
import 'package:paperdeck/core/storage/cache_db.dart';
import 'package:paperdeck/core/storage/local_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  testWidgets('reopening replaces the whole app and closes the old storage first', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final opened = <CacheDb>[];
    Future<CacheDb> open() async {
      if (opened.isNotEmpty) {
        expect(opened.last.raw.isOpen, isFalse);
      }
      opened.add(await CacheDb.open(inMemoryDatabasePath, factory: databaseFactoryFfiNoIsolate));
      return opened.last;
    }

    await tester.pumpWidget(
      AppRoot(
        preferences: preferences,
        open: open,
        child: MaterialApp(
          home: Consumer(
            builder: (_, ref, _) => TextButton(
              onPressed: ref.read(reopenStorageProvider),
              child: Text('open ${identical(ref.watch(cacheDbProvider), opened.last)}'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open true'));
    await tester.pumpAndSettle();
    expect(opened, hasLength(2));
    expect(find.text('open true'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await opened.last.close();
  });

  testWidgets('a change that was taken back is said once', (tester) async {
    SharedPreferences.setMockInitialValues({LocalStorage.revertedKey: true});
    final preferences = await SharedPreferences.getInstance();
    late CacheDb db;
    await tester.pumpWidget(
      AppRoot(
        preferences: preferences,
        open: () async => db = await CacheDb.open(inMemoryDatabasePath, factory: databaseFactoryFfiNoIsolate),
        child: const MaterialApp(home: Text('started')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('started'), findsNothing);
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text('started'), findsOneWidget);
    expect(preferences.containsKey(LocalStorage.revertedKey), isFalse);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });

  testWidgets('a storage that cannot be opened offers another try', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    var attempts = 0;
    late CacheDb db;
    await tester.pumpWidget(
      AppRoot(
        preferences: preferences,
        open: () async {
          if (++attempts == 1) throw StateError('disk full');
          return db = await CacheDb.open(inMemoryDatabasePath, factory: databaseFactoryFfiNoIsolate);
        },
        child: const MaterialApp(home: Text('started')),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byWidgetPredicate((w) => w is ButtonStyleButton));
    await tester.pumpAndSettle();
    expect(find.text('started'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });
}
