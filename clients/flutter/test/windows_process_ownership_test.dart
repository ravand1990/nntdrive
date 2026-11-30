import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nntdrive/update_handoff.dart';

import 'fixtures/owned_windows_process.dart';

Future<void> waitForMarker(File marker) async {
  final watch = Stopwatch()..start();
  while (!await marker.exists()) {
    if (watch.elapsed > const Duration(seconds: 10)) {
      throw StateError('Fixture child did not start.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

String literal(String value) => "'${value.replaceAll("'", "''")}'";

void main() {
  test(
    'owned Windows children release image locks on success and failure',
    () async {
      final root = await Directory.systemTemp.createTemp(
        "owned O'Brien & child-",
      );
      Process? unrelated;
      addTearDown(() async {
        if (unrelated != null) {
          unrelated.kill();
          await unrelated.exitCode.timeout(const Duration(seconds: 10));
        }
        await root.delete(recursive: true);
      });
      final dart =
          '${Platform.environment['FLUTTER_ROOT']}/bin/cache/dart-sdk/bin/dart.exe';
      final compiled = File('${root.path}/probe.exe');
      final compile = await Process.run(dart, [
        'compile',
        'exe',
        'test/fixtures/update_restart_lock_probe.dart',
        '-o',
        compiled.path,
      ]);
      expect(
        compile.exitCode,
        0,
        reason: '${compile.stdout}\n${compile.stderr}',
      );

      final other = await Directory('${root.path}/unrelated').create();
      final otherExe = await compiled.copy('${other.path}/probe.exe');
      unrelated = await Process.start(
        otherExe.path,
        [],
        workingDirectory: other.path,
      );
      // Drain both streams and retain a Dart process owner for the unrelated child.
      final otherOut = unrelated.stdout.drain<void>();
      final otherErr = unrelated.stderr.drain<void>();
      await waitForMarker(File('${other.path}/started'));

      for (final fail in [false, true]) {
        final install = await Directory('${root.path}/case-$fail').create();
        final executable = await compiled.copy('${install.path}/probe.exe');
        final locked = File('${install.path}/lock-confirmed');
        final body =
            '''
Start-Process -FilePath ${literal(executable.path)} -WorkingDirectory ${literal(install.path)} -ErrorAction Stop | Out-Null
\$deadline = [DateTime]::UtcNow.AddSeconds(10)
while (!(Test-Path -LiteralPath ${literal('${install.path}/started')})) {
  if ([DateTime]::UtcNow -gt \$deadline) { throw 'Child did not start.' }
  Start-Sleep -Milliseconds 20
}
if (\$ownedChildren.Count -ne 1 -or \$ownedChildren[0].HasExited) { throw 'Child must still be alive.' }
\$blocked = \$false
try { [IO.File]::Delete(${literal(executable.path)}) }
catch [IO.IOException] { \$blocked = \$true }
catch [UnauthorizedAccessException] { \$blocked = \$true }
if (!\$blocked) { throw 'Expected a live executable-image lock.' }
[IO.File]::WriteAllText(${literal(locked.path)}, 'locked while helper body completed')
${fail ? "throw 'injected fixture failure'" : ''}
''';
        final result = await Process.run('powershell.exe', [
          '-NoProfile',
          '-NonInteractive',
          '-EncodedCommand',
          encodePowerShellCommand(withOwnedWindowsProcesses(body)),
        ]);
        expect(
          result.exitCode,
          fail ? 1 : 0,
          reason: '${result.stdout}\n${result.stderr}',
        );
        if (fail) {
          expect(
            result.stderr.toString(),
            contains('injected fixture failure'),
          );
        }
        expect(await locked.exists(), isTrue);
        // One delete, no sleep/retry: helper return alone was insufficient above.
        await install.delete(recursive: true);
        expect(await install.exists(), isFalse);
        // Cleanup must not kill another copy, even with the same executable name.
        expect(
          () => otherExe.deleteSync(),
          throwsA(isA<FileSystemException>()),
        );
      }
      unrelated.kill();
      await unrelated.exitCode.timeout(const Duration(seconds: 10));
      await Future.wait([otherOut, otherErr]);
      unrelated = null;
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
