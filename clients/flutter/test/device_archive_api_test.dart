import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:nntdrive/api.dart';
import 'package:nntdrive/native.dart';
import 'device_repair_fixtures.dart';

Map<String, dynamic> archiveRow({bool archived = false, int revision = 3}) =>
    deviceRow(targetId)
      ..['archive_revision'] = revision
      ..['archived_at'] = archived ? '2026-01-03T00:00:00Z' : null;

// No widget binding: real loopback transport and real native authenticated labels.
void main() {
  Future<ApiClient> serve(Future<void> Function(HttpRequest) handler) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(handler);
    addTearDown(() => server.close(force: true));
    return ApiClient(
      baseUrl: 'http://${server.address.host}:${server.port}',
      token: 'fixture',
    );
  }

  Future<void> reply(HttpRequest r, Object body) async {
    r.response.headers.contentType = ContentType.json;
    r.response.write(jsonEncode(body));
    await r.response.close();
  }

  test('old reports lack capability; strict additive archive observations', () {
    expect(device(targetId).archiveSupported, false);
    expect(DeviceRepairInfo.fromJson(archiveRow()).archiveSupported, true);
    for (final field in [
      'archive_revision',
      'archived_at',
      'node_id',
      'last_seen_at',
      'revoked_at',
      'retired_at',
      'retired_to',
    ]) {
      final row = archiveRow()..remove(field);
      expect(
        () => DeviceRepairInfo.fromJson(row),
        throwsA(anything),
        reason: field,
      );
    }
    for (final pair in <(String, Object?)>[
      ('archive_revision', null),
      ('archive_revision', -1),
      ('archive_revision', 1.5),
      ('archive_revision', '3'),
      ('archived_at', true),
      ('archived_at', 'bad'),
      ('archived_at', '2026-02-30T00:00:00Z'),
      ('archived_at', '2026-01-01T24:00:00Z'),
      ('archived_at', '2026-01-01T00:00:00+24:00'),
      ('node_id', '00000000-0000-0000-0000-000000000000'),
      ('last_seen_at', 'private'),
      ('created_at', 'private'),
      ('revoked_at', 'private'),
      ('id', '00000000-0000-0000-0000-000000000000'),
      ('node_id', 'not-a-uuid'),
    ]) {
      expect(
        () => DeviceRepairInfo.fromJson(archiveRow()..[pair.$1] = pair.$2),
        throwsA(anything),
        reason: pair.toString(),
      );
    }
  });

  test(
    'opaque archive/unarchive HTTP guards and native retained-label preservation',
    () async {
      final bridge = NativeBridge.instance;
      const password = 'archive fixture password';
      final keys = bridge.generateAccount(password);
      final handle =
          bridge.unlock(jsonEncode(keys['keyfile']), password)['handle'] as int;
      addTearDown(() => bridge.lock(handle));
      final sealed = bridge.sealName(
        handle,
        canonicalId,
        'PRIVATE_ARCHIVE_LABEL',
      );
      var archived = false, revision = 3;
      final bodies = <Map<String, dynamic>>[];
      final api = await serve((r) async {
        expect(r.headers.value('authorization'), 'Bearer fixture');
        if (r.method == 'GET') {
          if (r.uri.path.endsWith('/roots')) {
            await reply(r, {
              'roots': [
                {
                  'root_id': targetId,
                  'kind': 'device',
                  'device_id': targetId,
                  'node_id': canonicalId,
                  'name_enc': sealed,
                },
              ],
            });
          } else {
            await reply(r, {
              'devices': [
                archiveRow(archived: archived, revision: revision)
                  ..['node_id'] = canonicalId,
              ],
              'next': null,
            });
          }
        } else {
          expect(r.method, 'POST');
          expect(r.uri.path, '/api/v1/devices/$targetId/set-archive');
          final body =
              jsonDecode(await utf8.decoder.bind(r).join())
                  as Map<String, dynamic>;
          expect(body, {
            'archived': !archived,
            'expected_archive_revision': revision,
            'expected_repair_revision': 7,
            'expected_last_seen_at': null,
            'expected_node_id': canonicalId,
          });
          bodies.add(body);
          archived = !archived;
          revision++;
          await reply(r, {
            'device_id': targetId,
            'archived_at': archived ? '2026-01-03T00:00:00Z' : null,
            'archive_revision': revision,
          });
        }
      });
      for (final desired in [true, false]) {
        final before = (await api.duplicateDeviceReport()).single;
        final ack = await api.setDeviceArchive(before, archived: desired);
        final after = (await api.duplicateDeviceReport()).single;
        expect(after.archived, desired);
        expect(after.archiveRevision, ack.revision);
        expect(after.revision, before.revision);
        expect(after.nodeId, before.nodeId);
        final root = (await api.listRoots()).single;
        expect(root.nameEnc, sealed);
        expect(
          bridge.openName(handle, root.nodeId, root.nameEnc),
          'PRIVATE_ARCHIVE_LABEL',
        );
      }
      expect(bodies, hasLength(2));
      expect(jsonEncode(bodies), isNot(contains('PRIVATE_ARCHIVE_LABEL')));
    },
  );

  for (final mode in [
    '401',
    '404',
    '409',
    '500',
    'lost-before',
    'lost-after',
    'wrong-id',
    'wrong-state',
    'wrong-revision',
    'missing-at',
    'extra',
  ]) {
    test('archive $mode is redacted and one attempt only', () async {
      var calls = 0;
      var committed = false;
      final api = await serve((r) async {
        calls++;
        await utf8.decoder.bind(r).join();
        if (mode.startsWith('lost')) {
          committed = mode == 'lost-after';
          final socket = await r.response.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        final status = int.tryParse(mode);
        if (status != null) {
          r.response.statusCode = status;
          await reply(r, {'message': 'PRIVATE_CANARY'});
          return;
        }
        final result = <String, dynamic>{
          'device_id': targetId,
          'archived_at': '2026-01-03T00:00:00Z',
          'archive_revision': 4,
        };
        if (mode == 'wrong-id') result['device_id'] = canonicalId;
        if (mode == 'wrong-state') result['archived_at'] = null;
        if (mode == 'wrong-revision') result['archive_revision'] = 3;
        if (mode == 'missing-at') result.remove('archived_at');
        if (mode == 'extra') result['tokens_restored'] = true;
        await reply(r, result);
      });
      await expectLater(
        api.setDeviceArchive(
          DeviceRepairInfo.fromJson(archiveRow()),
          archived: true,
        ),
        throwsA(
          predicate(
            (e) =>
                e is ApiException && !e.toString().contains('PRIVATE_CANARY'),
          ),
        ),
      );
      expect(calls, 1);
      expect(committed, mode == 'lost-after');
    });
  }

  test(
    'absent root and last seen are explicit null; local current/old/same-state guards',
    () async {
      var calls = 0;
      final api = await serve((r) async {
        calls++;
        expect(jsonDecode(await utf8.decoder.bind(r).join()), {
          'archived': true,
          'expected_archive_revision': 3,
          'expected_repair_revision': 7,
          'expected_last_seen_at': null,
          'expected_node_id': null,
        });
        await reply(r, {
          'device_id': targetId,
          'archived_at': '2026-01-03T00:00:00Z',
          'archive_revision': 4,
        });
      });
      await api.setDeviceArchive(
        DeviceRepairInfo.fromJson(archiveRow()),
        archived: true,
      );
      for (final row in [
        deviceRow(targetId),
        archiveRow()..['current'] = true,
        archiveRow(archived: true),
      ]) {
        await expectLater(
          api.setDeviceArchive(DeviceRepairInfo.fromJson(row), archived: true),
          throwsA(isA<ApiException>()),
        );
      }
      expect(calls, 1);
    },
  );
}
