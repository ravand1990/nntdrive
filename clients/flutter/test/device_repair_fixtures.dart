import 'dart:convert';
import 'package:nntdrive/api.dart';

const targetId = '00000000-0000-4000-8000-000000000001';
const canonicalId = '00000000-0000-4000-8000-000000000002';
Map<String, dynamic> deviceRow(
  String id, {
  bool current = false,
  int revision = 7,
  bool retired = false,
  bool revoked = false,
  String? key,
}) => {
  'id': id,
  'platform': 'linux',
  'current': current,
  'public_key': key ?? base64Encode(List.filled(32, 1)),
  'valid_public_key': true,
  'same_key_count': 2,
  'duplicate_candidate': true,
  'repair_revision': revision,
  'node_id': null,
  'created_at': '2026-01-01T00:00:00Z',
  'last_seen_at': null,
  'revoked_at': revoked ? '2026-01-02T00:00:00Z' : null,
  'retired_at': retired ? '2026-01-02T00:00:00Z' : null,
  'retired_to': retired ? canonicalId : null,
};
DeviceRepairInfo device(
  String id, {
  bool current = false,
  int revision = 7,
  bool retired = false,
  bool revoked = false,
  String? key,
}) => DeviceRepairInfo.fromJson(
  deviceRow(
    id,
    current: current,
    revision: revision,
    retired: retired,
    revoked: revoked,
    key: key,
  ),
);
