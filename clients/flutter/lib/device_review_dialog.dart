import 'package:flutter/material.dart';

import 'api.dart';
import 'account_roots.dart';
import 'session_operations.dart';

/// A navigation request, never a cached label, path or repair instruction.
class OpenRetainedSpace {
  const OpenRetainedSpace({
    required this.deviceId,
    required this.rootId,
    required this.nodeId,
  });
  final String deviceId;
  final String rootId;
  final String nodeId;
}

/// Reject ambiguous ownership/identity, including aliases of the same root/node.
AccountRoot? retainedSpaceMapping(
  List<AccountRoot> roots,
  OpenRetainedSpace selection,
) {
  final matches = roots
      .where(
        (r) =>
            r.deviceId == selection.deviceId ||
            r.rootId == selection.rootId ||
            r.nodeId == selection.nodeId,
      )
      .toList();
  if (matches.length != 1) return null;
  final root = matches.single;
  return root.kind == 'device' &&
          root.deviceId == selection.deviceId &&
          root.rootId == selection.rootId &&
          root.nodeId == selection.nodeId &&
          root.rootId.isNotEmpty &&
          root.nodeId.isNotEmpty
      ? root
      : null;
}

/// All observations stay in RAM. Idle owner review never holds session admission.
class DeviceReviewDialog extends StatefulWidget {
  const DeviceReviewDialog({
    super.key,
    required this.api,
    required this.operations,
    required this.handle,
    required this.loadRoots,
    this.canRotate = false,
    this.onRepairAttempt,
  });
  final ApiClient api;
  final SessionOperations operations;
  final int handle;
  final Future<List<AccountRoot>> Function() loadRoots;
  final bool canRotate;
  final VoidCallback? onRepairAttempt;

  @override
  State<DeviceReviewDialog> createState() => _DeviceReviewDialogState();
}

class _DeviceReviewDialogState extends State<DeviceReviewDialog> {
  List<DeviceRepairInfo> _devices = [];
  List<AccountRoot> _roots = [];
  List<DeviceInfo> _securityDevices = [];
  bool _securityFresh = false;
  int _securityPage = 0;
  DeviceRepairInfo? _target;
  String? _canonical;
  String? _notice;
  bool _busy = true;
  bool _fresh = false;
  int _generation = 0;
  bool _expandedArchives = false;
  bool _archiveConfirming = false;
  bool get _sessionOpen => !widget.operations.isClosing(widget.handle);
  bool _active(int generation) =>
      mounted && generation == _generation && _sessionOpen;
  final Set<String> _expandedRetirements = {};

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  Future<void> _read(int generation) async {
    if (!_active(generation)) return;
    final devices = await widget.api.duplicateDeviceReport(
      shouldContinue: () => mounted && generation == _generation,
    );
    if (!_active(generation)) return;
    final roots = await widget.loadRoots();
    if (!_active(generation)) return;
    _devices = devices;
    _roots = roots;
    _fresh = true;
    _securityDevices = devices
        .map(
          (d) => DeviceInfo(
            d.id,
            'Device',
            d.platform,
            d.revoked,
            d.current,
            retiredTo: d.retiredTo,
            retiredAt: d.retiredAt,
          ),
        )
        .toList();
    _securityFresh = true;
  }

  Future<void> _reload() async {
    if (!mounted) return;
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _fresh = false;
      _target = null;
      _canonical = null;
      _notice = null;
      _securityFresh = false;
      _securityPage = 0;
      _expandedRetirements.clear();
      _expandedArchives = false;
    });
    try {
      await widget.operations.run(widget.handle, () async {
        try {
          await _read(generation);
        } catch (_) {
          if (!_active(generation)) return;
          _devices = [];
          _roots = [];
          _notice =
              'Duplicate repair unavailable. Security-only listing; no retirement, restoration or archive action is enabled. Upgrade all backend replicas or repair unreadable labels before duplicate review.';
          final devices = await widget.api.devices();
          if (!_active(generation)) return;
          _securityDevices = devices;
          _securityFresh = true;
        }
      });
    } catch (_) {
      if (mounted) {
        _notice =
            'Device review unavailable. Upgrade all backend replicas if needed. Reload before acting; no legacy repair fallback is used.';
      }
    } finally {
      if (mounted && generation == _generation) setState(() => _busy = false);
    }
  }

  Future<void> _repair() async {
    if (!mounted) return;
    final target = _target;
    final canonical = _devices.where((d) => d.id == _canonical).firstOrNull;
    if (_busy ||
        !_fresh ||
        target == null ||
        canonical == null ||
        !target.canUseCanonical(canonical, restore: target.retired)) {
      return;
    }
    final priorRoot = _roots.where((r) => r.deviceId == target.id).firstOrNull;
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _fresh = false;
      _target = null;
      _canonical = null;
    });
    try {
      await widget.operations.run(widget.handle, () async {
        widget.onRepairAttempt?.call();
        await widget.api.repairDevice(
          target,
          canonical,
          restore: target.retired,
        );
        if (!_active(generation)) return;
        await _read(generation);
        if (!_active(generation)) return;
        final observed = _devices.where((d) => d.id == target.id).firstOrNull;
        final observedCanonical = _devices
            .where((d) => d.id == canonical.id)
            .firstOrNull;
        final root = _roots.where((r) => r.deviceId == target.id).firstOrNull;
        if (observedCanonical == null ||
            !observedCanonical.live ||
            !observedCanonical.hasValidKey ||
            observedCanonical.publicKey != canonical.publicKey ||
            observedCanonical.revision != canonical.revision ||
            observed == null ||
            observed.revoked ||
            observed.publicKey != target.publicKey ||
            observed.nodeId != target.nodeId ||
            observed.revision != target.revision + 1 ||
            observed.retiredTo != (target.retired ? null : canonical.id) ||
            (target.nodeId != null &&
                (root == null ||
                    root.nodeId != target.nodeId ||
                    root.rootId != priorRoot?.rootId ||
                    root.nameEnc != priorRoot?.nameEnc ||
                    root.deviceRetired != !target.retired ||
                    root.deviceRetiredTo != observed.retiredTo))) {
          throw StateError('Read-back mismatch');
        }
      });
      if (mounted) {
        _notice =
            'Verified refreshed device and retained-space markers. Old tokens remain revoked; no files or preferences were changed.';
      }
    } catch (_) {
      if (mounted) {
        _fresh = false;
        _notice =
            'Outcome unconfirmed. Reload and inspect the target ID, canonical ID, revisions and retained space before any new explicit action. No automatic retry was made.';
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // A missing root is an explicit observation; aliases/unreadable roots are not.
  AccountRoot? _archiveRoot(DeviceRepairInfo d) {
    final matches = _roots.where((r) => r.deviceId == d.id).toList();
    if (d.nodeId == null) {
      if (matches.isNotEmpty) throw StateError('Unexpected root');
      return null;
    }
    if (matches.length != 1) throw StateError('Ambiguous root');
    final root = matches.single;
    final mapped = retainedSpaceMapping(_roots, OpenRetainedSpace(
      deviceId: d.id, rootId: root.rootId, nodeId: d.nodeId!,
    ));
    if (mapped == null || !(mapped.deviceName?.trim().isNotEmpty ?? false) ||
        mapped.deviceRevoked != d.revoked ||
        mapped.deviceRetired != d.retired || mapped.deviceRetiredTo != d.retiredTo) {
      throw StateError('Unsafe root');
    }
    return root;
  }

  Future<void> _reviewArchive(String id, int sourceGeneration) async {
    if (!_active(sourceGeneration) || _busy || !_fresh) return;
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _fresh = false;
      _target = null;
      _notice = null;
    });
    try {
      // Refresh before asking: confirmation describes precisely these guards.
      await widget.operations.run(widget.handle, () => _read(generation));
      if (!mounted || !_active(generation)) return;
      final target = _devices.where((d) => d.id == id).single;
      if (!target.canSetArchive || !_devices.every((d) => d.archiveSupported)) {
        throw StateError('Unsupported archive');
      }
      final priorRoot = _archiveRoot(target);
      final desired = !target.archived;
      setState(() => _archiveConfirming = true);
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(desired ? 'Archive identity?' : 'Unarchive identity?'),
          content: SingleChildScrollView(child: Text(
            'ID: ${target.id}\n${priorRoot == null ? 'No retained space' : accountRootLabel(priorRoot)}\n'
            'Platform: ${target.platform}\nLast seen observation: ${target.lastSeenAt ?? 'unknown'}\n'
            'Security: ${target.revoked ? 'REVOKED' : 'not revoked'}\n'
            'Retired to: ${target.retiredTo ?? 'none'}\n'
            'Retained node: ${target.nodeId ?? 'none'}\n'
            'Archive revision: ${target.archiveRevision} · repair revision: ${target.revision}\n\n'
            'This only ${desired ? 'moves this identity to' : 'removes this identity from'} an archived section in Manage devices. '
            'It does not change whether this identity may sign in or sync; existing retirement and security restrictions remain in force. '
            'No files are moved or deleted. Use Security revoke for a lost or compromised device. '
            'Last seen is not proof of inactivity or physical installation identity. '
            '${_devices.any((d) => d.current) ? 'The credential’s current identity cannot be archived.' : 'This credential has no reported current device; no active installation exclusion can be inferred.'}',
          )),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true),
              child: Text(desired ? 'Confirm archive' : 'Confirm unarchive')),
          ],
        ),
      );
      if (!_active(generation) || confirmed != true) return;
      setState(() { _busy = true; _fresh = false; _archiveConfirming = false; });
      await widget.operations.run(widget.handle, () async {
        widget.onRepairAttempt?.call();
        final ack = await widget.api.setDeviceArchive(target, archived: desired);
        if (!_active(generation)) return;
        await _read(generation);
        if (!_active(generation)) return;
        final observed = _devices.where((d) => d.id == id).single;
        final root = _archiveRoot(observed);
        if (ack.deviceId != id || observed.archiveRevision != target.archiveRevision! + 1 ||
            observed.archiveRevision != ack.revision || observed.archivedAt != ack.archivedAt ||
            observed.archived != desired || observed.revision != target.revision ||
            observed.nodeId != target.nodeId || observed.publicKey != target.publicKey ||
            observed.validPublicKey != target.validPublicKey || observed.current != target.current ||
            observed.platform != target.platform || observed.createdAt != target.createdAt ||
            observed.lastSeenAt != target.lastSeenAt || observed.revokedAt != target.revokedAt ||
            observed.retiredAt != target.retiredAt || observed.retiredTo != target.retiredTo ||
            root?.rootId != priorRoot?.rootId || root?.kind != priorRoot?.kind ||
            root?.nodeId != priorRoot?.nodeId || root?.nameEnc != priorRoot?.nameEnc ||
            root?.deviceRevoked != priorRoot?.deviceRevoked ||
            root?.deviceRetired != priorRoot?.deviceRetired ||
            root?.deviceRetiredTo != priorRoot?.deviceRetiredTo ||
            root?.deviceRetiredAt != priorRoot?.deviceRetiredAt) {
          throw StateError('Archive read-back mismatch');
        }
      });
      if (_active(generation)) {
        _notice = 'Verified ${desired ? 'archived' : 'unarchived'} identity $id and unchanged security, retirement and retained-root metadata. No files moved; this is not a content/history audit.';
      }
    } catch (_) {
      if (_active(generation)) {
        _fresh = false;
        _notice = 'Archive outcome unconfirmed. Reload report and inspect the exact identity before another explicit decision. No automatic retry or undo was made.';
      }
    } finally {
      if (_active(generation)) setState(() { _busy = false; _archiveConfirming = false; });
    }
  }

  Future<void> _revoke(String id) async {
    if (!mounted ||
        _busy ||
        !_securityFresh ||
        !_securityDevices.any((d) => d.id == id && !d.revoked)) {
      return;
    }
    final generation = _generation;
    // Security revocation is deliberately not duplicate retirement.
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Security revoke?'),
        content: SingleChildScrollView(
          child: Text(
            'Revoke $id? This is for a lost or compromised device, not duplicate cleanup. Rotate the account key afterwards.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Security revoke'),
          ),
        ],
      ),
    );
    if (!mounted ||
        generation != _generation ||
        confirmed != true ||
        _busy ||
        !_securityFresh) {
      return;
    }
    setState(() {
      _busy = true;
      _fresh = false;
      _target = null;
    });
    _securityFresh = false;
    try {
      final result = await widget.operations.run(
        widget.handle,
        () => widget.api.revokeDevice(id),
      );
      if (mounted) Navigator.pop(context, result);
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _notice =
              'Security revocation outcome unconfirmed. Reload before acting. Account key rotation may still be needed.';
        });
      }
    }
  }

  Widget _securityDevice(DeviceInfo d) {
    final generation = _generation;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'ID: ${d.id}\nPlatform: ${d.platform}\n'
              '${d.current ? 'CURRENT · ' : ''}${d.revoked
                  ? 'REVOKED'
                  : d.retired
                  ? 'RETIRED'
                  : 'Not security-revoked'}'
              '${d.revoked && d.retired ? ' · RETIRED' : ''}'
              '${d.retiredTo == null ? '' : '\nRetired to: ${d.retiredTo}'}',
            ),
            const Text(
              'Security-only metadata. No decrypted label or duplicate evidence is available. Retained files remain accessible from My files.',
            ),
            if (!d.revoked)
              TextButton(
                onPressed: !_busy && _securityFresh
                    ? () {
                        if (mounted && generation == _generation) {
                          _revoke(d.id);
                        }
                      }
                    : null,
                child: const Text('Security revoke…'),
              ),
          ],
        ),
      ),
    );
  }

  // A presentation of exact server links only, never install/key inference.
  // Keep anomalous links and security-revoked identities outside collapsed groups.
  List<Widget> _deviceRows() {
    final byId = {for (final d in _devices) d.id: d};
    final referenced = {
      for (final d in _devices)
        if (d.retiredTo != null) d.retiredTo!,
    };
    final groups = <String, List<DeviceRepairInfo>>{};
    final grouped = <String>{};
    for (final d in _devices) {
      final canonical = byId[d.retiredTo];
      if (!d.archived &&
          d.retired &&
          !d.current &&
          !d.revoked &&
          !referenced.contains(d.id) &&
          canonical != null &&
          !canonical.archived &&
          canonical.live &&
          canonical.id != d.id) {
        groups.putIfAbsent(canonical.id, () => []).add(d);
        grouped.add(d.id);
      }
    }
    final generation = _generation;
    return [
      for (final d in _devices)
        if (!d.archived && !grouped.contains(d.id)) ...[
          _device(
            d,
            linkNotice: d.retired
                ? 'Retirement link not grouped: missing, self, chained or security-revoked identity. Inspect the exact IDs; no retained identity was removed.'
                : groups.containsKey(d.id)
                ? null
                : 'Unlinked identity · no server-declared retirement group. Similar labels, platforms or keys do not prove one installation.',
          ),
          if (groups[d.id] case final children?)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Server-declared retirement group · ${children.length} retained identities. Linked only to ID ${d.id}; not proof of one installation. All retained spaces remain accessible from My files.',
                ),
                TextButton(
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  onPressed: _busy
                      ? null
                      : () {
                          if (!mounted || generation != _generation || _busy) {
                            return;
                          }
                          setState(() {
                            if (!_expandedRetirements.remove(d.id)) {
                              _expandedRetirements.add(d.id);
                            }
                          });
                        },
                  child: Text(
                    '${_expandedRetirements.contains(d.id) ? 'Hide' : 'Show'} retained identities (${children.length})',
                  ),
                ),
                if (_expandedRetirements.contains(d.id))
                  for (final child in children) _device(child),
              ],
            ),
        ],
      Text('Archived identities (${_devices.where((d) => d.archived).length}) · loaded report only'),
      const Text('Counts describe loaded identities, not physical devices or an atomic account inventory. All roots remain in My files and destination pickers.'),
      TextButton(
        onPressed: !_busy && _sessionOpen ? () {
          if (_active(generation)) setState(() => _expandedArchives = !_expandedArchives);
        } : null,
        child: Text(_expandedArchives ? 'Hide archived identities' : 'Show archived identities'),
      ),
      for (final d in _devices)
        if (d.archived && (d.current || _expandedArchives)) _device(d),
    ];
  }

  Widget _device(DeviceRepairInfo d, {String? linkNotice}) {
    final generation = _generation;
    final root = _roots.where((r) => r.deviceId == d.id).firstOrNull;
    final selection = root == null || d.nodeId == null
        ? null
        : OpenRetainedSpace(
            deviceId: d.id,
            rootId: root.rootId,
            nodeId: d.nodeId!,
          );
    final mapped = selection == null
        ? null
        : retainedSpaceMapping(_roots, selection);
    final canOpen =
        !_busy &&
        _fresh &&
        mapped != null &&
        (mapped.deviceName?.trim().isNotEmpty ?? false);
    final candidates = _devices.where(
      (c) => d.canUseCanonical(c, restore: d.retired),
    );
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              root == null ? 'Device' : accountRootLabel(root),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text(
              'ID: ${d.id}\nPlatform: ${d.platform}\n'
              '${d.current ? 'CURRENT · ' : ''}${d.revoked
                  ? 'REVOKED'
                  : d.retired
                  ? 'RETIRED'
                  : 'LIVE'}'
              '${d.revoked && d.retired ? ' · RETIRED' : ''}\nRevision: ${d.revision}\n'
              'Created: ${d.createdAt}\nArchive: ${d.archiveSupported ? (d.archived ? 'ARCHIVED · ${d.archivedAt}' : 'not archived') : 'unavailable on this server'} · revision ${d.archiveRevision ?? 'unknown'}\nLast seen: ${d.lastSeenAt ?? 'unknown'}'
              '${d.retiredTo == null ? '' : '\nRetired to: ${d.retiredTo}'}'
              '${root == null ? '\nNo retained space reported' : '\nRetained space: ${root.nodeId} · ${accountRootStatus(root)}'}',
            ),
            Text(
              d.hasValidKey && d.duplicateCandidate
                  ? 'Same-valid-key candidate (${d.sameKeyCount} reported identities), not proof of one physical installation.'
                  : 'No validated duplicate candidate. Distinct keys require manual owner review.',
            ),
            if (linkNotice != null) Text(linkNotice),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  key: ValueKey('open-retained-${d.id}'),
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  onPressed: canOpen
                      ? () {
                          if (!mounted ||
                              generation != _generation ||
                              _busy ||
                              !_fresh) {
                            return;
                          }
                          Navigator.pop(context, selection);
                        }
                      : null,
                  child: const Text('Open retained space'),
                ),
                if (d.canSetArchive && _devices.every((d) => d.archiveSupported))
                  TextButton(
                    key: ValueKey('review-archive-${d.id}'),
                    style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                    onPressed: !_busy && _fresh && _sessionOpen
                        ? () => _reviewArchive(d.id, generation) : null,
                    child: Text(d.archived ? 'Review unarchive' : 'Review archive'),
                  ),
                if (!d.current && !d.revoked && candidates.isNotEmpty)
                  TextButton(
                    onPressed: !_busy && _fresh
                        ? () {
                            if (!mounted ||
                                generation != _generation ||
                                _busy ||
                                !_fresh) {
                              return;
                            }
                            setState(() {
                              _target = d;
                              _canonical = null;
                            });
                          }
                        : null,
                    child: Text(
                      d.retired ? 'Review restoration' : 'Review retirement',
                    ),
                  ),
                if (!d.revoked)
                  TextButton(
                    onPressed: !_busy && _securityFresh
                        ? () {
                            if (mounted && generation == _generation) {
                              _revoke(d.id);
                            }
                          }
                        : null,
                    child: const Text('Security revoke…'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _confirmation(DeviceRepairInfo target) {
    final generation = _generation;
    final selectedCanonical = _canonical;
    final candidates = _devices
        .where((c) => target.canUseCanonical(c, restore: target.retired))
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${target.retired ? 'Restore' : 'Retire'} target ${target.id}\nTarget revision: ${target.revision}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const Text(
          'Explicitly select the live same-valid-key canonical. A copied identity may belong to a separately used installation. Do not retire it merely because keys match.',
        ),
        for (final c in candidates)
          OutlinedButton(
            onPressed: _busy
                ? null
                : () {
                    if (!mounted ||
                        generation != _generation ||
                        !identical(_target, target) ||
                        !_fresh) {
                      return;
                    }
                    setState(() => _canonical = c.id);
                  },
            child: Text(
              '${_canonical == c.id ? 'SELECTED · ' : 'Select · '}${c.id}\n${c.platform}${c.current ? ' · CURRENT' : ''} · revision ${c.revision}',
            ),
          ),
        Text(
          target.retired
              ? 'Restoration clears only retirement. Old tokens stay revoked. Sign in explicitly with the restored ID and unchanged key; missing-ID sign-in may become ambiguous.'
              : 'Retirement permanently revokes target tokens. Every root, file, key, version and preference stays unchanged and accessible. This is not security revocation or disk reclamation.',
        ),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              onPressed: _busy
                  ? null
                  : () {
                      if (!mounted ||
                          generation != _generation ||
                          !identical(_target, target)) {
                        return;
                      }
                      setState(() {
                        _target = null;
                        _canonical = null;
                      });
                    },
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: !_busy && _fresh && _canonical != null
                  ? () {
                      if (!mounted ||
                          generation != _generation ||
                          !identical(_target, target) ||
                          _canonical != selectedCanonical) {
                        return;
                      }
                      _repair();
                    }
                  : null,
              child: Text(
                target.retired ? 'Confirm restore' : 'Confirm retirement',
              ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      title: const Text('Devices · owner review'),
      content: SizedBox(
        width: 600,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Retained spaces remain accessible from My files. Identical valid public keys are candidates, not physical-install proof. For distinct-key historical rows, open/decrypt retained spaces locally and inspect files/history. Only the owner can decide ordinary guarded file moves; never automatically merge or delete roots, files or preferences. For lost devices use separate security revocation and key rotation. Reports are paginated observations, not an atomic snapshot (limit 1,000 identities).',
              ),
              if (_busy && !_archiveConfirming) const LinearProgressIndicator(),
              if (_notice != null)
                Text(_notice!, key: const ValueKey('device-review-notice')),
              if (_target != null)
                _confirmation(_target!)
              else
                ..._deviceRows(),
              if (_devices.isEmpty && _securityDevices.isNotEmpty) ...[
                Text(
                  'Security-only devices: ${_securityDevices.length}. Showing page ${_securityPage + 1}, up to 100 identities per page.',
                ),
                Wrap(
                  children: [
                    TextButton(
                      onPressed: !_busy && _securityPage > 0
                          ? () => setState(() => _securityPage--)
                          : null,
                      child: const Text('Previous devices'),
                    ),
                    TextButton(
                      onPressed:
                          !_busy &&
                              (_securityPage + 1) * 100 <
                                  _securityDevices.length
                          ? () => setState(() => _securityPage++)
                          : null,
                      child: const Text('Next devices'),
                    ),
                  ],
                ),
                for (final device
                    in _securityDevices.skip(_securityPage * 100).take(100))
                  _securityDevice(device),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : _reload,
          child: const Text('Reload report'),
        ),
        if (widget.canRotate)
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context, 'rotate'),
            child: const Text('Rotate account key'),
          ),
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    ),
  );
}
