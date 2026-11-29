import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'native.dart';

/// Public enrollment metadata only, NOT an X25519 wrapping keypair. Flutter
/// unlocks the password-wrapped account keyfile; it does not open device wraps.
/// Future device-wrap support needs a separate platform-keystore migration.
class InstallIdentity {
  const InstallIdentity(this.id, this.publicKey);
  final String id;
  final String publicKey;

  Map<String, dynamic> get payload => {
    'id': id,
    'name': 'Device',
    'platform': Platform.operatingSystem,
    'public_key': publicKey,
  };

  static bool validId(Object? value) =>
      value is String &&
      value.length == 36 &&
      RegExp(
        r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
      ).hasMatch(value) &&
      value != '00000000-0000-0000-0000-000000000000';

  static bool _validKey(Object? value) {
    if (value is! String) return false;
    try {
      final bytes = base64Decode(value);
      return bytes.length == 32 &&
          bytes.any((b) => b != 0) &&
          base64Encode(bytes) == value;
    } catch (_) {
      return false;
    }
  }
}

/// Each exact endpoint/account gets its own atomic, versioned preference value.
/// No email, device label, password, verifier, token or private key is stored.
/// Preference deletion/reinstallation is not recoverable identity storage.
class InstallIdentityStore {
  InstallIdentityStore(this.prefs);
  final SharedPreferences prefs;

  static String key(String server, String accountId) =>
      'installIdentity.v1.${base64Url.encode(utf8.encode(jsonEncode([server, accountId])))}';

  static StateError _failure() => StateError(
    'Install identity unavailable. Sign-in stopped; existing identity was not reset.',
  );

  Future<InstallIdentity> load(String server, String accountId) async {
    if (!InstallIdentity.validId(accountId)) throw _failure();
    final preference = key(server, accountId);
    InstallIdentity identity;
    if (prefs.containsKey(preference)) {
      try {
        final record =
            jsonDecode(prefs.getString(preference)!) as Map<String, dynamic>;
        if (record.length != 3 ||
            record['version'] is! int ||
            record['version'] != 1 ||
            !InstallIdentity.validId(record['id']) ||
            !InstallIdentity._validKey(record['public_key'])) {
          throw _failure();
        }
        identity = InstallIdentity(
          record['id'] as String,
          record['public_key'] as String,
        );
      } catch (_) {
        // Invalid/unknown/partial records must never become a fresh enrollment.
        throw _failure();
      }
    } else {
      identity = InstallIdentity(
        const Uuid().v4(),
        NativeBridge.instance.enrollmentPublicKey(),
      );
    }
    // SharedPreferences caches before platform acknowledgement, even on false.
    // Re-acknowledge on every load so a failed cached write cannot admit auth on
    // retry. No enrollment request is sent until this complete pair is saved.
    await _save(preference, identity);
    return identity;
  }

  Future<void> adopt(
    String server,
    String accountId,
    InstallIdentity identity,
    Object? returnedId,
  ) async {
    if (!InstallIdentity.validId(returnedId)) throw _failure();
    await _save(
      key(server, accountId),
      InstallIdentity(returnedId as String, identity.publicKey),
    );
  }

  Future<void> _save(String key, InstallIdentity identity) async {
    try {
      if (!await prefs.setString(
        key,
        jsonEncode({
          'version': 1,
          'id': identity.id,
          'public_key': identity.publicKey,
        }),
      )) {
        throw _failure();
      }
    } catch (_) {
      throw _failure();
    }
  }
}
