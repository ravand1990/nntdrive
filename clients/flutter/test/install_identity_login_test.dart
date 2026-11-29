import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nntdrive/api.dart';
import 'package:nntdrive/install_identity.dart';
import 'package:nntdrive/main.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const accountId = '018dff12-3456-4789-8abc-123456789abc';
const resolvedId = '018dff12-3456-4789-8abc-123456789def';
const otherAccount = '018dff12-3456-4789-8abc-123456789aaa';
const password = 'private test password';
const endpoint = 'https://example.test';

class FailingPreferences extends InMemorySharedPreferencesStore {
  FailingPreferences() : super.empty();
  bool fail = true;
  bool throwFailure = false;
  int writes = 0;
  int? failAt;
  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes++;
    if (fail || writes == failAt) {
      if (throwFailure) throw StateError('private storage diagnostic');
      return false;
    }
    return super.setValue(valueType, key, value);
  }
}

class LoginFixture {
  LoginFixture(this.prefs) {
    transport = MockClient((request) async {
      if (request.url.path.endsWith('/setup/status')) {
        return http.Response('{"registration_allowed":true}', 200);
      }
      if (request.url.path.endsWith('/auth/lookup')) {
        return http.Response(jsonEncode({'account_id': account}), 200);
      }
      final register = request.url.path.endsWith('/auth/register');
      expect(
        request.url.path,
        register ? '/api/v1/auth/register' : '/api/v1/auth/login',
      );
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(
        body.keys.toSet(),
        register
            ? {
                'account_id',
                'email',
                'verifier',
                'keyfile',
                'recovery_kit',
                'device',
              }
            : {'email', 'verifier', 'device'},
      );
      // A strict envelope whitelist excludes plaintext labels, raw passwords,
      // private device keys, account master keys and recovery codes.
      expect(request.body, isNot(contains(password)));
      expect(body['verifier'], isNotEmpty);
      if (register && registered) {
        return http.Response('{"error":"email already exists"}', 409);
      }
      if (register) {
        account = body['account_id'] as String;
        registered = true;
      }
      final device = Map<String, dynamic>.from(body['device'] as Map);
      expect(device.keys.toSet(), {'id', 'name', 'platform', 'public_key'});
      expect(device['name'], 'Device');
      expect(base64Decode(device['public_key'] as String), hasLength(32));
      devices.add(device);
      expect(
        prefs.getString(InstallIdentityStore.key(request.url.origin, account)),
        isNotNull,
        reason: 'complete identity must be acknowledged before enrollment',
      );
      if (reject) return http.Response('{"error":"unauthorized"}', 401);
      return http.Response(
        jsonEncode({
          'token': 'test-token',
          'keyfile': {},
          'device_id': useReturned ? returnedId : device['id'],
        }),
        200,
      );
    });
  }
  final SharedPreferences prefs;
  late final MockClient transport;
  final devices = <Map<String, dynamic>>[];
  String account = accountId;
  bool reject = false;
  bool registered = false;
  bool useReturned = false;
  Object? returnedId = resolvedId;
  int admitted = 0;

  Future<void> show(WidgetTester tester, {String server = endpoint}) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      MaterialApp(
        home: LoginPage(
          prefs: prefs,
          initialServer: server,
          apiFactory: (server) =>
              ApiClient(baseUrl: server, authTransport: transport),
          onAuthenticated:
              ({
                required server,
                required token,
                required keyfileJson,
                required accountId,
                required email,
                required password,
              }) async {
                final record = jsonDecode(
                  prefs.getString(InstallIdentityStore.key(server, accountId))!,
                );
                expect(
                  record['id'],
                  useReturned ? returnedId : devices.last['id'],
                );
                admitted++;
              },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(1), 'test@example.test');
    await tester.enterText(find.byType(TextField).at(2), password);
  }

  Future<void> submit(WidgetTester tester, {bool register = false}) async {
    if (register) {
      await tester.tap(find.text('Create account'));
      await tester.pumpAndSettle();
    }
    await tester.tap(
      find.widgetWithText(
        FilledButton,
        register ? 'Create encrypted account' : 'Unlock',
      ),
    );
    // Exercise real Rust Argon2 work outside the widget fake clock.
    await tester.runAsync(() async {
      for (var i = 0; i < 500; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty ||
            find.byType(AlertDialog).evaluate().isNotEmpty) {
          break;
        }
      }
    });
    if (find.text('I saved these — continue').evaluate().isNotEmpty) {
      await tester.tap(find.text('I saved these — continue'));
    }
    await tester.pumpAndSettle();
  }
}

void main() {
  late SharedPreferences prefs;
  late LoginFixture fixture;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    fixture = LoginFixture(prefs);
  });
  tearDown(() => fixture.transport.close());

  testWidgets(
    'production login reuses both enrollment fields after page recreation',
    (tester) async {
      await fixture.show(tester);
      await fixture.submit(tester);
      expect(fixture.admitted, 1);
      // Recreate the preference singleton from platform storage, not just cache.
      final saved = await SharedPreferencesStorePlatform.instance.getAll();
      SharedPreferences.setMockInitialValues(saved);
      final recreated = LoginFixture(await SharedPreferences.getInstance());
      addTearDown(recreated.transport.close);
      await recreated.show(tester);
      await recreated.submit(tester);
      expect(recreated.admitted, 1);
      expect(recreated.devices.single, fixture.devices.single);
    },
  );

  testWidgets('registration identity is reused by later production login', (
    tester,
  ) async {
    await fixture.show(tester);
    await fixture.submit(tester, register: true);
    expect(fixture.admitted, 1);
    await fixture.show(tester);
    await fixture.submit(tester);
    expect(fixture.admitted, 2);
    expect(fixture.devices[1], fixture.devices[0]);
  });

  testWidgets('returned ID is adopted before admission and survives retry', (
    tester,
  ) async {
    fixture.useReturned = true;
    await fixture.show(tester);
    await fixture.submit(tester);
    expect(fixture.admitted, 1);
    expect(fixture.devices.single['id'], isNot(resolvedId));
    await fixture.show(tester);
    await fixture.submit(tester);
    expect(fixture.devices.last['id'], resolvedId);
    expect(
      fixture.devices.last['public_key'],
      fixture.devices.first['public_key'],
    );
    expect(fixture.admitted, 2);
  });

  for (final failAt in [1, 2]) {
    testWidgets(
      'registration write failure at $failAt retains enrollment on retry',
      (tester) async {
        final storage = FailingPreferences()
          ..fail = false
          ..failAt = failAt;
        SharedPreferencesStorePlatform.instance = storage;
        fixture.useReturned = true;
        await fixture.show(tester);
        await fixture.submit(tester, register: true);
        expect(fixture.admitted, 0);
        final key = prefs.getKeys().singleWhere(
          (k) => k.startsWith('installIdentity.'),
        );
        final pending = jsonDecode(prefs.getString(key)!);
        storage.failAt = null;
        if (failAt == 1) {
          // No request was sent; retry the same RAM-only registration draft.
          await fixture.submit(tester, register: true);
        } else {
          // The account already exists remotely; recover through sign-in,
          // not an unrealistically successful duplicate registration request.
          expect(fixture.registered, true);
          await fixture.show(tester);
          await fixture.submit(tester);
        }
        expect(fixture.admitted, 1);
        expect(
          prefs.getKeys().where((k) => k.startsWith('installIdentity.')),
          hasLength(1),
        );
        expect(fixture.devices.last['public_key'], pending['public_key']);
        if (failAt == 1) {
          expect(fixture.devices.single['id'], pending['id']);
        } else {
          expect(fixture.devices.last['id'], resolvedId);
          expect(fixture.devices, hasLength(2));
        }
      },
    );
  }

  testWidgets(
    'registration response failure preserves pair across recreation and login',
    (tester) async {
      fixture.useReturned = true;
      fixture.returnedId = null;
      await fixture.show(tester);
      await fixture.submit(tester, register: true);
      expect(fixture.admitted, 0);
      expect(find.byType(AlertDialog), findsNothing);
      fixture.useReturned = false;
      await fixture.show(tester);
      await fixture.submit(tester);
      expect(fixture.admitted, 1);
      expect(fixture.devices.last, fixture.devices.first);
    },
  );

  testWidgets('auth rejection preserves identity for retry', (tester) async {
    fixture.reject = true;
    await fixture.show(tester);
    await fixture.submit(tester);
    expect(fixture.admitted, 0);
    fixture.reject = false;
    await fixture.submit(tester);
    expect(fixture.admitted, 1);
    expect(fixture.devices[1], fixture.devices[0]);
  });

  for (final invalid in [
    null,
    '',
    'not-a-uuid',
    42,
    '00000000-0000-0000-0000-000000000000',
  ]) {
    testWidgets('invalid server ID $invalid stops admission without reset', (
      tester,
    ) async {
      fixture.useReturned = true;
      fixture.returnedId = invalid;
      await fixture.show(tester);
      await fixture.submit(tester);
      expect(fixture.admitted, 0);
      final sent = fixture.devices.single;
      fixture.useReturned = false;
      await fixture.submit(tester);
      expect(fixture.admitted, 1);
      expect(fixture.devices.last, sent);
    });
  }

  testWidgets(
    'corrupt preference stops production enrollment, without overwriting',
    (tester) async {
      final key = InstallIdentityStore.key(endpoint, accountId);
      await prefs.setString(key, '{broken private sentinel');
      await fixture.show(tester);
      await fixture.submit(tester);
      expect(fixture.admitted, 0);
      expect(fixture.devices, isEmpty);
      expect(prefs.getString(key), '{broken private sentinel');
      expect(find.textContaining('private sentinel'), findsNothing);
    },
  );

  for (final throws in [false, true]) {
    testWidgets(
      'write failure (throws=$throws) blocks auth until acknowledged',
      (tester) async {
        final storage = FailingPreferences()..throwFailure = throws;
        SharedPreferencesStorePlatform.instance = storage;
        await fixture.show(tester);
        await fixture.submit(tester);
        expect(fixture.devices, isEmpty);
        expect(fixture.admitted, 0);
        final pending = prefs.getString(
          InstallIdentityStore.key(endpoint, accountId),
        );
        expect(pending, isNotNull);
        await fixture.show(tester);
        await fixture.submit(tester);
        expect(fixture.devices, isEmpty);
        expect(
          prefs.getString(InstallIdentityStore.key(endpoint, accountId)),
          pending,
        );
        storage.fail = false;
        await fixture.submit(tester);
        expect(fixture.admitted, 1);
        final record = jsonDecode(pending!);
        expect(fixture.devices.single['id'], record['id']);
        expect(fixture.devices.single['public_key'], record['public_key']);
        expect(find.textContaining('private storage diagnostic'), findsNothing);
      },
    );
  }

  testWidgets(
    'adoption write failure stops admission; retry retains key and returned ID',
    (tester) async {
      final storage = FailingPreferences()
        ..fail = false
        ..failAt = 2;
      SharedPreferencesStorePlatform.instance = storage;
      fixture.useReturned = true;
      await fixture.show(tester);
      await fixture.submit(tester);
      expect(fixture.admitted, 0);
      expect(fixture.devices, hasLength(1));
      await fixture.show(tester);
      await fixture.submit(tester);
      expect(fixture.admitted, 1);
      expect(fixture.devices.last['id'], resolvedId);
      expect(
        fixture.devices.last['public_key'],
        fixture.devices.first['public_key'],
      );
    },
  );

  testWidgets(
    'distinct endpoints and accounts never send a foreign ID or key',
    (tester) async {
      await fixture.show(tester);
      await fixture.submit(tester);
      await fixture.show(tester, server: 'https://other.test');
      await fixture.submit(tester);
      fixture.account = otherAccount;
      await fixture.show(tester);
      await fixture.submit(tester);
      expect(fixture.admitted, 3);
      expect(fixture.devices.map((d) => d['id']).toSet(), hasLength(3));
      expect(fixture.devices.map((d) => d['public_key']).toSet(), hasLength(3));
      fixture.account = accountId;
      await fixture.show(tester);
      await fixture.submit(tester);
      expect(fixture.devices.last, fixture.devices.first);
    },
  );
}
