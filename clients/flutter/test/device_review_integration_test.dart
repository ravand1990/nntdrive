import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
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
  bool archiveSupport = false, archived = false;
  int archiveRevision = 0, archiveWrites = 0;
  String? sealed;
  String? navigationChange, freshSealed, reportState;
  Completer<void>? rootWait;
  int writes = 0;
  AccountRoot? globalRoot;
  @override
  Future<void> bootstrapRoot({
    required String kind,
    required String nodeId,
    required String nameEnc,
  }) async {
    writes++;
  }

  final parents = <String?>[];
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
  Future<List<RemoteFile>> listFiles({String? parentId}) async {
    parents.add(parentId);
    return sealed == null || parentId != null
        ? []
        : [
            RemoteFile(
              targetId,
              null,
              navigationChange == 'file-label'
                  ? sealed!
                  : freshSealed ?? sealed!,
              true,
              0,
              false,
              1,
              null,
            ),
          ];
  }

  @override
  Future<List<AccountRoot>> listRoots() async {
    rootReads++;
    if (navigationChange != null) {
      expect(operations.active, greaterThan(0));
      await rootWait?.future;
      if (navigationChange == '401') {
        throw ApiException(401, 'unauthorized', 'PRIVATE_CANARY');
      }
      if (navigationChange == 'removed') return [];
    }
    final root = AccountRoot(
      rootId: navigationChange == 'root' ? 'replacement-root' : 'root',
      kind: navigationChange == 'kind' ? 'global' : 'device',
      nodeId: navigationChange == 'node' ? canonicalId : targetId,
      nameEnc: navigationChange == 'label'
          ? 'PRIVATE_CANARY'
          : freshSealed ?? sealed ?? '',
      deviceId: navigationChange == 'owner' ? canonicalId : targetId,
      deviceRevoked: reportState == 'revoked',
      deviceRetired: retired,
      deviceRetiredTo: retired ? canonicalId : null,
    );
    return sealed == null
        ? []
        : [
            root,
            if (navigationChange == 'duplicate') root,
            if (globalRoot != null) globalRoot!,
            if (navigationChange == 'alias-node')
              AccountRoot(
                rootId: 'alias-root',
                kind: 'device',
                nodeId: targetId,
                nameEnc: root.nameEnc,
                deviceId: canonicalId,
              ),
            if (navigationChange == 'alias-root')
              AccountRoot(
                rootId: 'root',
                kind: 'device',
                nodeId: canonicalId,
                nameEnc: root.nameEnc,
                deviceId: canonicalId,
              ),
            if (navigationChange == 'alias-owner')
              AccountRoot(
                rootId: 'alias-root',
                kind: 'device',
                nodeId: canonicalId,
                nameEnc: root.nameEnc,
                deviceId: targetId,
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
    final row = deviceRow(
      targetId,
      retired: retired,
      revision: retired ? 8 : 7,
      revoked: reportState == 'revoked',
      key: reportState == 'distinct' ? base64Encode(List.filled(32, 2)) : null,
    )..['node_id'] = sealed == null ? null : targetId;
    if (reportState == 'distinct') {
      row['same_key_count'] = 1;
      row['duplicate_candidate'] = false;
    }
    final canonical = deviceRow(canonicalId, current: true);
    if (archiveSupport) {
      row['archive_revision'] = archiveRevision;
      row['archived_at'] = archived ? '2026-01-03T00:00:00Z' : null;
      canonical['archive_revision'] = 0;
      canonical['archived_at'] = null;
    }
    return [DeviceRepairInfo.fromJson(row), DeviceRepairInfo.fromJson(canonical)];
  }

  @override
  Future<DeviceArchiveResult> setDeviceArchive(DeviceRepairInfo target, {required bool archived}) async {
    expect(operations.active, greaterThan(0));
    expect(target.id, targetId);
    expect(target.archiveRevision, archiveRevision);
    archiveWrites++;
    archiveRevision++;
    this.archived = archived;
    return DeviceArchiveResult(target.id, archived ? '2026-01-03T00:00:00Z' : null, archiveRevision);
  }

  @override
  Future<void> repairDevice(
    DeviceRepairInfo target,
    DeviceRepairInfo canonical, {
    required bool restore,
  }) async {
    expect(operations.active, greaterThan(0));
    writes++;
    retired = !restore;
    if (ambiguous) throw StateError('lost acknowledgement');
  }

  @override
  Future<List<DeviceInfo>> devices() async => [
    DeviceInfo(targetId, 'Device', 'linux', false, false),
  ];
  @override
  Future<DeviceRevokeResult> revokeDevice(String id) async {
    writes++;
    return DeviceRevokeResult(keyRotationRequired: true);
  }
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

class _CountingPreferences extends InMemorySharedPreferencesStore {
  _CountingPreferences() : super.empty();
  int writes = 0;
  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    writes++;
    return super.setValue(valueType, key, value);
  }
}

void main() {
  testWidgets('FilesPage Manage devices archive wiring preserves native labels and roots', (t) async {
    SharedPreferences.setMockInitialValues({});
    t.view.physicalSize = const Size(1440, 1100);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final bridge = NativeBridge.instance;
    final keys = await t.runAsync(() => bridge.generateAccountAsync('archive integration'));
    final handle = bridge.unlock(jsonEncode(keys!['keyfile']), 'archive integration')['handle'] as int;
    final operations = _Operations();
    final api = _Api(operations)..archiveSupport = true
      ..reportState = 'distinct'
      ..sealed = bridge.sealName(handle, targetId, 'Private archive retained label');
    final session = Session(server: api.baseUrl, token: 'fixture', handle: handle,
      accountId: 'account', email: 'fixture@example.invalid', operations: operations);
    final sync = SyncController(server: api.baseUrl, token: 'fixture', handle: handle, api: api,
      rootsLoader: () async => const AccountRootsResult([]),
      syncRunner: (_, _, _) async => {'uploaded': 0, 'downloaded': 0, 'conflicts': 0, 'errors': []});
    addTearDown(() async {
      await t.pumpWidget(const SizedBox());
      session.search.close();
      await operations.drain(handle);
      sync.dispose();
      bridge.lock(handle);
    });
    await t.pumpWidget(MaterialApp(home: FilesPage(session: session, sync: sync,
      operations: operations, api: api,
      updates: UpdateChecks(check: () async => null, prompt: (_) async => true),
      themeMode: ThemeMode.light, onTheme: (_) {}, onSignOut: () {})));
    await t.pumpAndSettle();
    await t.tap(find.text('Manage devices'));
    await t.pumpAndSettle();
    Future<void> tap(String text) async {
      await t.ensureVisible(find.text(text));
      await t.tap(find.text(text));
      await t.pumpAndSettle();
    }
    expect(find.text('Review retirement'), findsNothing);
    await tap('Review archive');
    expect(find.textContaining('Private archive retained label'), findsWidgets);
    await tap('Confirm archive');
    expect(api.archiveWrites, 1);
    expect(find.textContaining('Verified archived identity'), findsOneWidget);
    await tap('Show archived identities');
    await tap('Review unarchive');
    await tap('Confirm unarchive');
    expect(api.archiveWrites, 2);
    expect(find.textContaining('Verified unarchived identity'), findsOneWidget);
    expect(api.writes, 0);
    expect(bridge.openName(handle, targetId, api.sealed!), 'Private archive retained label');
    expect((await api.listRoots()).single.nodeId, targetId);
    expect(t.takeException(), isNull);
  });

  for (final mode in [
    'fresh',
    'loaded',
    'alias-node',
    'alias-root',
    'alias-owner',
    'distinct',
    'revoked',
    'retired',
    'aad',
    'empty',
    'root',
    'node',
    'owner',
    'kind',
    'duplicate',
    'removed',
    'label',
    'file-label',
    '401',
    'close',
    'superseded',
    'disposed',
  ]) {
    testWidgets(
      'FilesPage retained navigation $mode authenticates fresh mapping without writes',
      (t) async {
        SharedPreferences.setMockInitialValues({});
        t.view.physicalSize = const Size(1440, 1100);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final bridge = NativeBridge.instance;
        final keys = await t.runAsync(
          () => bridge.generateAccountAsync('retained fixture'),
        );
        final handle =
            bridge.unlock(
                  jsonEncode(keys!['keyfile']),
                  'retained fixture',
                )['handle']
                as int;
        final operations = _Operations();
        final api = _Api(operations)
          ..reportState = mode
          ..retired = mode == 'retired'
          ..sealed = bridge.sealName(handle, targetId, 'Old private label');
        final session = Session(
          server: api.baseUrl,
          token: 'fixture',
          handle: handle,
          accountId: 'account',
          email: 'fixture@example.invalid',
          operations: operations,
        );
        int loaderCalls = 0, syncCalls = 0, directoryRequests = 0;
        bool afterSetup = false;
        final preferences = _CountingPreferences();
        if (mode == 'loaded') {
          SharedPreferencesStorePlatform.instance = preferences;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel('plugins.flutter.io/path_provider'),
                (_) async {
                  directoryRequests++;
                  // Detect accidental auto-subscription/cache creation without
                  // allowing test failure to leave asynchronous filesystem work.
                  throw StateError(
                    'Observation must not request a local directory',
                  );
                },
              );
        }
        final cachedRoot = AccountRoot(
          rootId: 'root',
          kind: 'device',
          nodeId: targetId,
          deviceId: targetId,
          nameEnc: api.sealed!,
          deviceName: 'Stale cached label',
        );
        final sync = SyncController(
          server: api.baseUrl,
          token: 'fixture',
          handle: handle,
          api: api,
          rootsLoader: () async {
            loaderCalls++;
            if (mode != 'loaded') return const AccountRootsResult([]);
            if (!afterSetup) return AccountRootsResult([cachedRoot]);
            // The production loader can bootstrap, then auto-subscribe Global.
            return AccountRootsService(
              api: api,
              sealName: (id, name) => bridge.sealName(handle, id, name),
              openName: (id, sealed) => bridge.openName(handle, id, sealed),
            ).ensure();
          },
          syncRunner: (_, _, _) async {
            syncCalls++;
            return {
              'uploaded': 0,
              'downloaded': 0,
              'conflicts': 0,
              'errors': [],
            };
          },
        );
        if (mode == 'loaded') {
          await t.runAsync(sync.load);
          expect(sync.loaded, true);
          expect(sync.accountRoots.single, same(cachedRoot));
        }
        var signouts = 0;
        addTearDown(() async {
          await t.pumpWidget(const SizedBox());
          session.search.close();
          await operations.drain(handle);
          sync.dispose();
          bridge.lock(handle);
          if (mode == 'loaded') {
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .setMockMethodCallHandler(
                  const MethodChannel('plugins.flutter.io/path_provider'),
                  null,
                );
          }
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
              onSignOut: () => signouts++,
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.text('Manage devices'));
        await t.pumpAndSettle();
        if (mode == 'retired') {
          await t.ensureVisible(find.text('Show retained identities (1)'));
          await t.tap(find.text('Show retained identities (1)'));
          await t.pumpAndSettle();
        }
        final open = find.byKey(const ValueKey('open-retained-$targetId'));
        expect(t.widget<TextButton>(open).onPressed, isNotNull);
        final reads = api.rootReads;
        if (mode == 'loaded') {
          afterSetup = true;
          api.globalRoot = AccountRoot(
            rootId: 'global-root',
            kind: 'global',
            nodeId: canonicalId,
            nameEnc: bridge.sealName(handle, canonicalId, 'Global'),
          );
          loaderCalls = syncCalls = directoryRequests = preferences.writes = 0;
        }
        api.navigationChange = mode;
        api.freshSealed = bridge.sealName(
          handle,
          mode == 'aad' ? canonicalId : targetId,
          mode == 'empty' ? '' : 'Fresh authenticated label',
        );
        final suspended = ['close', 'superseded', 'disposed'].contains(mode);
        if (suspended) api.rootWait = Completer<void>();
        api.parents.clear();
        await t.ensureVisible(open);
        await t.tap(open);
        if (suspended) {
          await t.pumpAndSettle();
          expect(operations.active, greaterThan(0));
          bool drained = false;
          if (mode == 'close') {
            session.search.close();
            operations.drain(handle).then((_) => drained = true);
            await t.pump();
            expect(drained, false);
          } else if (mode == 'disposed') {
            await t.pumpWidget(const SizedBox());
          } else {
            await t.tap(find.byKey(const ValueKey('navigation-activity')));
            await t.pumpAndSettle();
          }
          api.rootWait!.complete();
          await t.pumpAndSettle();
          if (mode == 'close') expect(drained, true);
        } else {
          await t.pumpAndSettle();
        }
        if (mode == 'loaded') {
          expect(
            {
              'rootsLoader': loaderCalls,
              'bootstrap': api.writes,
              'sync': syncCalls,
              'preferences': preferences.writes,
              'directoryRequests': directoryRequests,
            },
            {
              'rootsLoader': 0,
              'bootstrap': 0,
              'sync': 0,
              'preferences': 0,
              'directoryRequests': 0,
            },
          );
          expect(sync.accountRoots.single, same(cachedRoot));
          expect(sync.accountRoots.single.deviceName, 'Stale cached label');
          expect(sync.folders, isEmpty);
        }
        expect(api.rootReads, reads + 1);
        expect(api.writes, 0);
        expect(api.sealed, isNot(api.freshSealed));
        expect(api.retired, mode == 'retired');
        expect(operations.active, 0);
        expect(signouts, mode == '401' ? 1 : 0);
        if ([
          'fresh',
          'loaded',
          'distinct',
          'revoked',
          'retired',
        ].contains(mode)) {
          expect(api.parents, contains(targetId));
          expect(
            find.text(
              mode == 'retired'
                  ? 'Fresh authenticated label (retired)'
                  : 'Fresh authenticated label',
            ),
            findsWidgets,
          );
          expect(find.text('Old private label'), findsNothing);
        } else {
          expect(api.parents, isNot(contains(targetId)));
          expect(find.text('Fresh authenticated label'), findsNothing);
          if (!suspended && mode != '401') {
            expect(
              find.text(
                'Retained space unavailable. Reload the device report and retry.',
              ),
              findsOneWidget,
            );
          }
        }
        expect(find.textContaining('PRIVATE_CANARY'), findsNothing);
        expect(t.takeException(), isNull);
      },
    );
  }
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
