import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nntdrive/device_onboarding.dart';
import 'package:nntdrive/install_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';

const server = 'https://example.test';
const account = '018dff12-3456-4789-8abc-123456789abc';
const device = '018dff12-3456-4789-8abc-123456789def';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final publicKey = base64Encode(List.filled(32, 7));
  final valid = {'version': 1, 'id': device, 'public_key': publicKey};
  final key = InstallIdentityStore.key(server, account);

  for (final invalid in <Object>[
    123,
    'broken JSON',
    'null',
    '[]',
    '{}',
    jsonEncode({...valid, 'version': 2}),
    jsonEncode({...valid}..remove('id')),
    jsonEncode({...valid}..remove('public_key')),
    jsonEncode({...valid, 'id': 'not-uuid'}),
    jsonEncode({...valid, 'public_key': 'not-base64'}),
    jsonEncode({...valid, 'public_key': base64Encode(List.filled(31, 7))}),
    jsonEncode({...valid, 'public_key': base64Encode(List.filled(32, 0))}),
    jsonEncode({...valid, 'secret': 'must-never-be-written'}),
  ]) {
    test('invalid record is not replaced: $invalid', () async {
      SharedPreferences.setMockInitialValues({key: invalid});
      final prefs = await SharedPreferences.getInstance();
      await expectLater(
        InstallIdentityStore(prefs).load(server, account),
        throwsStateError,
      );
      expect(prefs.get(key), invalid);
    });
  }

  test(
    'fresh installs differ; persistence contains only one complete public record',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final first = await InstallIdentityStore(prefs).load(server, account);
      expect(InstallIdentity.validId(first.id), true);
      expect(base64Decode(first.publicKey), hasLength(32));
      expect(prefs.getKeys(), {key});
      expect(jsonDecode(prefs.getString(key)!), {
        'version': 1,
        'id': first.id,
        'public_key': first.publicKey,
      });
      SharedPreferences.setMockInitialValues({});
      final second = await InstallIdentityStore(
        await SharedPreferences.getInstance(),
      ).load(server, account);
      expect(second.id, isNot(first.id));
      expect(second.publicKey, isNot(first.publicKey));
    },
  );

  test(
    'adoption leaves confirmation scoped to exact server/account/device/root',
    () async {
      final oldKey = deviceConfirmationKey(server, account, device, 'root');
      SharedPreferences.setMockInitialValues({
        key: jsonEncode(valid),
        oldKey: true,
      });
      final prefs = await SharedPreferences.getInstance();
      final store = InstallIdentityStore(prefs);
      final first = await store.load(server, account);
      const adopted = '018dff12-3456-4789-8abc-123456789aaa';
      await store.adopt(server, account, first, adopted);
      expect(prefs.getBool(oldKey), true);
      for (final confirmation in [
        deviceConfirmationKey(server, account, adopted, 'root'),
        deviceConfirmationKey(server, account, device, 'different-root'),
        deviceConfirmationKey(server, 'other-account', device, 'root'),
        deviceConfirmationKey('https://other.test', account, device, 'root'),
      ]) {
        expect(prefs.getBool(confirmation), isNull);
      }
    },
  );
}
