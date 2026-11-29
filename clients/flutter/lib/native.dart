// Dart bindings for the Rust client core (crates/ffi).
//
// All crypto and content handling happens in Rust. Dart only passes UTF-8 JSON
// and never sees plaintext keys. Long upload/download calls run in an isolate.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'session_operations.dart';

class NativeException implements Exception {
  NativeException(this.message);
  final String message;
  @override
  String toString() => message;
}

typedef _Str1Native = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _Str1Dart = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _Str2Native = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _Str2Dart = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _Handle1Native = Pointer<Utf8> Function(Uint64);
typedef _NoArgNative = Pointer<Utf8> Function();
typedef _NoArgDart = Pointer<Utf8> Function();
typedef _Handle1Dart = Pointer<Utf8> Function(int);
typedef _Handle2Native = Pointer<Utf8> Function(
    Uint64, Pointer<Utf8>, Pointer<Utf8>);
typedef _Handle2Dart = Pointer<Utf8> Function(
    int, Pointer<Utf8>, Pointer<Utf8>);
typedef _UploadNative = Pointer<Utf8> Function(Uint64, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _UploadDart = Pointer<Utf8> Function(int, Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _DownloadNative = Pointer<Utf8> Function(Uint64, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _DownloadDart = Pointer<Utf8> Function(int, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);
typedef _VersionNative = Uint32 Function();
typedef _VersionDart = int Function();
typedef _SyncExNative = Pointer<Utf8> Function(
    Uint64,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>);
typedef _SyncExDart = Pointer<Utf8> Function(int, Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);

typedef _ProgressNative = Void Function(Pointer<Utf8>);
typedef _RequestNative = Pointer<Utf8> Function(
    Uint64, Pointer<Utf8>, Pointer<NativeFunction<_ProgressNative>>);
typedef _RequestDart = Pointer<Utf8> Function(
    int, Pointer<Utf8>, Pointer<NativeFunction<_ProgressNative>>);

// Keep the worker closure outside the receiving callback's lexical context:
// Dart otherwise captures unsendable completers/listeners implicitly.
Future<Map<String, dynamic>> _runSyncRequest(
        int handle, String encoded, int address) =>
    Isolate.run(
        () => NativeBridge.instance._syncRequest(handle, encoded, address));

typedef _BackfillNative = Pointer<Utf8> Function(Uint64, Pointer<Utf8>);
typedef _BackfillDart = Pointer<Utf8> Function(int, Pointer<Utf8>);

// No callback or listener crosses isolates: this bounded operation returns one
// owned string, decoded/freed on its worker isolate using the normal ABI helper.
Future<Map<String, dynamic>> _runBackfill(int handle, String request) =>
    Isolate.run(() => NativeBridge.instance._backfill(handle, request));

Future<Map<String, dynamic>> _runCopy(int handle, String request) =>
    Isolate.run(() => NativeBridge.instance._copyFile(handle, request));

// Rotation runs two KDF passes plus HTTP, so it stays off the UI isolate like
// every other blocking bridge call. Only an owned JSON string crosses back.
Future<Map<String, dynamic>> _runRotate(int handle, String request) =>
    Isolate.run(() => NativeBridge.instance._rotateAccountKey(handle, request));

Future<bool> _runLocalFileMatches(String request) =>
    Isolate.run(() => NativeBridge.instance._localFileMatches(request));

Future<Map<String, dynamic>> _runOverviewCall(
        int handle, String symbol, String encoded) =>
    Isolate.run(() {
      final bridge = NativeBridge.instance;
      final f = bridge._lib.lookupFunction<_BackfillNative, _BackfillDart>(symbol);
      final input = bridge._cstr(encoded);
      try {
        return bridge._decode(f(handle, input));
      } finally {
        malloc.free(input);
      }
    });

Future<Map<String, dynamic>> _runSyncInspect(int handle, String encoded) =>
    Isolate.run(() {
      final bridge = NativeBridge.instance;
      final f = bridge._lib.lookupFunction<_BackfillNative, _BackfillDart>(
          'nntdrive_sync_inspect');
      final input = bridge._cstr(encoded);
      try {
        return bridge._decode(f(handle, input));
      } finally {
        malloc.free(input);
      }
    });

// Capture only opaque IDs/envelopes and the process-local handle, never the
// bridge (DynamicLibrary), a Session, listeners or completers.
Future<List<String>> _runOpenNames(
        int handle, List<({String id, String nameEnc})> names) =>
    Isolate.run(() {
      try {
        final bridge = NativeBridge.instance;
        return names
            .map((n) => bridge.openName(handle, n.id, n.nameEnc))
            .toList();
      } catch (_) {
        throw NativeException('Encrypted names unavailable');
      }
    });

class NativeBridge {
  NativeBridge._(this._lib) {
    _free = _lib.lookupFunction<_FreeNative, _FreeDart>('nntdrive_string_free');
    final version = _lib
        .lookupFunction<_VersionNative, _VersionDart>('nntdrive_abi_version')();
    if (version != 1) {
      throw NativeException('Unsupported native core ABI version $version');
    }
  }

  static NativeBridge? _instance;
  static NativeBridge get instance => _instance ??= NativeBridge._(_open());

  final _operations = SessionOperations();

  /// Stop admitting handle-based workers and wait for their terminal callbacks.
  Future<void> drainSession(int handle) => _operations.drain(handle);

  final DynamicLibrary _lib;
  late final _FreeDart _free;

  static DynamicLibrary _open() {
    try {
      final override = Platform.environment['NNTDRIVE_FFI_PATH'];
      if (override != null && override.isNotEmpty) {
        return DynamicLibrary.open(override);
      }
      if (Platform.isAndroid) {
        return DynamicLibrary.open('libnntdrive_ffi.so');
      }
      if (Platform.isWindows) {
        return DynamicLibrary.open('nntdrive_ffi.dll');
      }
      if (Platform.isLinux) {
        final exeDir = File(Platform.resolvedExecutable).parent;
        final bundled = File('${exeDir.path}/lib/libnntdrive_ffi.so');
        if (bundled.existsSync()) {
          return DynamicLibrary.open(bundled.path);
        }
        return DynamicLibrary.open('libnntdrive_ffi.so');
      }
      if (Platform.isMacOS) {
        return DynamicLibrary.open('libnntdrive_ffi.dylib');
      }
    } catch (e) {
      throw NativeException('Cannot load the NNTDrive native core: $e\n'
          'Build it with scripts/build-clients.sh (Linux/Android) and bundle it with the app.');
    }
    throw NativeException('Unsupported platform for the native core');
  }

  Pointer<Utf8> _cstr(String value) => value.toNativeUtf8();

  Map<String, dynamic> _decode(Pointer<Utf8> ptr) {
    try {
      if (ptr == nullptr) {
        throw NativeException('native core returned null');
      }
      final text = ptr.toDartString();
      final value = jsonDecode(text);
      if (value is! Map<String, dynamic>) {
        throw NativeException('native core returned malformed JSON');
      }
      if (value['ok'] != true) {
        throw NativeException(
            value['error']?.toString() ?? 'native operation failed');
      }
      return value;
    } finally {
      _free(ptr);
    }
  }

  /// Local-only canonical/case comparison; never send this value to the API.
  String nameCollisionKey(String name) {
    final f = _lib.lookupFunction<_Str1Native, _Str1Dart>(
        'nntdrive_name_collision_key');
    final p = _cstr(name);
    try {
      return _decode(f(p))['comparison'] as String;
    } finally {
      malloc.free(p);
    }
  }

  /// Free bytes on the filesystem that holds [path], or null when the loaded
  /// native core predates this call. A read-only syscall wrapper: the path and
  /// the result stay on this device.
  int? freeSpaceBytes(String path) {
    final Pointer<Utf8> Function(Pointer<Utf8>) lookup;
    try {
      lookup = _lib.lookupFunction<_Str1Native, _Str1Dart>(
        'nntdrive_free_space',
      );
    } catch (_) {
      // An older bundled core simply has no free-space call.
      return null;
    }
    final p = _cstr(path);
    try {
      final free = _decode(lookup(p))['freeBytes'];
      return free is int && free >= 0 ? free : null;
    } finally {
      malloc.free(p);
    }
  }

  /// Runs disk hashing off the UI isolate; the result is a refresh-time snapshot.
  Future<bool> localFileMatches(Map<String, dynamic> request) async {
    final handle = request['handle'] as int;
    return _operations.run(handle, () {
      final encoded = jsonEncode(request);
      return _runLocalFileMatches(encoded);
    });
  }

  bool _localFileMatches(String encoded) {
    final f = _lib.lookupFunction<_Str1Native, _Str1Dart>(
        'nntdrive_local_file_matches');
    final request = _cstr(encoded);
    try {
      return _decode(f(request))['matches'] == true;
    } finally {
      malloc.free(request);
    }
  }

  Map<String, dynamic> generateAccount(String password) {
    final f = _lib
        .lookupFunction<_Str1Native, _Str1Dart>('nntdrive_generate_account');
    final p = _cstr(password);
    try {
      return _decode(f(p));
    } finally {
      malloc.free(p);
    }
  }

  Future<Map<String, dynamic>> generateAccountAsync(String password) =>
      Isolate.run(() => NativeBridge.instance.generateAccount(password));

  Future<String> deriveVerifierAsync(String password, String accountId) =>
      Isolate.run(
          () => NativeBridge.instance.deriveVerifier(password, accountId));

  Future<Map<String, dynamic>> unlockAsync(
          String keyfileJson, String password) =>
      Isolate.run(() => NativeBridge.instance.unlock(keyfileJson, password));

  String deriveVerifier(String password, String accountId) {
    final f =
        _lib.lookupFunction<_Str2Native, _Str2Dart>('nntdrive_derive_verifier');
    final a = _cstr(password);
    final b = _cstr(accountId);
    try {
      return _decode(f(a, b))['verifier'] as String;
    } finally {
      malloc.free(a);
      malloc.free(b);
    }
  }

  Map<String, dynamic> unlock(String keyfileJson, String password) {
    final f = _lib.lookupFunction<_Str2Native, _Str2Dart>('nntdrive_unlock');
    final a = _cstr(keyfileJson);
    final b = _cstr(password);
    try {
      return _decode(f(a, b));
    } finally {
      malloc.free(a);
      malloc.free(b);
    }
  }

  void lock(int handle) {
    final f = _lib.lookupFunction<Void Function(Uint64), void Function(int)>(
        'nntdrive_lock');
    f(handle);
  }

  Future<Map<String, dynamic>> backfillReferencesAsync(
          int handle, String baseUrl, String token) =>
      _operations.run(handle, () =>
        _runBackfill(handle, jsonEncode({'baseUrl': baseUrl, 'token': token})));

  Map<String, dynamic> _backfill(int handle, String request) {
    final f = _lib.lookupFunction<_BackfillNative, _BackfillDart>(
        'nntdrive_backfill_references');
    final input = _cstr(request);
    try {
      return _decode(f(handle, input));
    } finally {
      malloc.free(input);
    }
  }

  Future<Map<String, dynamic>> copyFileAsync(
          int handle, Map<String, dynamic> request) =>
      _operations.run(handle, () => _runCopy(handle, jsonEncode(request)));

  Map<String, dynamic> _copyFile(int handle, String request) {
    final f = _lib.lookupFunction<_BackfillNative, _BackfillDart>(
        'nntdrive_copy_file');
    final input = _cstr(request);
    try {
      return _decode(f(handle, input));
    } finally {
      malloc.free(input);
    }
  }

  /// Rotates the account key from the unlocked handle and publishes it.
  ///
  /// The rotated keyfile stays password-wrapped; only it, the new epoch and —
  /// when a recovery kit was replaced — the new kit and one-time code come back.
  Future<Map<String, dynamic>> rotateAccountKeyAsync(
          int handle, Map<String, dynamic> request) =>
      _operations.run(handle, () => _runRotate(handle, jsonEncode(request)));

  Map<String, dynamic> _rotateAccountKey(int handle, String request) {
    final f = _lib.lookupFunction<_BackfillNative, _BackfillDart>(
        'nntdrive_rotate_account_key');
    final input = _cstr(request);
    try {
      return _decode(f(handle, input));
    } finally {
      malloc.free(input);
    }
  }

  /// Public-only enrollment identifier; never exports private device material.
  String enrollmentPublicKey() {
    final f = _lib.lookupFunction<_NoArgNative, _NoArgDart>(
        'nntdrive_device_enrollment_public_key');
    return _decode(f())['public_key'] as String;
  }

  Map<String, dynamic> deviceIdentity() {
    final f = _lib.lookupFunction<_Handle1Native, _Handle1Dart>(
        'nntdrive_device_identity');
    return _decode(f(0));
  }

  Map<String, dynamic> recoveryKit(int handle) {
    final f = _lib
        .lookupFunction<_Handle1Native, _Handle1Dart>('nntdrive_recovery_kit');
    return _decode(f(handle));
  }

  String sealName(int handle, String nodeId, String name) {
    final f =
        _lib.lookupFunction<_Handle2Native, _Handle2Dart>('nntdrive_seal_name');
    final a = _cstr(nodeId);
    final b = _cstr(name);
    try {
      return _decode(f(handle, a, b))['name_enc'] as String;
    } finally {
      malloc.free(a);
      malloc.free(b);
    }
  }

  /// One bounded, ordered, authenticated batch on a worker isolate. No new ABI,
  /// ciphertext format or key material crosses the isolate boundary. Callers
  /// must also own their complete listing/build workflow through completion.
  Future<List<String>> openNamesAsync(
      int handle, List<({String id, String nameEnc})> names) async {
    if (names.isEmpty || names.length > 128) {
      throw NativeException('Encrypted names unavailable');
    }
    final batch = List<({String id, String nameEnc})>.of(names);
    try {
      return await _operations.run(handle, () => _runOpenNames(handle, batch));
    } catch (_) {
      throw NativeException('Encrypted names unavailable');
    }
  }

  String openName(int handle, String nodeId, String nameEncB64) {
    final f =
        _lib.lookupFunction<_Handle2Native, _Handle2Dart>('nntdrive_open_name');
    final a = _cstr(nodeId);
    final b = _cstr(nameEncB64);
    try {
      return _decode(f(handle, a, b))['name'] as String;
    } finally {
      malloc.free(a);
      malloc.free(b);
    }
  }

  Map<String, dynamic> upload({
    required int handle,
    required String baseUrl,
    required String token,
    required String fileId,
    required String revisionId,
    required String parentRevision,
    required String path,
  }) {
    final f =
        _lib.lookupFunction<_UploadNative, _UploadDart>('nntdrive_upload');
    final args = [baseUrl, token, fileId, revisionId, parentRevision, path]
        .map(_cstr)
        .toList();
    try {
      return _decode(
          f(handle, args[0], args[1], args[2], args[3], args[4], args[5]));
    } finally {
      for (final a in args) {
        malloc.free(a);
      }
    }
  }

  Map<String, dynamic> download({
    required int handle,
    required String baseUrl,
    required String token,
    required String fileId,
    required String revisionId,
    required String destination,
  }) {
    final f = _lib
        .lookupFunction<_DownloadNative, _DownloadDart>('nntdrive_download');
    final args =
        [baseUrl, token, fileId, revisionId, destination].map(_cstr).toList();
    try {
      return _decode(f(handle, args[0], args[1], args[2], args[3], args[4]));
    } finally {
      for (final a in args) {
        malloc.free(a);
      }
    }
  }

  Map<String, dynamic> syncRun({
    required int handle,
    required String baseUrl,
    required String token,
    required String remoteRootId,
    required String localPath,
    required String journalPath,
    required String deviceName,
    String excludedJson = '[]',
  }) {
    final f =
        _lib.lookupFunction<_SyncExNative, _SyncExDart>('nntdrive_sync_run_ex');
    final args = [
      baseUrl,
      token,
      remoteRootId,
      localPath,
      journalPath,
      deviceName,
      excludedJson,
    ].map(_cstr).toList();
    try {
      return _decode(f(handle, args[0], args[1], args[2], args[3], args[4],
          args[5], args[6]));
    } finally {
      for (final a in args) {
        malloc.free(a);
      }
    }
  }

  Future<Map<String, dynamic>> syncRunAsync({
    required int handle,
    required String baseUrl,
    required String token,
    required String remoteRootId,
    required String localPath,
    required String journalPath,
    required String deviceName,
    String excludedJson = '[]',
  }) =>
      _operations.run(
          handle,
          () => _syncRunAsync(
              handle: handle,
              baseUrl: baseUrl,
              token: token,
              remoteRootId: remoteRootId,
              localPath: localPath,
              journalPath: journalPath,
              deviceName: deviceName,
              excludedJson: excludedJson));

  Future<Map<String, dynamic>> _syncRunAsync({
    required int handle,
    required String baseUrl,
    required String token,
    required String remoteRootId,
    required String localPath,
    required String journalPath,
    required String deviceName,
    String excludedJson = '[]',
  }) {
    final args = <String, dynamic>{
      'handle': handle,
      'baseUrl': baseUrl,
      'token': token,
      'remoteRootId': remoteRootId,
      'localPath': localPath,
      'journalPath': journalPath,
      'deviceName': deviceName,
      'excludedJson': excludedJson,
    };
    return Isolate.run(() {
      final a = args;
      return NativeBridge.instance.syncRun(
        handle: a['handle'] as int,
        baseUrl: a['baseUrl'] as String,
        token: a['token'] as String,
        remoteRootId: a['remoteRootId'] as String,
        localPath: a['localPath'] as String,
        journalPath: a['journalPath'] as String,
        deviceName: a['deviceName'] as String,
        excludedJson: a['excludedJson'] as String,
      );
    });
  }

  /// Read-only plan of what a real sync would change for one folder. No local
  /// file, journal row or remote state is written; the core may only refresh
  /// its own content-hash cache. Runs off the UI isolate.
  Future<Map<String, dynamic>> syncInspectAsync(
          int handle, Map<String, dynamic> request) =>
      _operations.run(handle,
          () => _runSyncInspect(handle, jsonEncode(request)));

  /// Overview-specific complete comparison followed by bounded owned pages.
  /// The consumer is awaited before requesting another page. The whole workflow
  /// (including cancellation/failure cleanup) stays in session drain; an idle
  /// cursor is never exposed to callers. This is result paging, not scan paging.
  /// Each action's `case_collision` already covers BOTH endpoints against the
  /// complete evidence, independent of where collision pairs are paged.
  Future<void> syncOverviewPagesAsync(
    int handle,
    Map<String, dynamic> request, {
    required Future<void> Function(Map<String, dynamic>) onPage,
    bool Function()? shouldContinue,
    int pageSize = 256,
  }) => _operations.run(handle, () async {
    if (pageSize < 1 || pageSize > 256) {
      throw ArgumentError.value(pageSize, 'pageSize');
    }
    if (shouldContinue?.call() == false) return;
    final opened = await _runOverviewCall(handle, 'nntdrive_sync_overview_open',
        jsonEncode({...request, 'pageSize': pageSize}));
    final cursor = opened['cursor'] as int;
    try {
      while (shouldContinue?.call() != false) {
        final page = await _runOverviewCall(handle, 'nntdrive_sync_overview_page',
            jsonEncode({'cursor': cursor, 'operation': 'next'}));
        if (shouldContinue?.call() == false) return;
        await onPage(page);
        if (page['done'] == true) return;
      }
    } finally {
      // Shutdown can reject new admissions; cleanup is part of this admitted
      // workflow and must finish before session drain permits key revocation.
      await _runOverviewCall(handle, 'nntdrive_sync_overview_page',
          jsonEncode({'cursor': cursor, 'operation': 'close'}));
    }
  });

  // Isolate helpers: all parameters are primitives, so nothing unsafe crosses
  /// Runs the core off the UI thread. NativeCallable.listener is deliberately
  /// created on the receiving isolate: Tokio threads may emit events freely.
  Future<Map<String, dynamic>> syncRequestAsync(
          int handle, Map<String, dynamic> request,
          {void Function(Map<String, dynamic>)? onProgress}) =>
      _operations.run(handle,
          () => _syncRequestAsync(handle, request, onProgress: onProgress));

  Future<Map<String, dynamic>> _syncRequestAsync(
      int handle, Map<String, dynamic> request,
      {void Function(Map<String, dynamic>)? onProgress}) async {
    // Fail before creating a callback if an old DLL is accidentally bundled.
    _lib.lookupFunction<_RequestNative, _RequestDart>('nntdrive_sync_request');
    final finished = Completer<void>();
    final listener =
        NativeCallable<_ProgressNative>.listener((Pointer<Utf8> ptr) {
      try {
        final event = jsonDecode(ptr.toDartString()) as Map<String, dynamic>;
        if (event['finished'] == true) {
          if (!finished.isCompleted) finished.complete();
        } else {
          onProgress?.call(event);
        }
      } finally {
        _free(ptr);
      }
    });
    final address = listener.nativeFunction.address;
    final encoded = jsonEncode(request);
    try {
      final result = await _runSyncRequest(handle, encoded, address);
      await finished.future;
      if (result['ok'] != true) {
        throw NativeException(result['error'].toString());
      }
      return result;
    } finally {
      listener.close();
    }
  }

  Map<String, dynamic> _syncRequest(int handle, String request, int callback) {
    final f = _lib
        .lookupFunction<_RequestNative, _RequestDart>('nntdrive_sync_request');
    final input = _cstr(request);
    try {
      final output = f(handle, input,
          Pointer<NativeFunction<_ProgressNative>>.fromAddress(callback));
      try {
        return _decode(output);
      } on NativeException catch (e) {
        return {'ok': false, 'error': e.message};
      }
    } finally {
      malloc.free(input);
    }
  }

  // Isolate helpers: all parameters are primitives, so nothing unsafe crosses
  // an isolate boundary.
  Future<Map<String, dynamic>> uploadAsync({
    required int handle,
    required String baseUrl,
    required String token,
    required String fileId,
    required String revisionId,
    required String parentRevision,
    required String path,
  }) =>
      _operations.run(
          handle,
          () => _uploadAsync(
              handle: handle,
              baseUrl: baseUrl,
              token: token,
              fileId: fileId,
              revisionId: revisionId,
              parentRevision: parentRevision,
              path: path));

  Future<Map<String, dynamic>> _uploadAsync({
    required int handle,
    required String baseUrl,
    required String token,
    required String fileId,
    required String revisionId,
    required String parentRevision,
    required String path,
  }) {
    final args = <String, dynamic>{
      'handle': handle,
      'baseUrl': baseUrl,
      'token': token,
      'fileId': fileId,
      'revisionId': revisionId,
      'parentRevision': parentRevision,
      'path': path,
    };
    return Isolate.run(() {
      final a = args;
      return NativeBridge.instance.upload(
        handle: a['handle'] as int,
        baseUrl: a['baseUrl'] as String,
        token: a['token'] as String,
        fileId: a['fileId'] as String,
        revisionId: a['revisionId'] as String,
        parentRevision: a['parentRevision'] as String,
        path: a['path'] as String,
      );
    });
  }

  Future<Map<String, dynamic>> downloadAsync({
    required int handle,
    required String baseUrl,
    required String token,
    required String fileId,
    required String revisionId,
    required String destination,
  }) =>
      _operations.run(
          handle,
          () => _downloadAsync(
              handle: handle,
              baseUrl: baseUrl,
              token: token,
              fileId: fileId,
              revisionId: revisionId,
              destination: destination));

  Future<Map<String, dynamic>> _downloadAsync({
    required int handle,
    required String baseUrl,
    required String token,
    required String fileId,
    required String revisionId,
    required String destination,
  }) {
    final args = <String, dynamic>{
      'handle': handle,
      'baseUrl': baseUrl,
      'token': token,
      'fileId': fileId,
      'revisionId': revisionId,
      'destination': destination,
    };
    return Isolate.run(() {
      final a = args;
      return NativeBridge.instance.download(
        handle: a['handle'] as int,
        baseUrl: a['baseUrl'] as String,
        token: a['token'] as String,
        fileId: a['fileId'] as String,
        revisionId: a['revisionId'] as String,
        destination: a['destination'] as String,
      );
    });
  }
}
