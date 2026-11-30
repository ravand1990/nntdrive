// Typed client for the NNTDrive backend.
//
// All content sent through this client is ciphertext. Encryption, chunking,
// erasure coding and the sync engine live in the Rust core; until the native
// bridge (see crypto_service.dart) is built, content operations are disabled.

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

class ApiException implements Exception {
  ApiException(this.status, this.code, this.message);
  final int status;
  final String code;
  final String message;
  @override
  String toString() => '$code ($status): $message';
}

class AccountInfo {
  AccountInfo(this.id, this.email, this.displayName, this.isAdmin, this.quota, this.used);
  final String id;
  final String email;
  final String displayName;
  final bool isAdmin;
  final int? quota;
  final int used;
  List<DeviceInfo> devices = [];

  factory AccountInfo.fromJson(Map<String, dynamic> j) => AccountInfo(
        j['account_id'] as String,
        j['email'] as String? ?? '',
        j['display_name'] as String? ?? '',
        j['is_admin'] as bool? ?? false,
        j['quota_bytes'] as int?,
        j['used_bytes'] as int? ?? 0,
      );
}

class RemoteFile {
  RemoteFile(this.id, this.parentId, this.nameEnc, this.isDir, this.size, this.favorite, this.revision, this.currentVersion, {this.updatedAt});
  final String id;
  final String? parentId;
  final String nameEnc; // sealed bytes, base64
  final bool isDir;
  final int size;
  final bool favorite;
  final int revision;
  final String? currentVersion;
  /// Server namespace modification time; not a verified content timestamp.
  final DateTime? updatedAt;

  factory RemoteFile.fromJson(Map<String, dynamic> j) => RemoteFile(
        j['id'] as String,
        j['parent_id'] as String?,
        j['name_enc'] as String? ?? '',
        j['is_dir'] as bool? ?? false,
        j['size'] as int? ?? 0,
        j['favorite'] as bool? ?? false,
        j['revision'] as int? ?? 0,
        j['current_version'] as String?,
        updatedAt: DateTime.tryParse(j['updated_at'] as String? ?? ''),
      );
}

/// One deleted node as the backend's trash view reports it.
///
/// The name is still a sealed envelope: the page decrypts it locally and the
/// server never learns it.
class TrashEntry {
  TrashEntry(
    this.id,
    this.parentId,
    this.nameEnc,
    this.isDir,
    this.size,
    this.deletedAt,
    this.expiresAt,
    this.daysLeft, {
    required this.expired,
    required this.parentPresent,
  });

  final String id;
  final String? parentId;
  final String nameEnc;
  final bool isDir;
  final int size;
  final DateTime? deletedAt;
  final DateTime? expiresAt;
  final int daysLeft;
  final bool expired;

  /// Whether the folder this item was deleted from is still there. When it is
  /// not, restoring needs an explicit destination.
  final bool parentPresent;

  factory TrashEntry.fromJson(Map<String, dynamic> j) => TrashEntry(
        j['id'] as String,
        j['parent_id'] as String?,
        j['name_enc'] as String? ?? '',
        j['is_dir'] as bool? ?? false,
        j['size'] as int? ?? 0,
        DateTime.tryParse(j['deleted_at'] as String? ?? ''),
        DateTime.tryParse(j['expires_at'] as String? ?? ''),
        j['days_left'] as int? ?? 0,
        expired: j['expired'] as bool? ?? false,
        parentPresent: j['parent_present'] as bool? ?? true,
      );
}

/// The account's trash plus the retention window it is measured against.
class TrashListing {
  TrashListing(this.retentionDays, this.files);
  final int retentionDays;
  final List<TrashEntry> files;
}

/// How many files a rewind date would change, leave alone or skip.
class RewindCounts {
  RewindCounts(this.rewind, this.unchanged, this.createdAfter,
      this.pendingReferences);
  final int rewind;
  final int unchanged;

  /// Files that did not exist yet at that date; a rewind never deletes them.
  final int createdAfter;

  /// Files whose stored content references are still pending, so the core
  /// cannot serve that older version safely yet.
  final int pendingReferences;

  factory RewindCounts.fromJson(Map<String, dynamic> j) => RewindCounts(
        j['rewind'] as int? ?? 0,
        j['unchanged'] as int? ?? 0,
        j['created_after'] as int? ?? 0,
        j['pending_references'] as int? ?? 0,
      );
}

/// One file a rewind would put back to an earlier version.
class RewindItem {
  RewindItem(this.id, this.parentId, this.nameEnc, this.currentVersion,
      this.targetRevision, this.currentSize, this.targetSize,
      this.targetCreatedAt);
  final String id;
  final String? parentId;

  /// Sealed name envelope; opened only on the device.
  final String nameEnc;
  final String? currentVersion;
  final String targetRevision;
  final int currentSize;
  final int targetSize;
  final DateTime? targetCreatedAt;

  factory RewindItem.fromJson(Map<String, dynamic> j) => RewindItem(
        j['id'] as String,
        j['parent_id'] as String?,
        j['name_enc'] as String? ?? '',
        j['current_version'] as String?,
        j['target_revision'] as String,
        j['current_size'] as int? ?? 0,
        j['target_size'] as int? ?? 0,
        DateTime.tryParse(j['target_created_at'] as String? ?? ''),
      );
}

/// A rewind plan: the counts for the whole scope and one page of changes.
class RewindPreview {
  RewindPreview(this.before, this.scopeId, this.counts, this.items, this.next);
  final DateTime? before;
  final String? scopeId;
  final RewindCounts counts;
  final List<RewindItem> items;

  /// Cursor for the next page of changes, or null when this page is all of it.
  final String? next;

  factory RewindPreview.fromJson(Map<String, dynamic> j) => RewindPreview(
        DateTime.tryParse(j['before'] as String? ?? ''),
        j['scope'] as String?,
        RewindCounts.fromJson(
            (j['counts'] as Map<String, dynamic>?) ?? const {}),
        (j['items'] as List? ?? [])
            .map((i) => RewindItem.fromJson(i as Map<String, dynamic>))
            .toList(),
        j['next'] as String?,
      );
}

/// What a confirmed rewind actually changed.
class RewindResult {
  RewindResult(this.applied, this.unchanged, this.failed);
  final int applied;
  final int unchanged;

  /// Items the server refused, with a short reason and no file names.
  final List<({String id, String reason})> failed;

  factory RewindResult.fromJson(Map<String, dynamic> j) => RewindResult(
        j['applied'] as int? ?? 0,
        j['unchanged'] as int? ?? 0,
        (j['failed'] as List? ?? [])
            .map((f) => (
                  id: (f as Map<String, dynamic>)['id'] as String? ?? '',
                  reason: f['reason'] as String? ?? 'not changed',
                ))
            .toList(),
      );
}

bool _deviceUuid(String value) => RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$').hasMatch(value);

/// Account-private observations, retained only in session RAM.
bool _archiveTimestamp(String value) {
  final match = RegExp(r'^(\d{4})-(\d\d)-(\d\d)[Tt](\d\d):(\d\d):(\d\d)(?:\.\d+)?(?:[Zz]|[+-](\d\d):(\d\d))$').firstMatch(value);
  if (match == null) return false;
  final parts = [for (var i = 1; i <= 6; i++) int.parse(match[i]!)];
  final date = DateTime.utc(parts[0], parts[1], parts[2]);
  return date.year == parts[0] && date.month == parts[1] && date.day == parts[2] &&
      parts[3] < 24 && parts[4] < 60 && parts[5] < 60 &&
      (match[7] == null || (int.parse(match[7]!) < 24 && int.parse(match[8]!) < 60)) &&
      DateTime.tryParse(value) != null;
}

class DeviceArchiveResult {
  const DeviceArchiveResult(this.deviceId, this.archivedAt, this.revision);
  final String deviceId;
  final String? archivedAt;
  final int revision;
}

class DeviceRepairInfo {
  DeviceRepairInfo.fromJson(Map<String, dynamic> j)
      : id = j['id'] as String, platform = j['platform'] as String,
        current = j['current'] as bool, publicKey = j['public_key'] as String,
        validPublicKey = j['valid_public_key'] as bool,
        sameKeyCount = j['same_key_count'] as int,
        duplicateCandidate = j['duplicate_candidate'] as bool,
        revision = j['repair_revision'] as int,
        nodeId = j['node_id'] as String?,
        createdAt = j['created_at'] as String,
        lastSeenAt = j['last_seen_at'] as String?,
        revokedAt = j['revoked_at'] as String?,
        retiredAt = j['retired_at'] as String?,
        retiredTo = j['retired_to'] as String?,
        archiveRevision = j['archive_revision'] as int?,
        archivedAt = j['archived_at'] as String? {
    if (j.containsKey('archive_revision') || j.containsKey('archived_at')) {
      if (!j.containsKey('archive_revision') || !j.containsKey('archived_at') ||
          archiveRevision == null || archiveRevision! < 0 ||
          archiveRevision! > 9223372036854775807 ||
          revision < 0 || revision > 9223372036854775807 ||
          id == '00000000-0000-0000-0000-000000000000' ||
          !j.containsKey('revoked_at') || !j.containsKey('retired_at') ||
          !j.containsKey('retired_to') || !_archiveTimestamp(createdAt) ||
          (revokedAt != null && !_archiveTimestamp(revokedAt!)) ||
          (retiredAt != null && !_archiveTimestamp(retiredAt!)) ||
          (archivedAt != null && !_archiveTimestamp(archivedAt!)) ||
          !j.containsKey('last_seen_at') || !j.containsKey('node_id') ||
          (lastSeenAt != null && !_archiveTimestamp(lastSeenAt!)) ||
          (nodeId != null && (!_deviceUuid(nodeId!) || nodeId == '00000000-0000-0000-0000-000000000000'))) {
        throw const FormatException('Invalid archive observations');
      }
    }
    if (!_deviceUuid(id) || revision < 0 || sameKeyCount < 1 ||
        platform.length > 128 || publicKey.length > 512 ||
        (retiredTo != null && !_deviceUuid(retiredTo!)) ||
        ((retiredTo == null) != (retiredAt == null))) {
      throw const FormatException('Invalid device report');
    }
  }
  final String id, platform, publicKey, createdAt;
  final String? nodeId, lastSeenAt, revokedAt, retiredAt, retiredTo;
  final bool current, validPublicKey, duplicateCandidate;
  final int revision, sameKeyCount;
  final int? archiveRevision;
  final String? archivedAt;
  bool get archiveSupported => archiveRevision != null;
  bool get archived => archivedAt != null;
  bool get canSetArchive => archiveSupported &&
      archiveRevision! < 9223372036854775807 && (!current || archived);
  bool get retired => retiredTo != null;
  bool get revoked => revokedAt != null;
  bool get live => !retired && !revoked;
  bool get hasValidKey {
    try {
      return validPublicKey && base64Decode(publicKey).length == 32;
    } catch (_) { return false; }
  }
  bool canUseCanonical(DeviceRepairInfo canonical, {required bool restore}) =>
      !current && !revoked && id != canonical.id && canonical.live &&
      hasValidKey && canonical.hasValidKey && publicKey == canonical.publicKey &&
      (restore ? retiredTo == canonical.id : !retired);
}

class DeviceInfo {
  DeviceInfo(this.id, this.name, this.platform, this.revoked, this.current,
      {this.retiredTo, this.retiredAt});
  final String? retiredTo;
  final String? retiredAt;
  bool get retired => retiredAt != null || retiredTo != null;
  final String id;
  final String name;
  final String platform;
  final bool revoked;
  final bool current;

  factory DeviceInfo.fromJson(Map<String, dynamic> j) => DeviceInfo(
        j['id'] as String,
        j['name'] as String? ?? '',
        j['platform'] as String? ?? '',
        j['revoked_at'] != null,
        j['current'] as bool? ?? false,
        retiredTo: j['retired_to'] as String?,
        retiredAt: j['retired_at'] as String?,
      );
}

/// What the server said after a device revocation.
///
/// A revoked device keeps reading content sealed under the current account-key
/// epoch, so the server reports `key_rotation_required`. Rotation needs the
/// account password and, when the account stores a recovery kit, its current
/// recovery code, so the app asks the user instead of rotating silently.
class DeviceRevokeResult {
  DeviceRevokeResult({required this.keyRotationRequired, this.message});

  final bool keyRotationRequired;
  final String? message;

  factory DeviceRevokeResult.fromJson(Map<String, dynamic> j) => DeviceRevokeResult(
        keyRotationRequired: j['key_rotation_required'] == true,
        message: j['message'] as String?,
      );
}

/// A fixed account root: the account-wide Global space or one device space.
///
/// The backend stores only the node ID and the sealed name; this model carries
/// opaque ciphertext plus device presence metadata. `stale` is a coarse marker
/// computed server-side from revocation or a device that has not signed in for
/// a day; it is informative and never hides or deletes the root.
class AccountRoot {
  AccountRoot({
    required this.rootId,
    required this.kind,
    required this.nodeId,
    required this.nameEnc,
    this.createdAt,
    this.deviceId,
    this.deviceName,
    this.devicePlatform,
    this.deviceLastSeenAt,
    this.deviceRevoked = false,
    this.deviceRetired = false,
    this.deviceRetiredTo,
    this.deviceRetiredAt,
    this.stale = false,
  });

  final String rootId;
  final String kind; // "global" or "device"
  final String nodeId;
  final String nameEnc; // sealed bytes, base64
  final DateTime? createdAt;
  final String? deviceId;
  final String? deviceName;
  final String? devicePlatform;
  final DateTime? deviceLastSeenAt;
  final bool deviceRevoked;
  final bool deviceRetired;
  final String? deviceRetiredTo;
  final String? deviceRetiredAt;
  final bool stale;

  bool get isGlobal => kind == 'global';

  factory AccountRoot.fromJson(Map<String, dynamic> j) => AccountRoot(
        rootId: j['root_id'] as String,
        kind: j['kind'] as String? ?? '',
        nodeId: j['node_id'] as String,
        nameEnc: j['name_enc'] as String? ?? '',
        createdAt: DateTime.tryParse(j['created_at'] as String? ?? ''),
        deviceId: j['device_id'] as String?,
        // Display names are opened from name_enc by the unlocked client.
        deviceName: null,
        devicePlatform: j['device_platform'] as String?,
        deviceLastSeenAt:
            DateTime.tryParse(j['device_last_seen_at'] as String? ?? ''),
        deviceRevoked: j['device_revoked'] as bool? ?? false,
        deviceRetired: j['device_retired'] == true,
        deviceRetiredTo: j['device_retired_to'] as String?,
        deviceRetiredAt: j['device_retired_at'] as String?,
        stale: j['stale'] as bool? ?? false,
      );
}

class VersionInfo {
  VersionInfo(this.revisionId, this.parentRevision, this.size, this.createdAt);
  final String revisionId;
  final String? parentRevision;
  final int size;
  final String createdAt;

  factory VersionInfo.fromJson(Map<String, dynamic> j) => VersionInfo(
        j['revision_id'] as String,
        j['parent_revision'] as String?,
        j['size'] as int? ?? 0,
        j['created_at'] as String? ?? '',
      );
}

/// What a version restore changed on the server.
///
/// [restored] is false when the requested revision was already current; the
/// history is never modified either way.
class RestoreVersionResult {
  RestoreVersionResult(this.restored, this.unchanged, this.revisionId);
  final bool restored;
  final bool unchanged;
  final String? revisionId;

  factory RestoreVersionResult.fromJson(Map<String, dynamic> j) =>
      RestoreVersionResult(
        j['restored'] as bool? ?? false,
        j['unchanged'] as bool? ?? false,
        j['revision'] as String?,
      );
}

class SyncEvent {
  SyncEvent(this.seq, this.kind, this.fileId, this.revisionId);
  final int seq;
  final String kind;
  final String? fileId;
  final String? revisionId;

  factory SyncEvent.fromJson(Map<String, dynamic> j) => SyncEvent(
        j['seq'] as int? ?? 0,
        j['kind'] as String? ?? '',
        j['file_id'] as String?,
        j['revision_id'] as String?,
      );
}

/// Search-only bounds: one listing may contain the entire 100k-node account.
/// The byte cap applies to collected (HTTP-client decoded) response bytes, not
/// just Content-Length. This is a RAM bound, not an encrypted-format change.
const searchListingMaxBodyBytes = 64 * 1024 * 1024;
const searchListingMaxFiles = 100000;

ApiException _searchListingError([int status = 0]) =>
    ApiException(status, 'search_listing', 'Search listing unavailable');

/// Separate lexical scope: capture bytes only, never HTTP clients, sessions,
/// native handles or lifecycle completers. Validation and model construction
/// are inside the worker too. Returned models contain only opaque metadata.
Future<List<RemoteFile>> runSearchListingDecode(List<int> bytes) =>
    Isolate.run(() => _decodeSearchListing(bytes));

List<RemoteFile> _decodeSearchListing(List<int> bytes) {
  try {
    if (bytes.length > searchListingMaxBodyBytes) {
      throw _searchListingError();
    }
    final body = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final files = body['files'] as List;
    if (files.length > searchListingMaxFiles) throw _searchListingError();
    return files
        .map((file) => RemoteFile.fromJson(file as Map<String, dynamic>))
        .toList();
  } catch (_) {
    // Decoder/type errors can embed response excerpts. Never return those.
    throw _searchListingError();
  }
}

class ApiClient {
  ApiClient({required String baseUrl, this.token, this.authTransport})
      : _baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), '');

  /// Optional transport for JSON API requests; owned/closed by the caller.
  final http.Client? authTransport;

  final String _baseUrl;
  String? token;
  /// Session-local invalidation only; never sends names or grouping keys.
  void Function()? onAccountChanged;

  /// Native publishers use the same acknowledgement boundary as Dart writers.
  void accountChanged() => onAccountChanged?.call();

  Future<Map<String, dynamic>> _mutate(String method, String path,
      {Map<String, dynamic>? body}) async {
    final result = await _send(method, path, body: body);
    accountChanged();
    return result;
  }

  String get baseUrl => _baseUrl;

  Map<String, String> get _headers => {
        'content-type': 'application/json',
        if (token != null) 'authorization': 'Bearer $token',
      };

  Future<Map<String, dynamic>> _send(String method, String path,
      {Map<String, dynamic>? body, bool raw = false}) async {
    final uri = Uri.parse('$_baseUrl/api/v1$path');
    late http.Response res;
    try {
      final request = http.Request(method, uri)..headers.addAll(_headers);
      if (body != null) request.body = jsonEncode(body);
      final streamed = await (authTransport?.send(request) ?? request.send())
          .timeout(const Duration(seconds: 30));
      res = await http.Response.fromStream(streamed);
    } on SocketException catch (e) {
      throw ApiException(0, 'network', e.message);
    }
    if (res.statusCode >= 400) {
      String code = 'error';
      String message = res.reasonPhrase ?? 'request failed';
      try {
        final j = jsonDecode(res.body) as Map<String, dynamic>;
        code = j['error'] as String? ?? code;
        message = j['message'] as String? ?? message;
      } catch (_) {}
      throw ApiException(res.statusCode, code, message);
    }
    if (raw) return {'bytes': res.bodyBytes};
    if (res.body.isEmpty) return {};
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Uri _uri(String path, [Map<String, String>? query]) =>
      Uri.parse('$_baseUrl/api/v1$path').replace(queryParameters: query);

  /// Login requires an Argon2id verifier derived by the Rust core.
  Future<Map<String, dynamic>> loginWithVerifier(
    String email,
    String verifier, {
    Map<String, dynamic>? device,
  }) =>
      _send('POST', '/auth/login', body: {
        'email': email,
        'verifier': verifier,
        if (device != null) 'device': device,
      });

  Future<({bool setupRequired, bool registrationAllowed})> setupStatus() async {
    final j = await _send('GET', '/setup/status');
    return (
      setupRequired: j['setup_required'] as bool? ?? false,
      registrationAllowed: j['registration_allowed'] as bool? ?? false,
    );
  }

  Future<String> createToken(String label) async {
    final j = await _send('POST', '/tokens', body: {'label': label});
    return j['token'] as String;
  }

  /// The account keyfile the server holds. It stays password-wrapped, so the
  /// server still cannot read it; the client unlocks it locally.
  Future<Map<String, dynamic>?> keyfile() async {
    try {
      final j = await _send('GET', '/account/keyfile');
      final keyfile = j['keyfile'];
      return keyfile is Map<String, dynamic> ? keyfile : null;
    } on ApiException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  Future<String> lookupAccountId(String email) async {
    final j = await _send('GET', '/auth/lookup?email=${Uri.encodeQueryComponent(email)}');
    return j['account_id'] as String;
  }

  Future<Map<String, dynamic>> register({
    required String accountId,
    required String email,
    required String verifier,
    required Map<String, dynamic> keyfile,
    Map<String, dynamic>? recoveryKit,
    Map<String, dynamic>? device,
  }) =>
      _send('POST', '/auth/register', body: {
        'account_id': accountId,
        'email': email,
        'verifier': verifier,
        'keyfile': keyfile,
        if (recoveryKit != null) 'recovery_kit': recoveryKit,
        if (device != null) 'device': device,
      });

  Future<void> createFile({
    required String id,
    required String? parentId,
    required String nameEnc,
    required bool isDir,
  }) =>
      _mutate('POST', '/files', body: {
        'id': id,
        'parent_id': parentId,
        'name_enc': nameEnc,
        'is_dir': isDir,
      });

  /// Create the fixed Global or this-device root once.
  ///
  /// The client must choose `nodeId` before sealing the name, because the
  /// sealed envelope is bound to that ID. A repeat call (retry, reinstall,
  /// second client) returns the existing root instead of creating a duplicate.
  Future<void> bootstrapRoot({
    required String kind,
    required String nodeId,
    required String nameEnc,
  }) =>
      _mutate('POST', '/roots', body: {
        'kind': kind,
        'node_id': nodeId,
        'name_enc': nameEnc,
      });

  /// Every fixed root of the account, Global first, including stale devices.
  Future<List<AccountRoot>> listRoots() async {
    final j = await _send('GET', '/roots');
    return (j['roots'] as List? ?? [])
        .map((r) => AccountRoot.fromJson(r as Map<String, dynamic>))
        .toList();
  }

  Future<void> deleteFile(String id) =>
      _mutate('PATCH', '/files/$id', body: {'deleted': true});

  Future<TrashListing> trash() async {
    final j = await _send('GET', '/trash');
    return TrashListing(
      j['retention_days'] as int? ?? 0,
      (j['files'] as List? ?? [])
          .map((f) => TrashEntry.fromJson(f as Map<String, dynamic>))
          .toList(),
    );
  }

  /// Restore one deleted item.
  ///
  /// Without arguments the item returns to the folder it was deleted from;
  /// [parentId] picks another folder and [toRoot] restores it to the account
  /// root, which is the only option once that folder is gone.
  Future<void> restoreFile(String id, {String? parentId, bool toRoot = false}) {
    final body = <String, dynamic>{};
    if (toRoot) {
      body['parent_id'] = null;
    } else if (parentId != null) {
      body['parent_id'] = parentId;
    }
    return _mutate('POST', '/files/$id/restore', body: body);
  }

  /// Permanently remove one trashed item and everything inside it.
  ///
  /// This drops the account's metadata and versions only; articles already
  /// posted to Usenet cannot be retracted.
  Future<void> purgeFile(String id) => _mutate('DELETE', '/trash/$id');

  /// Permanently remove every trashed item in the account.
  Future<void> emptyTrash() => _mutate('DELETE', '/trash');

  /// What a rewind to [before] would change.
  ///
  /// [scopeId] limits the plan to one live folder; omitting it covers the whole
  /// account. Only names, sizes and revision ids cross this call — the sealed
  /// name envelopes are opened on the device.
  Future<RewindPreview> rewindPreview(
      {String? scopeId, required DateTime before, String? after}) async {
    final query = <String, String>{
      'before': before.toUtc().toIso8601String(),
      if (scopeId != null) 'scope': scopeId,
      if (after != null) 'after': after,
    };
    final j = await _send(
        'GET', '/rewind/preview?${Uri(queryParameters: query).query}');
    return RewindPreview.fromJson(j);
  }

  /// Apply a confirmed rewind plan.
  ///
  /// Only the [items] the preview returned are sent, and the server re-checks
  /// each one, so a file that changed meanwhile is refused instead of being
  /// silently rewound. Nothing is uploaded, downloaded or retracted.
  Future<RewindResult> rewind({
    String? scopeId,
    required DateTime before,
    required List<RewindItem> items,
  }) async {
    final j = await _mutate('POST', '/rewind', body: {
      'before': before.toUtc().toIso8601String(),
      'scope': scopeId,
      'items': items
          .map((i) => {'id': i.id, 'target_revision': i.targetRevision})
          .toList(),
    });
    return RewindResult.fromJson(j);
  }

  Future<void> setFavorite(String id, bool favorite) =>
      _mutate('PATCH', '/files/$id', body: {'favorite': favorite});

  Future<void> renameFile(String id, String nameEnc,
          {required String? parentId, required List<RemoteFile> siblings}) =>
      _mutate('POST', '/files/$id/rename', body: {
        'name_enc': nameEnc,
        'parent_id': parentId,
        'siblings': siblings.map((f) => {'id': f.id, 'name_enc': f.nameEnc}).toList(),
      });

  Future<void> moveFileChecked(RemoteFile source, String? parentId,
          List<RemoteFile> siblings) =>
      _mutate('POST', '/files/${source.id}/move-checked', body: {
        'parent_id': parentId,
        'source_parent_id': source.parentId,
        'source_name_enc': source.nameEnc,
        'siblings': siblings.map((f) => {'id': f.id, 'name_enc': f.nameEnc}).toList(),
      });

  Future<void> moveFile(String id, String? parentId) =>
      _mutate('POST', '/files/$id/move', body: {'parent_id': parentId});

  Future<AccountInfo> me() async {
    final j = await _send('GET', '/me');
    final info = AccountInfo.fromJson(j);
    info.devices = (j['devices'] as List? ?? [])
        .map((d) => DeviceInfo.fromJson(d as Map<String, dynamic>))
        .toList();
    return info;
  }

  /// Search-specific bounded transport and worker parsing. Other list callers
  /// keep listFiles' existing response/error behavior. Limits may be lowered
  /// (e.g. for constrained callers/tests), never raised above the hard cap.
  /// The injectable worker is a lifecycle test seam, not a production fallback.
  Future<List<RemoteFile>> listFilesForSearch({
    String? parentId,
    int maxBodyBytes = searchListingMaxBodyBytes,
    Future<List<RemoteFile>> Function(List<int>) decode = runSearchListingDecode,
  }) async {
    if (maxBodyBytes < 1 || maxBodyBytes > searchListingMaxBodyBytes) {
      throw _searchListingError();
    }
    final client = http.Client();
    try {
      final request = http.Request('GET',
          _uri('/files', parentId == null ? null : {'parent_id': parentId}))
        ..headers.addAll(_headers);
      final response =
          await client.send(request).timeout(const Duration(seconds: 30));
      if (response.statusCode >= 400) {
        // No response diagnostics (including reason phrases) cross this API.
        throw _searchListingError(response.statusCode);
      }
      if ((response.contentLength ?? 0) > maxBodyBytes) {
        throw _searchListingError();
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk
          in response.stream.timeout(const Duration(seconds: 30))) {
        if (chunk.length > maxBodyBytes - bytes.length) {
          throw _searchListingError();
        }
        bytes.add(chunk);
      }
      return await decode(bytes.takeBytes());
    } on ApiException {
      rethrow;
    } catch (_) {
      throw _searchListingError();
    } finally {
      client.close(); // Includes header/body bounds, timeout and parse failures.
    }
  }

  Future<List<RemoteFile>> listFiles({String? parentId}) async {
    final j = await _send('GET', '/files${parentId == null ? '' : '?parent_id=$parentId'}');
    return (j['files'] as List? ?? [])
        .map((f) => RemoteFile.fromJson(f as Map<String, dynamic>))
        .toList();
  }

  Future<List<VersionInfo>> versions(String fileId) async {
    final j = await _send('GET', '/files/$fileId/versions');
    return (j['versions'] as List? ?? [])
        .map((v) => VersionInfo.fromJson(v as Map<String, dynamic>))
        .toList();
  }

  /// Make an earlier version the file's current content again.
  ///
  /// Every version stays in the history, so the content that was current before
  /// the restore can be restored in turn. The server re-checks that the
  /// revision belongs to this file and account, and it never needs the sealed
  /// manifest to answer, so no name or content leaves the device here.
  Future<RestoreVersionResult> restoreVersion(
      String fileId, String revisionId) async {
    final j =
        await _mutate('POST', '/files/$fileId/versions/$revisionId/restore');
    return RestoreVersionResult.fromJson(j);
  }

  Future<List<DeviceInfo>> devices() async {
    final j = await _send('GET', '/devices');
    return (j['devices'] as List? ?? [])
        .map((d) => DeviceInfo.fromJson(d as Map<String, dynamic>))
        .toList();
  }

  /// Bounded, fail-closed report. Never falls back to legacy /devices repair.
  Future<List<DeviceRepairInfo>> duplicateDeviceReport({bool Function()? shouldContinue}) async {
    try {
      final rows = <DeviceRepairInfo>[];
      final ids = <String>{};
      String? after;
      for (var page = 0; page < 10; page++) {
        if (shouldContinue != null && !shouldContinue()) throw StateError('review closed');
        final j = await _repairRequest('GET', '/devices/duplicate-report', after: after);
        final devices = j['devices'] as List;
        if (devices.length > 100 || !j.containsKey('next')) throw StateError('report');
        for (final value in devices) {
          final device = DeviceRepairInfo.fromJson(value as Map<String, dynamic>);
          if (!ids.add(device.id) ||
              (rows.isNotEmpty && device.id.compareTo(rows.last.id) <= 0)) {
            throw StateError('report');
          }
          rows.add(device);
        }
        final next = j['next'] as String?;
        if (next == null) return List.unmodifiable(rows);
        if (!_deviceUuid(next) || devices.isEmpty || next != rows.last.id || next == after) {
          throw StateError('report');
        }
        after = next;
      }
      throw StateError('report');
    } catch (_) {
      throw ApiException(0, 'device_review',
          'Device review unavailable or exceeds the safe report limit. Upgrade all backend replicas and reload.');
    }
  }

  Future<void> repairDevice(DeviceRepairInfo target, DeviceRepairInfo canonical,
      {required bool restore}) async {
    try {
      if (!target.canUseCanonical(canonical, restore: restore)) throw StateError('guard');
      final result = await _repairRequest('POST',
          '/devices/${target.id}/${restore ? 'restore' : 'retire'}', body: {
        'canonical_device_id': canonical.id,
        'expected_revision': target.revision,
        'canonical_revision': canonical.revision,
      });
      if (result['device_id'] != target.id ||
          result['retired_to'] != (restore ? null : canonical.id) ||
          result['repair_revision'] != target.revision + 1 ||
          result['tokens_restored'] != false) {
        throw StateError('acknowledgement');
      }
      accountChanged();
    } catch (_) {
      throw ApiException(0, 'device_review',
          'Outcome unconfirmed. Reload the report and inspect the exact target, canonical and revision before another explicit action. Old tokens are never restored.');
    }
  }

  /// Presentation only. One attempt; even a malformed acknowledgement is ambiguous.
  Future<DeviceArchiveResult> setDeviceArchive(DeviceRepairInfo target,
      {required bool archived}) async {
    try {
      if (!target.canSetArchive || target.archived == archived) {
        throw StateError('guard');
      }
      final result = await _repairRequest('POST',
          '/devices/${target.id}/set-archive', body: {
        'archived': archived,
        'expected_archive_revision': target.archiveRevision,
        'expected_repair_revision': target.revision,
        'expected_last_seen_at': target.lastSeenAt,
        'expected_node_id': target.nodeId,
      });
      final at = result['archived_at'];
      if (result.length != 3 || !result.containsKey('archived_at') ||
          result['device_id'] != target.id ||
          result['archive_revision'] is! int ||
          result['archive_revision'] != target.archiveRevision! + 1 ||
          (archived ? at is! String || !_archiveTimestamp(at) : at != null)) {
        throw StateError('acknowledgement');
      }
      return DeviceArchiveResult(target.id, at as String?,
          result['archive_revision'] as int);
    } catch (_) {
      throw ApiException(0, 'device_review',
          'Archive outcome unconfirmed. Reload report before another explicit decision. No automatic retry was made.');
    }
  }

  Future<Map<String, dynamic>> _repairRequest(String method, String path,
      {String? after, Map<String, dynamic>? body}) async {
    final request = http.Request(method, _uri(path, after == null ? null : {'after': after}))
      ..headers.addAll(_headers);
    if (body != null) request.body = jsonEncode(body);
    final client = authTransport ?? http.Client();
    try {
      return await (() async {
      final response = await client.send(request);
      final bytes = <int>[];
      await for (final chunk in response.stream) {
        if (bytes.length + chunk.length > 262144) throw StateError('response limit');
        bytes.addAll(chunk);
      }
      if (response.statusCode != 200) throw StateError('request refused');
      return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      })().timeout(const Duration(seconds: 30));
    } finally {
      if (authTransport == null) client.close();
    }
  }

  /// Revokes a device and reports whether the account key now needs rotating.
  Future<DeviceRevokeResult> revokeDevice(String id) async =>
      DeviceRevokeResult.fromJson(await _send('DELETE', '/devices/$id'));

  Future<List<SyncEvent>> eventsSince(int seq) async {
    final j = await _send('GET', '/events?since=$seq');
    return (j['events'] as List? ?? [])
        .map((e) => SyncEvent.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<void> logout() => _send('POST', '/auth/logout');

  /// Returns the sealed manifest. Only the Rust core can open it.
  Future<List<int>> manifest(String fileId, {String? revision}) async {
    final uri = _uri('/files/$fileId/manifest',
        revision == null ? null : {'revision': revision});
    final res = await http.get(uri, headers: _headers);
    if (res.statusCode >= 400) {
      throw ApiException(res.statusCode, 'manifest', 'cannot fetch manifest');
    }
    return res.bodyBytes;
  }

  Uri articleUrl(String messageId) =>
      _uri('/articles/${Uri.encodeComponent(messageId)}');
}
