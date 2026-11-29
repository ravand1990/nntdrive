import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:nntdrive/api.dart';
import 'device_repair_fixtures.dart';

// Real HTTP in a plain test isolate; never initialize a widget binding here.
void main() {
  Future<ApiClient> serve(Future<void> Function(HttpRequest) handler) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(handler);
    addTearDown(() => server.close(force: true));
    return ApiClient(
      baseUrl: 'http://${server.address.host}:${server.port}',
      token: 'fixture-token',
    );
  }

  Future<void> reply(HttpRequest r, Object body, {int status = 200}) async {
    r.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await r.response.close();
  }

  test(
    'exact guarded retire and restore payloads; fresh paginated read-back',
    () async {
      var revision = 7;
      var retired = false;
      final writes = <String>[];
      final cursors = <String?>[];
      final api = await serve((r) async {
        expect(r.headers.value('authorization'), 'Bearer fixture-token');
        if (r.method == 'GET') {
          expect(r.uri.path, '/api/v1/devices/duplicate-report');
          final after = r.uri.queryParameters['after'];
          cursors.add(after);
          await reply(r, {
            'devices': [
              after == null
                  ? deviceRow(targetId, revision: revision, retired: retired)
                  : deviceRow(canonicalId, current: true),
            ],
            'next': after == null ? targetId : null,
          });
        } else {
          writes.add(r.uri.path);
          expect(r.method, 'POST');
          expect(jsonDecode(await utf8.decoder.bind(r).join()), {
            'canonical_device_id': canonicalId,
            'expected_revision': revision,
            'canonical_revision': 7,
          });
          retired = r.uri.path.endsWith('/retire');
          revision++;
          await reply(r, {
            'device_id': targetId,
            'retired_to': retired ? canonicalId : null,
            'repair_revision': revision,
            'tokens_restored': false,
          });
        }
      });
      var report = await api.duplicateDeviceReport();
      expect(report.map((d) => d.id), [targetId, canonicalId]);
      await api.repairDevice(report.first, report.last, restore: false);
      report = await api.duplicateDeviceReport();
      expect(report.first.retiredTo, canonicalId);
      expect(report.first.revision, 8);
      await api.repairDevice(report.first, report.last, restore: true);
      report = await api.duplicateDeviceReport();
      expect(report.first.retired, false);
      expect(report.first.revision, 9);
      expect(writes, [
        '/api/v1/devices/$targetId/retire',
        '/api/v1/devices/$targetId/restore',
      ]);
      expect(cursors, [null, targetId, null, targetId, null, targetId]);
    },
  );

  for (final status in [401, 404, 409, 500]) {
    test(
      'repair $status is redacted, not retried; old report unavailable',
      () async {
        var calls = 0;
        final api = await serve((r) async {
          calls++;
          await reply(r, {'message': 'PRIVATE_REPORT_CANARY'}, status: status);
        });
        await expectLater(
          api.repairDevice(
            device(targetId),
            device(canonicalId),
            restore: false,
          ),
          throwsA(
            predicate(
              (e) =>
                  e is ApiException &&
                  !e.toString().contains('PRIVATE_REPORT_CANARY'),
            ),
          ),
        );
        expect(calls, 1);
        await expectLater(
          api.duplicateDeviceReport(),
          throwsA(isA<ApiException>()),
        );
        expect(calls, 2);
      },
    );
  }
  for (final mode in [
    'repeat',
    'invalid-cursor',
    'missing-next',
    'oversized',
    'invalid-row',
  ]) {
    test('report fails closed for $mode without partial results', () async {
      var calls = 0;
      final api = await serve((r) async {
        calls++;
        await reply(
          r,
          mode == 'oversized'
              ? {'padding': 'x' * 262145}
              : {
                  'devices': [
                    mode == 'invalid-row'
                        ? {'id': 'private-canary'}
                        : deviceRow(targetId),
                  ],
                  if (mode != 'missing-next')
                    'next': mode == 'invalid-cursor'
                        ? 'private-canary'
                        : targetId,
                },
        );
      });
      await expectLater(
        api.duplicateDeviceReport(),
        throwsA(
          predicate(
            (e) =>
                e is ApiException && !e.toString().contains('private-canary'),
          ),
        ),
      );
      expect(calls, mode == 'repeat' ? 2 : 1);
    });
  }
  test(
    'local guard refuses current, distinct, malformed, revoked and retired canonical',
    () async {
      var calls = 0;
      final api = await serve((r) async {
        calls++;
        await reply(r, {});
      });
      for (final pair in [
        (device(targetId, current: true), device(canonicalId)),
        (
          device(targetId, key: base64Encode(List.filled(32, 2))),
          device(canonicalId),
        ),
        (device(targetId, key: 'invalid'), device(canonicalId, key: 'invalid')),
        (device(targetId, revoked: true), device(canonicalId)),
        (device(targetId), device(canonicalId, retired: true)),
      ]) {
        await expectLater(
          api.repairDevice(pair.$1, pair.$2, restore: false),
          throwsA(isA<ApiException>()),
        );
      }
      expect(calls, 0);
    },
  );
  test(
    'pagination stops after ten pages and cancellation prevents another request',
    () async {
      var calls = 0;
      final api = await serve((r) async {
        calls++;
        final id =
            '00000000-0000-4000-8000-${calls.toString().padLeft(12, '0')}';
        await reply(r, {
          'devices': [deviceRow(id)],
          'next': id,
        });
      });
      await expectLater(
        api.duplicateDeviceReport(),
        throwsA(isA<ApiException>()),
      );
      expect(calls, 10);
      await expectLater(
        api.duplicateDeviceReport(shouldContinue: () => calls < 11),
        throwsA(isA<ApiException>()),
      );
      expect(calls, 11);
    },
  );

  test('lost response is ambiguous and never repeats a write', () async {
    var calls = 0;
    final api = await serve((r) async {
      calls++;
      r.response.headers.contentType = ContentType.json;
      r.response.write('{');
      await r.response.close();
    });
    await expectLater(
      api.repairDevice(device(targetId), device(canonicalId), restore: false),
      throwsA(isA<ApiException>()),
    );
    expect(calls, 1);
  });

  test('malformed acknowledgement remains ambiguous, never retries', () async {
    var calls = 0;
    final api = await serve((r) async {
      calls++;
      await reply(r, {'tokens_restored': true});
    });
    await expectLater(
      api.repairDevice(device(targetId), device(canonicalId), restore: false),
      throwsA(isA<ApiException>()),
    );
    expect(calls, 1);
  });
}
