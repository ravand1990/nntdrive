import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nntdrive/api.dart';
import 'package:nntdrive/account_roots.dart';
import 'package:nntdrive/main.dart';
import 'package:nntdrive/native.dart';
import 'package:nntdrive/device_review_dialog.dart';
import 'package:nntdrive/session_operations.dart';
import 'package:nntdrive/sync_controller.dart';
import 'package:nntdrive/update_checks.dart';
import 'device_repair_fixtures.dart';

class _Api extends ApiClient {
  _Api(this.operations)
    : super(baseUrl: 'http://unused.invalid', token: 'fixture');
  final _Operations operations;
  int reports = 0, rootReads = 0;
  bool retired = false, ambiguous = false, legacyOnly = false;
  String? sealed;
  @override
  Future<AccountInfo> me() async => AccountInfo(
    'account',
    'fixture@example.invalid',
    'Fixture',
    false,
    null,
    0,
  );
  @override
  Future<List<RemoteFile>> listFiles({String? parentId}) async => sealed == null
      ? []
      : [RemoteFile(targetId, null, sealed!, true, 0, false, 1, null)];
  @override
  Future<List<AccountRoot>> listRoots() async {
    rootReads++;
    return sealed == null
        ? []
        : [
            AccountRoot(
              rootId: 'root',
              kind: 'device',
              nodeId: targetId,
              nameEnc: sealed!,
              deviceId: targetId,
              deviceRetired: retired,
              deviceRetiredTo: retired ? canonicalId : null,
            ),
          ];
  }

  @override
  Future<List<DeviceRepairInfo>> duplicateDeviceReport({
    bool Function()? shouldContinue,
  }) async {
    expect(operations.active, greaterThan(0));
    reports++;
    if (legacyOnly) throw StateError('unsupported');
    final row = deviceRow(targetId, retired: retired, revision: retired ? 8 : 7)
      ..['node_id'] = sealed == null ? null : targetId;
    return [DeviceRepairInfo.fromJson(row), device(canonicalId, current: true)];
  }

  @override
  Future<void> repairDevice(
    DeviceRepairInfo target,
    DeviceRepairInfo canonical, {
    required bool restore,
  }) async {
    expect(operations.active, greaterThan(0));
    retired = !restore;
    if (ambiguous) throw StateError('lost acknowledgement');
  }

  @override
  Future<List<DeviceInfo>> devices() async => [
    DeviceInfo(targetId, 'Device', 'linux', false, false),
  ];
  @override
  Future<DeviceRevokeResult> revokeDevice(String id) async =>
      DeviceRevokeResult(keyRotationRequired: true);
}

class _Operations extends SessionOperations {
  int active = 0;
  @override
  Future<T> run<T>(int handle, Future<T> Function() action) =>
      super.run(handle, () async {
        active++;
        try {
          return await action();
        } finally {
          active--;
        }
      });
}

void main() {
  for (final mode in ['idle', 'success', 'ambiguous', 'security']) {
    testWidgets(
      'FilesPage $mode review refreshes shared markers and preserves security handoff',
      (t) async {
        SharedPreferences.setMockInitialValues({});
        t.view.physicalSize = const Size(1440, 1000);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final bridge = NativeBridge.instance;
        final keys = await t.runAsync(
          () => bridge.generateAccountAsync('device review fixture'),
        );
        final handle =
            bridge.unlock(
                  jsonEncode(keys!['keyfile']),
                  'device review fixture',
                )['handle']
                as int;
        final operations = _Operations();
        final api = _Api(operations);
        if (mode != 'idle') {
          api.sealed = bridge.sealName(handle, targetId, 'Retained fixture');
        }
        var rotations = 0;
        api.ambiguous = mode == 'ambiguous';
        api.legacyOnly = mode == 'security';
        final session = Session(
          server: api.baseUrl,
          token: 'fixture',
          handle: handle,
          accountId: 'account',
          email: 'fixture@example.invalid',
          operations: operations,
        );
        final sync = SyncController(
          server: api.baseUrl,
          token: 'fixture',
          handle: handle,
          api: api,
          rootsLoader: () async {
            expect(operations.active, greaterThan(0));
            return AccountRootsResult(
              await AccountRootsService(
                api: api,
                sealName: (_, name) => name,
                openName: (id, sealed) => bridge.openName(handle, id, sealed),
              ).refresh(),
            );
          },
        );
        if (mode != 'idle') {
          await operations.run(handle, sync.refreshAccountRoots);
          expect(sync.accountRoots.single.deviceRetired, false);
        }
        addTearDown(() async {
          await t.pumpWidget(const SizedBox());
          session.search.close();
          await operations.drain(handle);
          sync.dispose();
          bridge.lock(handle);
        });
        await t.pumpWidget(
          MaterialApp(
            home: FilesPage(
              session: session,
              sync: sync,
              operations: operations,
              api: api,
              updates: UpdateChecks(
                check: () async => null,
                prompt: (_) async => true,
              ),
              themeMode: ThemeMode.light,
              onTheme: (_) {},
              onSignOut: () {},
              onRotateAccountKey: () async {
                rotations++;
                return true;
              },
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.text('Manage devices'));
        await t.pumpAndSettle();
        expect(find.byType(DeviceReviewDialog), findsOneWidget);
        if (mode != 'security') {
          expect(find.textContaining('CURRENT · LIVE'), findsOneWidget);
        }
        expect(api.reports, 1);
        expect(operations.active, 0);
        if (mode == 'success' || mode == 'ambiguous') {
          await t.ensureVisible(find.text('Review retirement'));
          await t.tap(find.text('Review retirement'));
          await t.pumpAndSettle();
          final canonical = find.widgetWithText(
            OutlinedButton,
            'Select · $canonicalId\nlinux · CURRENT · revision 7',
          );
          await t.ensureVisible(canonical);
          await t.tap(canonical);
          await t.pumpAndSettle();
          await t.ensureVisible(find.text('Confirm retirement'));
          await t.tap(find.text('Confirm retirement'));
          await t.pumpAndSettle();
        }
        if (mode == 'security') {
          await t.ensureVisible(find.text('Security revoke…'));
          await t.tap(find.text('Security revoke…'));
          await t.pumpAndSettle();
          await t.tap(find.text('Security revoke'));
          await t.pumpAndSettle();
          expect(find.text('Rotate the account key?'), findsOneWidget);
          await t.tap(find.text('Rotate now'));
          await t.pumpAndSettle();
          expect(rotations, 1);
        } else {
          await t.tap(find.text('Close'));
        }
        await t.pumpAndSettle();
        expect(find.byType(DeviceReviewDialog), findsNothing);
        if (mode == 'success' || mode == 'ambiguous') {
          expect(sync.accountRoots.single.deviceRetired, true);
          expect(find.text('Retained fixture (retired)'), findsWidgets);
          expect(operations.active, 0);
        }
      },
    );
  }
}
