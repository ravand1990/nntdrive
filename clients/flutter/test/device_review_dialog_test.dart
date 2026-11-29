import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nntdrive/api.dart';
import 'package:nntdrive/account_roots.dart';
import 'package:nntdrive/device_review_dialog.dart';
import 'package:nntdrive/session_operations.dart';
import 'device_repair_fixtures.dart';

class Admission extends SessionOperations {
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

class ReviewApi extends ApiClient {
  ReviewApi(this.admission) : super(baseUrl: 'http://unused.invalid');
  final Admission admission;
  int reads = 0, writes = 0, revision = 7, rootReads = 0;
  bool retired = false, fail = false, wrongReadback = false;
  String? reportFailure, canonicalChange;
  bool corruptRoots = false;
  int revokes = 0;
  int extraSecurityRows = 0;
  List<DeviceRepairInfo>? reportRows;
  List<AccountRoot>? retainedRoots;
  Completer<void>? wait;
  Completer<void>? writeWait;
  @override
  Future<List<DeviceRepairInfo>> duplicateDeviceReport({
    bool Function()? shouldContinue,
  }) async {
    expect(admission.active, 1);
    reads++;
    if (reportFailure != null) throw StateError(reportFailure!);
    await wait?.future;
    if (reportRows != null) return reportRows!;
    final row = deviceRow(targetId, revision: revision, retired: retired)
      ..['node_id'] = 'retained-node';
    return [
      DeviceRepairInfo.fromJson(row),
      if (!(writes > 0 && canonicalChange == 'missing'))
        device(
          canonicalId,
          current: true,
          revision: writes > 0 && canonicalChange == 'revision' ? 8 : 7,
          revoked: writes > 0 && canonicalChange == 'revoked',
          retired: writes > 0 && canonicalChange == 'retired',
          key: writes > 0 && canonicalChange == 'key'
              ? 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
              : null,
        ),
    ];
  }

  @override
  Future<void> repairDevice(
    DeviceRepairInfo target,
    DeviceRepairInfo canonical, {
    required bool restore,
  }) async {
    expect(admission.active, 1);
    expect(target.current, false);
    expect(target.revision, revision);
    expect(canonical.revision, 7);
    writes++;
    await writeWait?.future;
    if (fail) throw StateError('PRIVATE_CANARY');
    revision++;
    retired = !restore;
  }

  Future<List<AccountRoot>> roots() async {
    expect(admission.active, 1);
    rootReads++;
    if (corruptRoots) throw StateError('PRIVATE_CORRUPT_LABEL');
    if (retainedRoots != null) return retainedRoots!;
    return [
      AccountRoot(
        rootId: 'root',
        kind: 'device',
        nodeId: 'retained-node',
        nameEnc: 'sealed',
        deviceId: targetId,
        deviceName: 'Private local label',
        deviceRetired: wrongReadback ? false : retired,
        deviceRetiredTo: retired ? canonicalId : null,
      ),
    ];
  }

  @override
  Future<List<DeviceInfo>> devices() async {
    expect(admission.active, 1);
    return [
      DeviceInfo(targetId, 'Device', 'linux', false, false),
      for (var i = 0; i < extraSecurityRows; i++)
        DeviceInfo(
          '00000000-0000-4000-8000-${(i + 100).toString().padLeft(12, '0')}',
          'Device',
          'linux',
          false,
          false,
        ),
    ];
  }

  @override
  Future<DeviceRevokeResult> revokeDevice(String id) async {
    expect(admission.active, 1);
    expect(id, targetId);
    revokes++;
    return DeviceRevokeResult(keyRotationRequired: true);
  }
}

void main() {
  Future<ReviewApi> open(
    WidgetTester t, {
    double width = 800,
    double scale = 1,
    ReviewApi? api,
    ValueChanged<Object?>? onResult,
  }) async {
    final admission = api?.admission ?? Admission();
    final client = api ?? ReviewApi(admission);
    t.view.physicalSize = Size(width, 1200);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showDialog<Object>(
                context: context,
                barrierDismissible: false,
                builder: (_) => DeviceReviewDialog(
                  api: client,
                  operations: admission,
                  handle: 1,
                  loadRoots: client.roots,
                ),
              ).then((result) => onResult?.call(result)),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Open'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    return client;
  }

  Future<void> tap(WidgetTester t, String text) async {
    final f = find.text(text);
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  Future<void> select(WidgetTester t, bool restore) async {
    if (restore && find.text('Review restoration').evaluate().isEmpty) {
      await tap(t, 'Show retained identities (1)');
    }
    await tap(t, restore ? 'Review restoration' : 'Review retirement');
    final f = find.widgetWithText(
      OutlinedButton,
      'Select · $canonicalId\nlinux · CURRENT · revision 7',
    );
    await t.ensureVisible(f);
    await t.tap(f);
    await t.pumpAndSettle();
  }

  for (final variant in [
    'valid',
    'mismatch',
    'duplicate',
    'unreadable',
    'security',
  ]) {
    testWidgets(
      'retained selection $variant is exact read-only at narrow 200 percent text',
      (t) async {
        final api = ReviewApi(Admission());
        if (variant == 'mismatch') {
          api.reportRows = [
            DeviceRepairInfo.fromJson(
              deviceRow(targetId)..['node_id'] = 'changed-node',
            ),
          ];
        }
        if (variant == 'duplicate') {
          api.retainedRoots = [
            ...await api.admission.run(1, api.roots),
            ...await api.admission.run(1, api.roots),
          ];
        }
        api.corruptRoots = variant == 'unreadable';
        if (variant == 'security') api.reportFailure = 'PRIVATE_CANARY';
        Object? result;
        await open(
          t,
          api: api,
          width: 360,
          scale: 2,
          onResult: (value) => result = value,
        );
        final button = find.byKey(const ValueKey('open-retained-$targetId'));
        if (variant == 'unreadable' || variant == 'security') {
          expect(button, findsNothing);
        } else {
          await t.ensureVisible(button);
          await t.pumpAndSettle();
          expect(t.getSize(button).height, greaterThanOrEqualTo(48));
          expect(
            t.widget<TextButton>(button).onPressed,
            variant == 'valid' ? isNotNull : isNull,
          );
          if (variant == 'valid') {
            final reads = api.reads, roots = api.rootReads;
            await t.tap(button);
            await t.pumpAndSettle();
            expect(result, isA<OpenRetainedSpace>());
            final selected = result! as OpenRetainedSpace;
            expect(selected.deviceId, targetId);
            expect(selected.rootId, 'root');
            expect(selected.nodeId, 'retained-node');
            expect(api.reads, reads);
            expect(api.rootReads, roots);
          }
        }
        expect(api.writes, 0);
        expect(api.revokes, 0);
        expect(t.takeException(), isNull);
      },
    );
  }

  for (final width in [800.0, 360.0]) {
    testWidgets('exact retirement group expands and restores at $width', (
      t,
    ) async {
      final api = ReviewApi(Admission())..retired = true;
      await open(t, api: api, width: width, scale: width == 360 ? 2 : 1);
      expect(find.textContaining('CURRENT · LIVE'), findsOneWidget);
      expect(find.textContaining('ID: $targetId'), findsNothing);
      expect(find.text('Review restoration'), findsNothing);
      expect(find.text('Show retained identities (1)'), findsOneWidget);
      expect(
        find.textContaining('not proof of one installation'),
        findsOneWidget,
      );
      final reads = api.reads;
      await tap(t, 'Show retained identities (1)');
      expect(find.textContaining('ID: $targetId'), findsOneWidget);
      expect(
        find.textContaining('Retained space: retained-node'),
        findsOneWidget,
      );
      expect(find.text('Security revoke…'), findsNWidgets(2));
      expect(api.reads, reads);
      expect(api.writes, 0);
      await tap(t, 'Hide retained identities (1)');
      expect(find.textContaining('ID: $targetId'), findsNothing);
      await select(t, true);
      expect(api.writes, 0); // Expanding/selecting is read-only.
      await tap(t, 'Confirm restore');
      expect(api.writes, 1);
      expect(api.retired, false);
      expect(find.textContaining('ID: $targetId'), findsOneWidget);
      expect(find.text('Show retained identities (1)'), findsNothing);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets(
    'same label platform and even key do not infer retirement links',
    (t) async {
      const third = '00000000-0000-4000-8000-000000000003';
      final api = ReviewApi(Admission())
        ..reportRows = [
          device(targetId),
          device(canonicalId),
          device(third, key: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='),
        ]
        ..retainedRoots = [
          for (final id in [targetId, canonicalId, third])
            AccountRoot(
              rootId: id,
              kind: 'device',
              nodeId: id,
              nameEnc: 'sealed',
              deviceId: id,
              deviceName: 'Same local label',
            ),
        ];
      await open(t, api: api);
      for (final id in [targetId, canonicalId, third]) {
        expect(find.textContaining('ID: $id'), findsOneWidget);
      }
      expect(find.text('Same local label'), findsNWidgets(3));
      expect(find.textContaining('Unlinked identity'), findsNWidgets(3));
      expect(find.textContaining('Show retained identities'), findsNothing);
      expect(api.writes, 0);
    },
  );

  testWidgets('each exact canonical owns only its declared children', (
    t,
  ) async {
    const otherCanonical = '00000000-0000-4000-8000-000000000003';
    const childA = '00000000-0000-4000-8000-000000000004';
    const childB = '00000000-0000-4000-8000-000000000005';
    final api = ReviewApi(Admission())
      ..reportRows = [
        device(targetId, retired: true),
        device(canonicalId, current: true),
        device(otherCanonical),
        device(childA, retired: true),
        DeviceRepairInfo.fromJson(
          deviceRow(childB, retired: true)..['retired_to'] = otherCanonical,
        ),
      ];
    await open(t, api: api);
    expect(find.text('Show retained identities (2)'), findsOneWidget);
    expect(find.text('Show retained identities (1)'), findsOneWidget);
    await tap(t, 'Show retained identities (2)');
    expect(find.textContaining('ID: $targetId'), findsOneWidget);
    expect(find.textContaining('ID: $childA'), findsOneWidget);
    expect(find.textContaining('ID: $childB'), findsNothing);
    await tap(t, 'Show retained identities (1)');
    expect(find.textContaining('ID: $childB'), findsOneWidget);
    await tap(t, 'Reload report');
    for (final id in [targetId, childA, childB]) {
      expect(find.textContaining('ID: $id'), findsNothing);
    }
    expect(api.reads, 2);
    expect(api.writes, 0);
  });

  testWidgets('expanded retired child retains separate security revocation', (
    t,
  ) async {
    final api = ReviewApi(Admission())..retired = true;
    await open(t, api: api);
    await tap(t, 'Show retained identities (1)');
    final security = find.widgetWithText(TextButton, 'Security revoke…').last;
    await t.ensureVisible(security);
    await t.tap(security);
    await t.pumpAndSettle();
    expect(find.textContaining('Revoke $targetId?'), findsOneWidget);
    await tap(t, 'Security revoke');
    expect(api.revokes, 1);
    expect(api.writes, 0);
  });

  testWidgets('orphan self chain and revoked references remain separate', (
    t,
  ) async {
    const ids = [
      '00000000-0000-4000-8000-000000000003',
      '00000000-0000-4000-8000-000000000004',
      '00000000-0000-4000-8000-000000000005',
      '00000000-0000-4000-8000-000000000006',
      '00000000-0000-4000-8000-000000000007',
      '00000000-0000-4000-8000-000000000008',
    ];
    DeviceRepairInfo linked(String id, String to, {bool revoked = false}) =>
        DeviceRepairInfo.fromJson(
          deviceRow(id, retired: true, revoked: revoked)..['retired_to'] = to,
        );
    final api = ReviewApi(Admission())
      ..reportRows = [
        device(canonicalId, current: true),
        linked(ids[0], '00000000-0000-4000-8000-000000000009'), // Missing.
        linked(ids[1], ids[1]), // Self-reference.
        linked(ids[2], ids[3]), linked(ids[3], canonicalId), // Chain.
        device(ids[4], revoked: true), linked(ids[5], ids[4]),
        linked(targetId, canonicalId, revoked: true),
      ];
    await open(t, api: api, width: 360, scale: 2);
    for (final id in [canonicalId, targetId, ...ids]) {
      expect(find.textContaining('ID: $id'), findsOneWidget);
    }
    expect(find.textContaining('Show retained identities'), findsNothing);
    expect(
      find.textContaining('Retirement link not grouped'),
      findsNWidgets(6),
    );
    expect(t.takeException(), isNull);
    expect(api.writes, 0);
  });

  testWidgets(
    'explicit canonical, cancel, retire, fresh restore, idle admission free',
    (t) async {
      final api = await open(t);
      expect(api.admission.active, 0);
      expect(find.textContaining('CURRENT · LIVE'), findsOneWidget);
      await tap(t, 'Review retirement');
      expect(
        t
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Confirm retirement'),
            )
            .onPressed,
        isNull,
      );
      await tap(t, 'Cancel');
      expect(api.writes, 0);
      await select(t, false);
      await tap(t, 'Confirm retirement');
      expect(api.writes, 1);
      expect(api.reads, 2);
      expect(find.textContaining('Verified refreshed'), findsOneWidget);
      await select(t, true);
      await tap(t, 'Confirm restore');
      expect(api.writes, 2);
      expect(api.revision, 9);
      expect(api.retired, false);
      expect(api.admission.active, 0);
    },
  );
  testWidgets('narrow 200 percent review and confirmation remain scrollable', (
    t,
  ) async {
    final api = await open(t, width: 360, scale: 2);
    await select(t, false);
    await tap(t, 'Confirm retirement');
    expect(api.writes, 1);
    expect(t.takeException(), isNull);
    await tap(t, 'Close');
    expect(find.byType(DeviceReviewDialog), findsNothing);
  });
  testWidgets(
    'ambiguous failure is redacted and actions require explicit reload',
    (t) async {
      final api = await open(t);
      api.fail = true;
      await select(t, false);
      await tap(t, 'Confirm retirement');
      expect(api.writes, 1);
      expect(api.reads, 1);
      expect(find.textContaining('PRIVATE_CANARY'), findsNothing);
      expect(find.textContaining('Outcome unconfirmed'), findsOneWidget);
      expect(
        t
            .widget<TextButton>(
              find.widgetWithText(TextButton, 'Review retirement'),
            )
            .onPressed,
        isNull,
      );
      await tap(t, 'Reload report');
      expect(api.reads, 2);
      expect(api.writes, 1);
    },
  );
  testWidgets(
    'security-only overflow output is paged without enabling repair',
    (t) async {
      final api = ReviewApi(Admission())
        ..reportFailure = 'overflow'
        ..extraSecurityRows = 100;
      await open(t, api: api);
      expect(find.text('Security revoke…'), findsNWidgets(100));
      await tap(t, 'Next devices');
      expect(find.text('Security revoke…'), findsOneWidget);
      expect(find.text('Review retirement'), findsNothing);
      expect(api.writes, 0);
      expect(api.admission.active, 0);
    },
  );
  for (final failure in ['old backend', 'report overflow', 'corrupt label']) {
    testWidgets('security fallback survives $failure without repair actions', (
      t,
    ) async {
      final api = ReviewApi(Admission());
      if (failure == 'corrupt label') {
        api.corruptRoots = true;
      } else {
        api.reportFailure = failure;
      }
      await open(t, api: api);
      expect(find.text('Review retirement'), findsNothing);
      expect(find.text('Review restoration'), findsNothing);
      await tap(t, 'Security revoke…');
      await tap(t, 'Security revoke');
      expect(api.revokes, 1);
      expect(api.writes, 0);
      expect(find.byType(DeviceReviewDialog), findsNothing);
    });
  }
  for (final change in ['missing', 'revision', 'revoked', 'retired', 'key']) {
    testWidgets('canonical $change readback is unconfirmed', (t) async {
      final api = await open(t);
      api.canonicalChange = change;
      await select(t, false);
      await tap(t, 'Confirm retirement');
      expect(find.textContaining('Outcome unconfirmed'), findsOneWidget);
      expect(find.textContaining('Verified refreshed'), findsNothing);
    });
  }
  test('security revoked notice takes precedence over retired', () {
    final root = AccountRoot(
      rootId: 'root',
      kind: 'device',
      nodeId: 'node',
      nameEnc: '',
      deviceRetired: true,
      deviceRevoked: true,
    );
    expect(staleSpaceWriteNotice(root), contains('was revoked'));
  });

  testWidgets('readback root mismatch blocks further actions', (t) async {
    final api = await open(t);
    api.wrongReadback = true;
    await select(t, false);
    await tap(t, 'Confirm retirement');
    expect(find.textContaining('Outcome unconfirmed'), findsOneWidget);
    expect(api.writes, 1);
  });
  testWidgets('reload invalidates pending canonical selection', (t) async {
    final api = await open(t);
    await select(t, false);
    final staleConfirm = t
        .widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Confirm retirement'),
        )
        .onPressed!;
    await tap(t, 'Reload report');
    expect(find.text('Confirm retirement'), findsNothing);
    await select(t, false);
    staleConfirm();
    await t.pumpAndSettle();
    expect(api.writes, 0);
  });
  testWidgets(
    'disposal during report prevents subsequent root/crypto requests',
    (t) async {
      final api = ReviewApi(Admission())..wait = Completer<void>();
      await open(t, api: api);
      expect(api.admission.active, 1);
      await t.pumpWidget(const SizedBox());
      api.wait!.complete();
      await t.pumpAndSettle();
      expect(api.rootReads, 0);
      expect(api.admission.active, 0);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'active write drains; disposal suppresses readback and stale callbacks',
    (t) async {
      final api = await open(t);
      await select(t, false);
      api.writeWait = Completer<void>();
      final confirm = t
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Confirm retirement'),
          )
          .onPressed!;
      confirm();
      await t.pump();
      expect(api.admission.active, 1);
      expect(
        t
            .widget<TextButton>(find.widgetWithText(TextButton, 'Close'))
            .onPressed,
        isNull,
      );
      var drained = false;
      final drain = api.admission.drain(1).then((_) => drained = true);
      await t.pumpWidget(const SizedBox());
      confirm(); // A retained callback must not admit work after disposal.
      expect(api.writes, 1);
      expect(drained, false);
      api.writeWait!.complete();
      await t.pumpAndSettle();
      await drain;
      expect(drained, true);
      expect(api.reads, 1);
      expect(api.rootReads, 1);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('session drain denies reload, idle dialog does not block drain', (
    t,
  ) async {
    final api = await open(t);
    await api.admission.drain(1);
    await tap(t, 'Reload report');
    expect(api.reads, 1);
    expect(find.textContaining('Device review unavailable.'), findsOneWidget);
  });
  test('decrypted roots preserve retirement fields and notices', () async {
    final api = _RootsApi();
    final roots = await AccountRootsService(
      api: api,
      sealName: (_, name) => name,
      openName: (_, __) => 'Opened',
    ).refresh();
    expect(roots.single.deviceName, 'Opened');
    expect(roots.single.deviceRetired, true);
    expect(roots.single.deviceRetiredTo, canonicalId);
    expect(roots.single.deviceRetiredAt, 'timestamp');
    expect(accountRootStatus(roots.single), contains('retired'));
    expect(
      staleSpaceWriteNotice(roots.single),
      contains('no files were merged or deleted'),
    );
  });
}

class _RootsApi extends ApiClient {
  _RootsApi() : super(baseUrl: 'http://unused.invalid');
  @override
  Future<List<AccountRoot>> listRoots() async => [
    AccountRoot.fromJson({
      'root_id': 'root',
      'kind': 'device',
      'node_id': 'node',
      'name_enc': 'sealed',
      'device_retired': true,
      'device_retired_to': canonicalId,
      'device_retired_at': 'timestamp',
    }),
  ];
}
