import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nntdrive/api.dart';
import 'package:nntdrive/device_review_dialog.dart';
import 'device_repair_fixtures.dart';
import 'device_review_dialog_test.dart' show Admission;

class ArchiveApi extends ApiClient {
  ArchiveApi(this.admission) : super(baseUrl: 'http://unused.invalid');
  final Admission admission;
  int reads = 0, writes = 0, revision = 3;
  bool archived = false, current = false, revoked = false, retired = false;
  bool old = false, fail = false, noRoot = false;
  String? sabotage;
  Completer<void>? writeWait, readWait;
  List<DeviceRepairInfo>? rows;
  DeviceRepairInfo row(
    String id, {
    bool archive = false,
    bool isCurrent = false,
    bool isRetired = false,
  }) {
    final j = deviceRow(
      id,
      current: isCurrent,
      retired: isRetired,
      revoked: revoked,
    )..['node_id'] = noRoot ? null : targetId;
    if (!old) {
      j['archive_revision'] = revision;
      j['archived_at'] = archive ? '2026-01-03T00:00:00Z' : null;
    }
    if (writes > 0) {
      switch (sabotage) {
        case 'archive':
          j['archive_revision'] = revision - 1;
        case 'timestamp':
          j['archived_at'] = '2026-01-04T00:00:00Z';
        case 'repair':
          j['repair_revision'] = 8;
        case 'revoked':
          j['revoked_at'] = '2026-01-04T00:00:00Z';
        case 'retired':
          j['retired_to'] = canonicalId;
          j['retired_at'] = '2026-01-04T00:00:00Z';
        case 'key':
          j['public_key'] = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
        case 'activity':
          j['last_seen_at'] = '2026-01-04T00:00:00Z';
        case 'node':
          j['node_id'] = canonicalId;
      }
    }
    return DeviceRepairInfo.fromJson(j);
  }

  @override
  Future<List<DeviceRepairInfo>> duplicateDeviceReport({
    bool Function()? shouldContinue,
  }) async {
    expect(admission.active, 1);
    reads++;
    await readWait?.future;
    return rows ??
        [
          row(
            targetId,
            archive: archived,
            isCurrent: current,
            isRetired: retired,
          ),
        ];
  }

  Future<List<AccountRoot>> roots() async {
    expect(admission.active, 1);
    if (noRoot) return [];
    final root = AccountRoot(
      rootId: writes > 0 && sabotage == 'root' ? 'changed' : 'root',
      kind: 'device',
      nodeId: targetId,
      nameEnc: writes > 0 && sabotage == 'envelope' ? 'changed' : 'sealed',
      deviceId: targetId,
      deviceName: 'Local private label',
      deviceRevoked: revoked,
      deviceRetired: retired,
      deviceRetiredTo: retired ? canonicalId : null,
    );
    return [root, if (writes > 0 && sabotage == 'alias') root];
  }

  @override
  Future<DeviceArchiveResult> setDeviceArchive(
    DeviceRepairInfo target, {
    required bool archived,
  }) async {
    expect(admission.active, 1);
    expect(target.archiveRevision, revision);
    expect(target.revision, 7);
    writes++;
    await writeWait?.future;
    // A failure may already have committed: UI must not undo/retry.
    this.archived = archived;
    revision++;
    if (fail) throw StateError('PRIVATE_CANARY');
    return DeviceArchiveResult(
      target.id,
      archived ? '2026-01-03T00:00:00Z' : null,
      revision,
    );
  }
}

void main() {
  Future<void> open(
    WidgetTester t,
    ArchiveApi api, {
    bool narrow = false,
  }) async {
    t.view.physicalSize = Size(narrow ? 360 : 1000, 1200);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(narrow ? 2 : 1)),
          child: child!,
        ),
        home: Scaffold(
          body: DeviceReviewDialog(
            api: api,
            operations: api.admission,
            handle: 1,
            loadRoots: api.roots,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final f = find.text(label);
    await t.ensureVisible(f);
    await t.tap(f);
    await t.pumpAndSettle();
  }

  Future<void> review(WidgetTester t) => tap(t, 'Review archive');

  testWidgets(
    'confirmed archive and unarchive with fresh guards at narrow 200 percent',
    (t) async {
      final api = ArchiveApi(Admission());
      await open(t, api, narrow: true);
      await review(t);
      expect(api.reads, 2);
      expect(api.writes, 0);
      expect(
        find.textContaining('No files are moved or deleted'),
        findsOneWidget,
      );
      expect(
        find.textContaining('no active installation exclusion'),
        findsOneWidget,
      );
      await tap(t, 'Cancel');
      expect(api.writes, 0);
      await review(t);
      await tap(t, 'Confirm archive');
      expect(api.writes, 1);
      expect(find.textContaining('Verified archived identity'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('review-archive-$targetId')),
        findsNothing,
      );
      await tap(t, 'Show archived identities');
      await tap(t, 'Review unarchive');
      await tap(t, 'Confirm unarchive');
      expect(api.writes, 2);
      expect(
        find.textContaining('Verified unarchived identity'),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  for (final mode in [
    'archive',
    'timestamp',
    'repair',
    'revoked',
    'retired',
    'key',
    'activity',
    'node',
    'root',
    'envelope',
    'alias',
    'lost',
  ]) {
    testWidgets(
      'archive readback $mode requires reload without retry or undo',
      (t) async {
        final api = ArchiveApi(Admission())
          ..sabotage = mode
          ..fail = mode == 'lost';
        await open(t, api);
        await review(t);
        await tap(t, 'Confirm archive');
        expect(api.writes, 1);
        expect(
          find.textContaining('Archive outcome unconfirmed'),
          findsOneWidget,
        );
        expect(find.textContaining('Verified archived identity'), findsNothing);
        if (api.archived) await tap(t, 'Show archived identities');
        final button = find.byKey(const ValueKey('review-archive-$targetId'));
        if (button.evaluate().isNotEmpty) {
          expect(t.widget<TextButton>(button).onPressed, isNull);
        }
        api.sabotage = null;
        api.fail = false;
        await tap(t, 'Reload report');
        expect(api.writes, 1);
        expect(find.textContaining('Verified archived identity'), findsNothing);
      },
    );
  }

  testWidgets(
    'archive section precedence never hides unarchived retired children; current visible once',
    (t) async {
      final api = ArchiveApi(Admission())..noRoot = true;
      api.rows = [
        api.row(canonicalId, archive: true, isCurrent: true),
        api.row(targetId, isRetired: true),
      ];
      await open(t, api, narrow: true);
      expect(
        find.text('Archived identities (1) · loaded report only'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('review-archive-$targetId')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('review-archive-$canonicalId')),
        findsOneWidget,
      );
      expect(find.text('Show retained identities (1)'), findsNothing);
      expect(find.textContaining('Retired to: $canonicalId'), findsOneWidget);
      await tap(t, 'Show archived identities');
      expect(
        find.byKey(const ValueKey('review-archive-$canonicalId')),
        findsOneWidget,
      );
      expect(api.writes, 0);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'old server has security controls and no archive action; current archive prohibited',
    (t) async {
      final api = ArchiveApi(Admission())..old = true;
      await open(t, api);
      expect(find.text('Review archive'), findsNothing);
      expect(find.text('Security revoke…'), findsOneWidget);
      api.old = false;
      api.current = true;
      await tap(t, 'Reload report');
      expect(find.text('Review archive'), findsNothing);
    },
  );

  testWidgets(
    'Back and barrier cancel archive without writes; stale callback rejected',
    (t) async {
      final api = ArchiveApi(Admission());
      await open(t, api);
      final callback = t
          .widget<TextButton>(
            find.byKey(const ValueKey('review-archive-$targetId')),
          )
          .onPressed!;
      await review(t);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(api.writes, 0);
      callback();
      await t.pumpAndSettle();
      expect(find.text('Confirm archive'), findsNothing);
      await review(t);
      await t.tapAt(const Offset(1, 1));
      await t.pumpAndSettle();
      expect(api.writes, 0);
    },
  );

  testWidgets(
    'session drain owns admitted archive and suppresses late publication/readback',
    (t) async {
      final api = ArchiveApi(Admission())..writeWait = Completer<void>();
      await open(t, api);
      await review(t);
      await t.tap(find.text('Confirm archive'));
      await t.pump();
      expect(api.writes, 1);
      var drained = false;
      final drain = api.admission.drain(1).then((_) => drained = true);
      await t.pump();
      expect(drained, false);
      api.writeWait!.complete();
      await t.pump();
      await drain;
      expect(drained, true);
      expect(api.reads, 2);
      expect(find.textContaining('Verified archived identity'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'disposal during fresh archive observation sends no write or confirmation',
    (t) async {
      final api = ArchiveApi(Admission());
      await open(t, api);
      api.readWait = Completer<void>();
      final callback = t
          .widget<TextButton>(
            find.byKey(const ValueKey('review-archive-$targetId')),
          )
          .onPressed!;
      callback();
      await t.pump();
      await t.pumpWidget(const SizedBox());
      api.readWait!.complete();
      await api.admission.drain(1);
      expect(api.writes, 0);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'archived retired child is separate and security controls survive expansion',
    (t) async {
      final api = ArchiveApi(Admission())..noRoot = true;
      api.rows = [
        api.row(targetId, archive: true, isRetired: true),
        api.row(canonicalId, isCurrent: true),
      ];
      await open(t, api);
      expect(
        find.byKey(const ValueKey('review-archive-$targetId')),
        findsNothing,
      );
      expect(find.text('Show retained identities (1)'), findsNothing);
      final reads = api.reads;
      await tap(t, 'Show archived identities');
      expect(
        find.byKey(const ValueKey('review-archive-$targetId')),
        findsOneWidget,
      );
      expect(find.textContaining('Retired to: $canonicalId'), findsOneWidget);
      expect(find.text('Security revoke…'), findsNWidgets(2));
      expect(api.reads, reads);
      expect(api.writes, 0);
    },
  );

  testWidgets(
    'session closing before confirmation and obsolete callbacks admit no archive',
    (t) async {
      final api = ArchiveApi(Admission());
      await open(t, api);
      await review(t);
      await api.admission.drain(1);
      await tap(t, 'Confirm archive');
      expect(api.writes, 0);
      expect(find.textContaining('Verified archived identity'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  for (final state in ['revoked', 'retired', 'missing-root']) {
    testWidgets('explicit archive/unarchive preserves $state state', (t) async {
      final api = ArchiveApi(Admission())
        ..revoked = state == 'revoked'
        ..retired = state == 'retired'
        ..noRoot = state == 'missing-root';
      await open(t, api);
      // Retired target with absent canonical stays separate, not inferred/grouped.
      await review(t);
      await tap(t, 'Confirm archive');
      expect(find.textContaining('Verified archived identity'), findsOneWidget);
      await tap(t, 'Show archived identities');
      await tap(t, 'Review unarchive');
      await tap(t, 'Confirm unarchive');
      expect(
        find.textContaining('Verified unarchived identity'),
        findsOneWidget,
      );
      expect(api.writes, 2);
    });
  }
}
