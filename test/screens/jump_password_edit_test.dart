import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:termipod/providers/connection_provider.dart';
import 'package:termipod/screens/connections/connection_form_screen.dart';

import '../helpers/test_helpers.dart';

class _Bookmarks extends ConnectionsNotifier {
  @override
  ConnectionsState build() => ConnectionsState(
    connections: [
      Connection(
        id: 'one',
        name: 'Target',
        host: 'internal',
        username: 'login',
        jumpHost: 'old-bastion',
        jumpAuthMethod: 'password',
        createdAt: DateTime.utc(2026),
      ),
    ],
  );
}

void main() {
  testWidgets('editing a bastion requires a fresh password for test and save', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 2800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'password_one': 'target-password',
      'password_one_jump': 'old-password',
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [connectionsProvider.overrideWith(_Bookmarks.new)],
        child: MaterialApp(
          localizationsDelegates: testLocalizationsDelegates,
          supportedLocales: testSupportedLocales,
          home: const ConnectionFormScreen(connectionId: 'one'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ConnectionFormScreen)),
    );
    Finder field(String value) => find.byWidgetPredicate(
      (w) => w is TextFormField && w.controller?.text == value,
    );
    await tester.enterText(field('old-bastion'), 'new-bastion');
    await tester.pump();
    await tester.tap(find.byType(ElevatedButton));
    await tester.pumpAndSettle();
    expect(find.text('Password is required'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(
      container.read(connectionsProvider.notifier).getById('one')!.jumpHost,
      'old-bastion',
    );
    final fields = find.byWidgetPredicate(
      (w) => w is TextField && w.obscureText,
    );
    await tester.enterText(fields.last, 'replacement');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(
      container.read(connectionsProvider.notifier).getById('one')!.jumpHost,
      'new-bastion',
    );
    expect(
      await const FlutterSecureStorage().read(key: 'password_one_jump'),
      'replacement',
    );
  });
}
