// A real Windows PE whose image and working directory remain in use until the
// test's exact process owner terminates it. No updater or Flutter dependencies.
import 'dart:io';

Future<void> main() async {
  final home = File(Platform.resolvedExecutable).parent;
  File('${home.path}/started').writeAsStringSync('$pid');
  await Future<void>.delayed(const Duration(minutes: 1));
}
