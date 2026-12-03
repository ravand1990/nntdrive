import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nntdrive/browser_commands.dart';
import 'package:nntdrive/api.dart';
import 'package:nntdrive/appearance.dart';
import 'package:nntdrive/browser_file_details.dart';
import 'package:nntdrive/browser_views.dart';
import 'package:nntdrive/main.dart';
import 'package:nntdrive/item_actions.dart';
import 'package:nntdrive/move_dialog.dart';
import 'package:nntdrive/file_copy.dart';
import 'package:nntdrive/native.dart';
import 'package:nntdrive/session_operations.dart';
import 'package:nntdrive/update_checks.dart';

import 'browser_commands_test.dart' show chord;
import 'browser_views_test.dart' show BrowserApi, BrowserSync, file;

class SelectionApi extends BrowserApi {
  final deleted = <String>[];
  final renamed = <({String id, String sealed, List<RemoteFile>? siblings})>[];
  Future<void>? renameGate;
  int? renameStatus;
  @override
  Future<void> renameFile(String id, String nameEnc,
      {String? parentId, List<RemoteFile>? siblings}) async {
    renamed.add((id: id, sealed: nameEnc, siblings: siblings));
    if (renameGate != null) await renameGate;
    if (renameStatus != null) throw ApiException(renameStatus!, 'fixture', 'private diagnostics');
    final index = entries.indexWhere((f) => f.id == id);
    final old = entries[index];
    entries[index] = RemoteFile(old.id, old.parentId, nameEnc, old.isDir,
        old.size, old.favorite, old.revision + 1, old.currentVersion);
  }


  @override
  Future<void> deleteFile(String id) async {
    deleted.add(id);
    entries.removeWhere((entry) => entry.id == id);
  }
}

void main() {
  Future<void> tapLabel(WidgetTester tester, String label) async {
    final target = find.text(label);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }
  Future<(Session, SelectionApi, FilesPage)> mount(WidgetTester tester,
      {int count = 3}) async {
    final bridge = NativeBridge.instance;
    final keys = await tester.runAsync(
        () => bridge.generateAccountAsync('selection fixture password'));
    final handle = bridge.unlock(jsonEncode(keys!['keyfile']),
        'selection fixture password')['handle'] as int;
    final api = SelectionApi();
    for (var i = 0; i < count; i++) {
      final id = '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';
      api.entries.add(file(id, dir: i == 0, size: i + 10,
          sealed: bridge.sealName(handle, id, 'Entry ${i.toString().padLeft(5, '0')}')));
    }
    final operations = SessionOperations();
    final session = Session(server: api.baseUrl, token: 'test', handle: handle,
        accountId: 'account', email: 'test@example.invalid', operations: operations);
    final sync = BrowserSync(server: api.baseUrl, token: 'test', handle: handle, api: api);
    final page = FilesPage(session: session, sync: sync, operations: operations,
        updates: UpdateChecks(check: () async => null, prompt: (_) async => true),
        themeMode: ThemeMode.light, onTheme: (_) {}, onSignOut: () {}, api: api);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      sync.dispose();
      session.search.close();
      bridge.lock(handle);
    });
    await tester.pumpWidget(MaterialApp(home: page));
    await tester.pumpAndSettle();
    return (session, api, page);
  }

  Future<void> select(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Select items'));
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
  }

  Future<void> contextKey(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
  }

  Future<void> copyPalette(WidgetTester tester, {bool help = false}) async {
    await chord(tester, help ? LogicalKeyboardKey.slash : LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
  }

  Future<void> beginInline(WidgetTester tester, {bool grid = false, bool folder = false}) async {
    if (grid) await tapLabel(tester, 'Grid');
    await select(tester);
    await tester.tap(find.text(folder ? 'Entry 00000' : 'Entry 00001'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inline-rename-name')), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  }

  for (final grid in [false, true]) {
    for (final folder in [false, true]) {
      testWidgets('inline rename guarded success ${grid ? 'grid' : 'list'} ${folder ? 'folder' : 'file'}', (tester) async {
        final (session, api, _) = await mount(tester);
        final source = api.entries[folder ? 0 : 1];
        final reads = api.parents.length;
        await beginInline(tester, grid: grid, folder: folder);
        expect(api.parents.length, reads);
        final input = find.byKey(const ValueKey('inline-rename-name'));
        await tester.tap(input);
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(input).focusNode!.hasPrimaryFocus, isTrue);
        final writeGate = Completer<void>();
        api.renameGate = writeGate.future;
        await tester.enterText(input, 'New name');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(api.parents.length, reads + 1, reason: 'Exactly one fresh preflight while write is pending');
        writeGate.complete();
        await tester.pumpAndSettle();
        expect(api.renamed, hasLength(1));
        expect(api.renamed.single.id, source.id);
        expect(api.renamed.single.siblings, contains(same(source)));
        expect(api.renamed.single.sealed, isNot(contains('New name')));
        expect(NativeBridge.instance.openName(session.handle, source.id,
            api.renamed.single.sealed), 'New name');
        expect(api.parents.length, reads + 3, reason: 'Fresh preflight followed by ordinary listing/conflict refresh');
        expect(find.byKey(const ValueKey('inline-rename-name')), findsNothing);
        expect(find.text('New name'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('inline rename validation collision unchanged Escape and no blur commit', (tester) async {
    final (_, api, _) = await mount(tester);
    await beginInline(tester);
    final input = find.byKey(const ValueKey('inline-rename-name'));
    await tester.enterText(input, 'CON');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('This name is reserved on Windows.'), findsOneWidget);
    expect(tester.widget<TextField>(input).controller!.text, 'CON');
    expect(api.renamed, isEmpty);
    await tester.enterText(input, 'entry 00000');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.textContaining('already exists'), findsOneWidget);
    expect(tester.widget<TextField>(input).controller!.text, 'entry 00000');
    expect(api.renamed, isEmpty);
    await tester.enterText(input, 'Entry 00001');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(input, findsNothing);
    expect(api.renamed, isEmpty);
    await tester.tap(find.text('Entry 00001'));
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    await tester.enterText(input, 'Draft');
    await tester.tap(find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == 'Filter this folder'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(input).focusNode!.hasFocus, isFalse);
    expect(input, findsOneWidget);
    expect(api.renamed, isEmpty);
    await tester.tap(input);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(input, findsNothing);
    expect(api.renamed, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final invalidation in ['refresh', 'filter', 'clear', 'view', 'sort', 'selection', 'navigation', 'close', 'dispose']) {
    testWidgets('inline rename suspended preflight rejects $invalidation', (tester) async {
      final (session, api, _) = await mount(tester);
      await beginInline(tester);
      final input = find.byKey(const ValueKey('inline-rename-name'));
      await tester.enterText(input, 'Draft');
      final gate = Completer<void>();
      api.gate = gate.future;
      await tester.tap(find.text('Save'));
      await tester.pump();
      switch (invalidation) {
        case 'refresh': await tester.tap(find.byTooltip('Refresh'));
        case 'filter': await tester.enterText(find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == 'Filter this folder'), 'missing');
        case 'clear': await tapLabel(tester, 'Clear selection');
        case 'view': await tapLabel(tester, 'Grid');
        case 'sort': await tapLabel(tester, 'Ascending');
        case 'selection': await tester.tap(find.text('Entry 00002'));
        case 'navigation': tester.widget<BrowserFilesView>(find.byType(BrowserFilesView)).onOpen(api.entries[0]);
        case 'close': session.search.close();
        case 'dispose': await tester.pumpWidget(const SizedBox());
      }
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();
      expect(api.renamed, isEmpty);
      expect(input, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('inline rename IME submission and definite rejection retain draft', (tester) async {
    final (_, api, _) = await mount(tester);
    await beginInline(tester);
    final input = find.byKey(const ValueKey('inline-rename-name'));
    tester.widget<TextField>(input).controller!.value = const TextEditingValue(
      text: 'Draft', selection: TextSelection.collapsed(offset: 5),
      composing: TextRange(start: 0, end: 5));
    tester.widget<TextField>(input).onSubmitted!('Draft');
    await tester.pumpAndSettle();
    expect(api.renamed, isEmpty);
    await tester.enterText(input, 'Draft');
    api.renameStatus = 409;
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.renamed, hasLength(1));
    expect(tester.widget<TextField>(input).controller!.text, 'Draft');
    expect(find.textContaining('This folder changed'), findsOneWidget);
    expect(find.textContaining('private diagnostics'), findsNothing);
    api.renameStatus = 500;
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.renamed, hasLength(2), reason: 'No automatic retry');
    expect(input, findsNothing, reason: 'Ambiguous write requires explicit refresh');
    expect(find.textContaining('private diagnostics'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final change in ['stale-source', 'unreadable-sibling', 'validation-rejection']) {
    testWidgets('inline rename fresh snapshot rejects $change without losing draft', (tester) async {
      final (_, api, _) = await mount(tester);
      await beginInline(tester);
      final input = find.byKey(const ValueKey('inline-rename-name'));
      await tester.enterText(input, 'Draft');
      if (change == 'validation-rejection') {
        api.renameStatus = 400;
      } else {
        final index = change == 'stale-source' ? 1 : 0;
        final old = api.entries[index];
        api.entries[index] = RemoteFile(old.id, old.parentId,
            change == 'stale-source' ? old.nameEnc : 'invalid', old.isDir,
            old.size, old.favorite, old.revision + 1, old.currentVersion);
      }
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(api.renamed, hasLength(change == 'validation-rejection' ? 1 : 0));
      expect(tester.widget<TextField>(input).controller!.text, 'Draft');
      expect(find.textContaining('private diagnostics'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('inline rename typing holds no session operation and stale Save rejects restart', (tester) async {
    final (session, api, _) = await mount(tester);
    await beginInline(tester);
    final input = find.byKey(const ValueKey('inline-rename-name'));
    await tester.enterText(input, 'First draft');
    final save = tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed!;
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    await tester.enterText(input, 'Second draft');
    save();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(input).controller!.text, 'Second draft');
    expect(api.renamed, isEmpty);
    var drained = false;
    final drain = session.operations.drain(session.handle).then((_) => drained = true);
    await tester.pump();
    expect(drained, isTrue, reason: 'Typing does not hold a session operation');
    await drain;
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.renamed, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final replaceSession in [false, true]) {
    testWidgets('inline rename invalidates ${replaceSession ? 'session replacement' : 'density presentation'} during preflight', (tester) async {
      final (session, api, page) = await mount(tester);
      await beginInline(tester);
      final input = find.byKey(const ValueKey('inline-rename-name'));
      await tester.enterText(input, 'Draft');
      final gate = Completer<void>();
      api.gate = gate.future;
      await tester.tap(find.text('Save'));
      await tester.pump();
      final replacement = Session(server: session.server, token: session.token,
          handle: session.handle, accountId: session.accountId, email: session.email,
          operations: session.operations);
      addTearDown(replacement.search.close);
      await tester.pumpWidget(MaterialApp(home: FilesPage(
          session: replaceSession ? replacement : session,
          sync: page.sync, operations: page.operations, updates: page.updates,
          themeMode: page.themeMode, onTheme: page.onTheme, onSignOut: page.onSignOut,
          api: api, browserDensity: BrowserDensity.compact)));
      gate.complete();
      await tester.pumpAndSettle();
      expect(input, findsNothing);
      expect(api.renamed, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('inline rename admitted write drains on session close', (tester) async {
    final (session, api, _) = await mount(tester);
    await beginInline(tester);
    await tester.enterText(find.byKey(const ValueKey('inline-rename-name')), 'Draft');
    final gate = Completer<void>();
    api.renameGate = gate.future;
    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(api.renamed, hasLength(1));
    session.search.close();
    var drained = false;
    final drain = session.operations.drain(session.handle).then((_) => drained = true);
    await tester.pump();
    expect(drained, isFalse);
    gate.complete();
    await tester.pumpAndSettle();
    await drain;
    expect(drained, isTrue);
    expect(find.byKey(const ValueKey('inline-rename-name')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('inline rename narrow 200 percent grid fits Save Cancel and error', (tester) async {
    tester.view.physicalSize = const Size(390, 1000);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await mount(tester);
    await beginInline(tester, grid: true, folder: true);
    await tester.enterText(find.byKey(const ValueKey('inline-rename-name')), 'CON');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    for (final label in ['Save', 'Cancel']) {
      final button = find.widgetWithText(TextButton, label);
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
      expect(button.hitTestable(), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  for (final grid in [false, true]) {
    for (final folder in [false, true]) {
      testWidgets('selected Trash palette production ${folder ? 'folder' : 'file'} ${grid ? 'grid' : 'list'}', (tester) async {
        final (_, api, _) = await mount(tester);
        if (grid) await tapLabel(tester, 'Grid');
        await select(tester);
        final source = api.entries[folder ? 0 : 1];
        await tester.tap(find.text(folder ? 'Entry 00000' : 'Entry 00001'));
        await tester.pumpAndSettle();
        final view = tester.widget<BrowserFilesView>(find.byType(BrowserFilesView));
        expect(view.files.singleWhere((f) => f.id == source.id), same(source));
        final reads = api.parents.length;
        for (final confirm in [false, true]) {
          await copyPalette(tester);
          final command = tester.widget<BrowserCommandPalette>(find.byType(BrowserCommandPalette))
              .commands.singleWhere((c) => c.id == 'selection-trash');
          expect(command.binding, 'Delete', reason: 'Confirmation, not immediate deletion');
          expect(command.disabledReason, isNull);
          await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Trash selected');
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('command-selection-trash')));
          await tester.pumpAndSettle();
          expect(find.widgetWithText(AlertDialog, folder ? 'Delete folder?' : 'Delete file?'), findsOneWidget);
          expect(find.textContaining('retention window lasts'), findsOneWidget);
          if (!folder) expect(find.textContaining('cannot be physically deleted'), findsOneWidget);
          expect(api.deleted, isEmpty, reason: 'Opening confirmation never mutates');
          expect(api.parents.length, reads);
          await tester.tap(find.widgetWithText(confirm ? FilledButton : TextButton, confirm ? 'Delete' : 'Cancel'));
          await tester.pumpAndSettle();
          if (!confirm) {
            expect(api.deleted, isEmpty, reason: 'Cancel sends no deletion');
            expect(api.parents.length, reads, reason: 'Cancel sends no preflight');
            expect(api.entries, contains(same(source)));
          }
        }
        expect(api.deleted, [source.id], reason: 'Only the original selected opaque ID is trashed once');
        expect(api.entries, hasLength(2));
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byTooltip('Select items'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final grid in [false, true]) {
    for (final folder in [false, true]) {
      testWidgets('selected Delete confirmed ${folder ? 'folder' : 'file'} ${grid ? 'grid' : 'list'}', (tester) async {
        final (_, api, _) = await mount(tester);
        if (grid) await tapLabel(tester, 'Grid');
        await select(tester);
        final source = api.entries[folder ? 0 : 1];
        final reads = api.parents.length;
        await tester.tap(find.text(folder ? 'Entry 00000' : 'Entry 00001'));
        await tester.pumpAndSettle();
        for (final outcome in ['Cancel', 'barrier', 'Delete']) {
          // Pointer selection restores primary listing focus after dismissal.
          if (outcome != 'Cancel') {
            await tester.tap(find.text(folder ? 'Entry 00000' : 'Entry 00001'));
            await tester.tap(find.text(folder ? 'Entry 00000' : 'Entry 00001'));
            await tester.pumpAndSettle();
          }
          await tester.sendKeyEvent(LogicalKeyboardKey.delete);
          await tester.pumpAndSettle();
          expect(find.widgetWithText(AlertDialog, folder ? 'Delete folder?' : 'Delete file?'), findsOneWidget);
          expect(api.deleted, isEmpty, reason: 'Delete key only opens ordinary confirmation');
          expect(api.parents.length, reads);
          // Modal admission also rejects a second Delete.
          await tester.sendKeyEvent(LogicalKeyboardKey.delete);
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsOneWidget);
          if (outcome == 'barrier') {
            await tester.tapAt(const Offset(5, 5));
          } else {
            await tester.tap(find.widgetWithText(outcome == 'Delete' ? FilledButton : TextButton, outcome));
          }
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
          if (outcome != 'Delete') {
            expect(api.deleted, isEmpty);
            expect(api.entries, contains(same(source)));
          }
        }
        expect(api.deleted, [source.id], reason: 'Exactly the original opaque ID, once');
        expect(api.entries, hasLength(2));
        expect(tester.takeException(), isNull);
      });
    }
  }

  BrowserKeyActivator deleteKey(WidgetTester tester) => tester.widgetList<Shortcuts>(find.byType(Shortcuts))
      .expand((s) => s.shortcuts.entries)
      .singleWhere((e) => e.value is BrowserCommandIntent && (e.value as BrowserCommandIntent).id == 'selection-trash').key as BrowserKeyActivator;

  testWidgets('selected Delete rejects counts modifiers repeat editing IME controls and modal', (tester) async {
    final (_, api, _) = await mount(tester);
    await select(tester);
    for (final count in [0, 2]) {
      if (count == 2) {
        await tester.tap(find.text('Entry 00000'));
        await tester.tap(find.text('Entry 00001'));
        await tester.pumpAndSettle();
      }
      expect(deleteKey(tester).admit(), isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    }
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    expect(deleteKey(tester).admit(), isTrue);
    for (final modifier in [LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.altLeft]) {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.sendKeyUpEvent(modifier);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    }
    final key = deleteKey(tester);
    final action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    expect(key.accepts(const KeyRepeatEvent(physicalKey: PhysicalKeyboardKey.delete,
        logicalKey: LogicalKeyboardKey.delete, timeStamp: Duration.zero), HardwareKeyboard.instance), isFalse);
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(deleteKey(tester).admit(), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection.collapsed(offset: 5), composing: TextRange(start: 0, end: 5));
    expect(deleteKey(tester).admit(), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    final clear = find.widgetWithText(TextButton, 'Clear selection');
    await tester.ensureVisible(clear);
    Focus.of(tester.element(find.descendant(of: clear, matching: find.byType(Text)).first)).requestFocus();
    await tester.pumpAndSettle();
    expect(deleteKey(tester).admit(), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    final checkbox = find.byType(Checkbox).first;
    Focus.of(tester.element(find.descendant(of: checkbox, matching: find.byType(Semantics)).last)).requestFocus();
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus!.context!.findAncestorWidgetOfExactType<Checkbox>(), isNotNull);
    expect(deleteKey(tester).admit(), isFalse);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.byTooltip('New'));
    await tester.pumpAndSettle();
    expect(deleteKey(tester).admit(), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.deleted, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final invalidation in ['refresh', 'filter', 'mode', 'rename', 'closing', 'close', 'dispose']) {
    testWidgets('selected Delete rejects retained activator and action $invalidation', (tester) async {
      final (session, api, _) = await mount(tester);
      await select(tester);
      await tester.tap(find.text('Entry 00001'));
      await tester.pumpAndSettle();
      final key = deleteKey(tester);
      expect(key.admit(), isTrue);
      final action = tester.widgetList<Actions>(find.byType(Actions))
          .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
      Completer<void>? gate;
      Future<void>? refreshing;
      switch (invalidation) {
        case 'refresh':
          gate = Completer<void>();
          api.gate = gate.future;
          refreshing = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
          await tester.pump();
        case 'filter': await tester.enterText(find.byType(TextField), 'Entry');
        case 'mode':
          await tapLabel(tester, 'Exit selection');
          await select(tester);
          await tester.tap(find.text('Entry 00001'));
          await tester.pumpAndSettle();
        case 'rename':
          await tester.sendKeyEvent(LogicalKeyboardKey.f2);
          await tester.pumpAndSettle();
          await tester.enterText(find.byKey(const ValueKey('inline-rename-name')), 'Draft');
          gate = Completer<void>();
          api.renameGate = gate.future;
          await tester.tap(find.text('Save'));
          await tester.pump();
        case 'closing': await session.operations.drain(session.handle);
        case 'close': session.search.close();
        case 'dispose': await tester.pumpWidget(const SizedBox());
      }
      expect(key.admit(), isFalse);
      const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
      if (invalidation != 'dispose' && invalidation != 'mode') {
        await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      }
      await tester.pump();
      expect(find.byType(AlertDialog), findsNothing);
      expect(api.deleted, isEmpty);
      gate?.complete();
      if (refreshing != null) await refreshing;
      await tester.pumpAndSettle();
      expect(key.admit(), isFalse, reason: 'Old activators never revive');
      expect(api.deleted, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('selected Trash rejects empty multiple editing IME and Backspace', (tester) async {
    final (_, api, _) = await mount(tester);
    await select(tester);
    for (final count in [0, 2]) {
      if (count == 2) {
        await tester.tap(find.text('Entry 00000'));
        await tester.tap(find.text('Entry 00001'));
        await tester.pumpAndSettle();
      }
      await copyPalette(tester, help: count == 2);
      final command = tester.widget<BrowserCommandPalette>(find.byType(BrowserCommandPalette))
          .commands.singleWhere((c) => c.id == 'selection-trash');
      expect(command.disabledReason, 'Select exactly one item');
      if (count == 0) {
        await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Trash selected');
        await tester.pumpAndSettle();
      }
      final row = find.byKey(const ValueKey('command-selection-trash'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(row).enabled, isFalse);
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    final keys = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
        .expand((s) => s.shortcuts.entries)
        .where((e) => e.value is BrowserCommandIntent);
    expect(keys.where((e) => (e.value as BrowserCommandIntent).id == 'selection-trash'), hasLength(1));
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    var action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await copyPalette(tester);
    expect(find.byType(BrowserCommandPalette), findsNothing);
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection.collapsed(offset: 5), composing: TextRange(start: 0, end: 5));
    await tester.pumpAndSettle();
    action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await copyPalette(tester);
    expect(find.byType(BrowserCommandPalette), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.deleted, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Trash rejects obsolete navigation and other modal routes', (tester) async {
    final (_, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    final action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    await tester.tap(find.byTooltip('New'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();
    await tapLabel(tester, 'Exit selection');
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Up one folder'));
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.deleted, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Trash narrow enlarged palette and Escape cancellation', (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final (_, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    final reads = api.parents.length;
    await copyPalette(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Trash selected');
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('command-selection-trash'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    expect(row.hitTestable(), findsOneWidget);
    expect(tester.getSize(row).height, greaterThanOrEqualTo(48));
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AlertDialog, 'Delete file?'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.deleted, isEmpty);
    expect(api.parents.length, reads);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Trash rejects retained palette and action after refresh close disposal', (tester) async {
    final (session, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    final action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    await copyPalette(tester);
    final tile = tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-trash')));
    final gate = Completer<void>();
    api.gate = gate.future;
    final refreshing = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await tester.pump();
    tile.onTap!();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    api.fail = true;
    gate.complete();
    await refreshing;
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    api.gate = null;
    api.fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await copyPalette(tester);
    final closedTile = tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-trash')));
    session.search.close();
    await tester.pumpAndSettle();
    closedTile.onTap!();
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    closedTile.onTap!();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.deleted, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Trash retained actions reject filter selection modes and covered routes', (tester) async {
    final (_, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    CallbackAction<BrowserCommandIntent> snapshot() => tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    var action = snapshot();
    await tapLabel(tester, 'Exit selection');
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    action = snapshot();
    await tester.enterText(find.byType(TextField), 'Entry');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    action = snapshot();
    final navigator = Navigator.of(tester.element(find.byType(FilesPage)));
    navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Covered'))));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    navigator.pop();
    await tester.pumpAndSettle();
    await copyPalette(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Trash selected');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('command-selection-trash')));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-trash'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(api.deleted, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final grid in [false, true]) {
    for (final folder in [false, true]) {
      testWidgets('selected Move palette production ${folder ? 'folder' : 'file'} ${grid ? 'grid' : 'list'}', (tester) async {
        final (session, api, _) = await mount(tester);
        if (grid) {
          await tester.tap(find.text('Grid'));
          await tester.pumpAndSettle();
        }
        await select(tester);
        await tester.tap(find.text(folder ? 'Entry 00000' : 'Entry 00001'));
        await tester.pumpAndSettle();
        final source = api.entries[folder ? 0 : 1];
        const destination = '00000000-0000-4000-8000-999999999999';
        api.entries.add(file(destination, dir: true,
            sealed: NativeBridge.instance.sealName(session.handle, destination, 'Destination')));
        await copyPalette(tester);
        final command = tester.widget<BrowserCommandPalette>(find.byType(BrowserCommandPalette))
            .commands.singleWhere((c) => c.id == 'selection-move');
        expect(command.binding, isEmpty, reason: 'Remote Move is not clipboard Cut');
        expect(command.disabledReason, isNull);
        await tester.tap(find.byKey(const ValueKey('command-selection-move')));
        await tester.pumpAndSettle();
        final picker = tester.widget<MoveDialog>(find.byType(MoveDialog));
        expect(picker.source, same(source));
        expect(picker.copy, isFalse);
        expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Move here')).onPressed, isNull,
            reason: 'The current parent is not a new destination');
        await tester.tap(find.text('Destination'));
        await tester.pumpAndSettle();
        expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Move here')).onPressed, isNotNull);
        // Unlike Copy, Move here itself attempts the guarded mutation. Stop before it.
        final reads = api.parents.length;
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(api.parents.length, reads, reason: 'Cancel performs no move preflight');
        expect(find.byType(MoveDialog), findsNothing);
        expect(find.byType(CopyFileDialog), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('selected Move palette availability and Cut editing remain native', (tester) async {
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String;
      if (call.method == 'Clipboard.getData') return {'text': clipboard};
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await mount(tester);
    await select(tester);
    for (final count in [0, 2]) {
      if (count == 2) {
        await tester.tap(find.text('Entry 00000'));
        await tester.tap(find.text('Entry 00001'));
        await tester.pumpAndSettle();
      }
      await copyPalette(tester, help: count == 2);
      final command = tester.widget<BrowserCommandPalette>(find.byType(BrowserCommandPalette))
          .commands.singleWhere((c) => c.id == 'selection-move');
      expect(command.disabledReason, 'Select exactly one item');
      expect(tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-move'))).enabled, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    final keys = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
        .expand((s) => s.shortcuts.entries)
        .where((e) => e.value is BrowserCommandIntent);
    expect(keys.where((e) => (e.value as BrowserCommandIntent).id == 'selection-move'), isEmpty);
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection(baseOffset: 0, extentOffset: 5));
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyX);
    await tester.pumpAndSettle();
    expect(editable.controller.text, isEmpty);
    expect((await tester.runAsync(() => Clipboard.getData(Clipboard.kTextPlain)))?.text, 'Entry');
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection.collapsed(offset: 5), composing: TextRange(start: 0, end: 5));
    await copyPalette(tester);
    await chord(tester, LogicalKeyboardKey.keyX);
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    expect(find.byType(BrowserCommandPalette), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Move rejects retained palette and action after refresh close disposal', (tester) async {
    final (session, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    final action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    await copyPalette(tester);
    final tile = tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-move')));
    final gate = Completer<void>();
    api.gate = gate.future;
    final refreshing = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await tester.pump();
    tile.onTap!();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-move'));
    api.fail = true;
    gate.complete();
    await refreshing;
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    api.gate = null;
    api.fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-move'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    await copyPalette(tester);
    final closedTile = tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-move')));
    session.search.close();
    await tester.pumpAndSettle();
    closedTile.onTap!();
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    closedTile.onTap!();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-move'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Move retained actions reject filter selection modes and covered routes', (tester) async {
    await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    CallbackAction<BrowserCommandIntent> snapshot() => tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    var action = snapshot();
    await tapLabel(tester, 'Exit selection');
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-move'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    action = snapshot();
    await tester.enterText(find.byType(TextField), 'Entry');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-move'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    action = snapshot();
    final navigator = Navigator.of(tester.element(find.byType(FilesPage)));
    navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Covered'))));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-move'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    navigator.pop();
    await tester.pumpAndSettle();
    await copyPalette(tester);
    await tester.tap(find.byKey(const ValueKey('command-selection-move')));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-move'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Move palette supports narrow enlarged text', (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    await copyPalette(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Move selected');
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('command-selection-move'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    expect(tester.getSize(row).height, greaterThanOrEqualTo(48));
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  for (final grid in [false, true]) {
    for (final folder in [false, true]) {
      testWidgets('selected Copy palette production ${folder ? 'folder' : 'file'} ${grid ? 'grid' : 'list'}', (tester) async {
        final (session, api, _) = await mount(tester);
        if (grid) {
          await tester.tap(find.text('Grid'));
          await tester.pumpAndSettle();
        }
        await select(tester);
        await tester.tap(find.text(folder ? 'Entry 00000' : 'Entry 00001'));
        await tester.pumpAndSettle();
        final source = api.entries[folder ? 0 : 1];
        const destination = '00000000-0000-4000-8000-999999999999';
        api.entries.add(file(destination, dir: true,
            sealed: NativeBridge.instance.sealName(session.handle, destination, 'Destination')));
        await copyPalette(tester);
        final command = tester.widget<BrowserCommandPalette>(find.byType(BrowserCommandPalette))
            .commands.singleWhere((c) => c.id == 'selection-copy');
        expect(command.binding, isEmpty, reason: 'Remote copy is not clipboard Copy');
        expect(command.disabledReason, isNull);
        await tester.tap(find.byKey(const ValueKey('command-selection-copy')));
        await tester.pumpAndSettle();
        final picker = tester.widget<MoveDialog>(find.byType(MoveDialog));
        expect(picker.source, same(source));
        expect(picker.copy, isTrue);
        expect(find.byType(CopyFileDialog), findsNothing);
        await tester.tap(find.text('Destination'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Copy here'));
        await tester.pumpAndSettle();
        expect(tester.widget<CopyFileDialog>(find.byType(CopyFileDialog)).isDir, folder);
        // Destination acceptance still requires a separate explicit Copy attempt.
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(find.byType(CopyFileDialog), findsNothing);
        expect(find.textContaining('not confirmed'), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('selected Copy palette availability and clipboard editing remain native', (tester) async {
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String;
      if (call.method == 'Clipboard.getData') return {'text': clipboard};
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await mount(tester);
    await select(tester);
    for (final count in [0, 2]) {
      if (count == 2) {
        await tester.tap(find.text('Entry 00000'));
        await tester.tap(find.text('Entry 00001'));
        await tester.pumpAndSettle();
      }
      await copyPalette(tester, help: count == 2);
      final command = tester.widget<BrowserCommandPalette>(find.byType(BrowserCommandPalette))
          .commands.singleWhere((c) => c.id == 'selection-copy');
      expect(command.disabledReason, 'Select exactly one item');
      expect(tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-copy'))).enabled, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    // No browser activator may consume either platform's native Copy chord.
    final keys = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
        .expand((s) => s.shortcuts.entries)
        .where((e) => e.value is BrowserCommandIntent);
    expect(keys.where((e) => (e.value as BrowserCommandIntent).id == 'selection-copy'), isEmpty);
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection(baseOffset: 0, extentOffset: 5));
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyC);
    await tester.pumpAndSettle();
    expect((await tester.runAsync(() => Clipboard.getData(Clipboard.kTextPlain)))?.text, 'Entry');
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection.collapsed(offset: 5), composing: TextRange(start: 0, end: 5));
    await chord(tester, LogicalKeyboardKey.keyC);
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    expect(find.byType(BrowserCommandPalette), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Copy rejects retained palette and action after refresh close disposal', (tester) async {
    final (session, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    final action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    await copyPalette(tester);
    final tile = tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-copy')));
    final gate = Completer<void>();
    api.gate = gate.future;
    final refreshing = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await tester.pump();
    tile.onTap!();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-copy'));
    api.fail = true;
    gate.complete();
    await refreshing;
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    api.gate = null;
    api.fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-copy'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    await copyPalette(tester);
    final closedTile = tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-copy')));
    session.search.close();
    await tester.pumpAndSettle();
    closedTile.onTap!();
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    closedTile.onTap!();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-copy'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Copy retained actions reject filter selection modes and covered routes', (tester) async {
    await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    CallbackAction<BrowserCommandIntent> snapshot() => tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    var action = snapshot();
    await tapLabel(tester, 'Exit selection');
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-copy'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    action = snapshot();
    await tester.enterText(find.byType(TextField), 'Entry');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-copy'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    action = snapshot();
    final navigator = Navigator.of(tester.element(find.byType(FilesPage)));
    navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Covered'))));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-copy'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsNothing);
    navigator.pop();
    await tester.pumpAndSettle();
    await copyPalette(tester);
    await tester.tap(find.byKey(const ValueKey('command-selection-copy')));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-copy'));
    await tester.pumpAndSettle();
    expect(find.byType(MoveDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  for (final grid in [false, true]) {
    for (final palette in [false, true]) {
      for (final folder in [false, true]) {
        testWidgets('selected Rename ${palette ? 'palette' : 'F2'} production ${folder ? 'folder' : 'file'} ${grid ? 'grid' : 'list'}', (tester) async {
          final (_, api, _) = await mount(tester);
          if (grid) {
            await tester.tap(find.text('Grid'));
            await tester.pumpAndSettle();
          }
          await select(tester);
          final label = folder ? 'Entry 00000' : 'Entry 00001';
          await tester.tap(find.text(label));
          await tester.pumpAndSettle();
          final calls = api.parents.length;
          if (palette) {
            await chord(tester, LogicalKeyboardKey.keyK);
            await tester.pumpAndSettle();
            await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Rename selected');
            await tester.pumpAndSettle();
            // Explicit pointer dispatch, not an F2 hidden behind the palette.
            await tester.tap(find.byKey(const ValueKey('command-selection-rename')));
          } else {
            await tester.sendKeyEvent(LogicalKeyboardKey.f2);
          }
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('inline-rename-name')), findsOneWidget);
          expect(find.byType(AlertDialog), findsNothing);
          expect(tester.widget<TextField>(find.byKey(const ValueKey('inline-rename-name'))).controller!.text, label);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.f2);
          await tester.sendKeyRepeatEvent(LogicalKeyboardKey.f2);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.f2);
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('inline-rename-name')), findsOneWidget);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(api.parents.length, calls, reason: 'Admission and cancellation perform no preflight or write');
          expect(tester.takeException(), isNull);
        });
      }
    }
  }

  testWidgets('selected Rename excludes empty multiple editing IME toolbar modal and covered routes', (tester) async {
    await mount(tester);
    await select(tester);
    for (final count in [0, 2]) {
      if (count == 2) {
        await tester.tap(find.text('Entry 00000'));
        await tester.tap(find.text('Entry 00001'));
        await tester.pumpAndSettle();
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.f2);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      await chord(tester, LogicalKeyboardKey.keyK);
      await tester.pumpAndSettle();
      final command = tester.widget<BrowserCommandPalette>(find.byType(BrowserCommandPalette))
          .commands.singleWhere((c) => c.id == 'selection-rename');
      expect(command.disabledReason, 'Select exactly one item');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextField));
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection.collapsed(offset: 5), composing: TextRange(start: 0, end: 5));
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    final clear = find.widgetWithText(TextButton, 'Clear selection');
    await tester.ensureVisible(clear);
    Focus.of(tester.element(find.descendant(of: clear, matching: find.byType(Text)).first)).requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.byTooltip('New'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(FilesPage));
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Covered'))));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Rename rejects stale generation palette loading error filter mode close disposal', (tester) async {
    final (session, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    late CallbackAction<BrowserCommandIntent> action;
    late BrowserKeyActivator key;
    void snapshot() {
      action = tester.widgetList<Actions>(find.byType(Actions))
          .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
      key = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
          .expand((s) => s.shortcuts.entries)
          .singleWhere((e) => e.value is BrowserCommandIntent && (e.value as BrowserCommandIntent).id == 'selection-rename').key as BrowserKeyActivator;
      expect(key.admit(), isTrue);
    }
    void stale() {
      expect(key.admit(), isFalse);
      const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-rename'));
    }
    snapshot();
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    final tile = tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-rename')));
    final gate = Completer<void>();
    api.gate = gate.future;
    final refreshing = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await tester.pump();
    stale();
    tile.onTap!();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    api.fail = true;
    gate.complete();
    await refreshing;
    await tester.pumpAndSettle();
    stale();
    api.gate = null;
    api.fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    stale();
    snapshot();
    await tester.enterText(find.byType(TextField), 'Entry');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    stale();
    snapshot();
    await tapLabel(tester, 'Exit selection');
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    stale();
    snapshot();
    session.search.close();
    await tester.pumpAndSettle();
    stale();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    stale();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final palette in [false, true]) {
    for (final folder in [false, true]) {
      testWidgets('selected Open ${palette ? 'palette' : 'Enter'} uses production ${folder ? 'folder' : 'file'} adapter', (tester) async {
        final (_, api, _) = await mount(tester);
        await select(tester);
        final index = folder ? 0 : 1;
        await tester.tap(find.text('Entry 0000$index'));
        await tester.pumpAndSettle();
        if (palette) {
          await chord(tester, LogicalKeyboardKey.keyK);
          await tester.pumpAndSettle();
          await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Open selected');
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        if (folder) {
          // Navigation refresh and existing local-availability inspection both
          // list the opened folder; neither is a second command admission.
          expect(api.parents.where((p) => p != null), [api.entries.first.id, api.entries.first.id]);
          expect(find.byTooltip('Up one folder'), findsOneWidget);
          expect(find.byType(ItemActionsSheet), findsNothing);
        } else {
          final sheet = tester.widget<ItemActionsSheet>(find.byType(ItemActionsSheet));
          expect(sheet.title, 'Entry 00001');
          expect(sheet.specs.map((s) => s.kind), contains(ItemActionKind.preview));
          expect(api.parents.where((p) => p != null), isEmpty);
          // A held Enter must not admit a second menu; dismiss restores listing focus.
          await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          expect(find.byType(ItemActionsSheet), findsOneWidget);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(find.text('0 selected'), findsOneWidget);
        }
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('selected Open disables empty/multiple and excludes editing IME toolbar modal', (tester) async {
    final (_, api, _) = await mount(tester);
    await select(tester);
    for (final count in [0, 2]) {
      if (count == 2) {
        await tester.tap(find.text('Entry 00000'));
        await tester.tap(find.text('Entry 00001'));
        await tester.pumpAndSettle();
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(ItemActionsSheet), findsNothing);
      await chord(tester, LogicalKeyboardKey.keyK);
      await tester.pumpAndSettle();
      final command = tester.widget<BrowserCommandPalette>(find.byType(BrowserCommandPalette))
          .commands.singleWhere((c) => c.id == 'selection-open');
      expect(command.disabledReason, 'Select exactly one item');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextField));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection.collapsed(offset: 5), composing: TextRange(start: 0, end: 5));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(ItemActionsSheet), findsNothing);
    // A focused listing toolbar button must retain its own Enter activation.
    final clear = find.widgetWithText(TextButton, 'Clear selection');
    await tester.ensureVisible(clear);
    Focus.of(tester.element(find.descendant(of: clear, matching: find.byType(Text)).first)).requestFocus();
    await tester.pumpAndSettle();
    final openKeys = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
        .expand((s) => s.shortcuts.entries)
        .where((e) => e.value is BrowserCommandIntent && (e.value as BrowserCommandIntent).id == 'selection-open');
    expect(openKeys, hasLength(1));
    expect((openKeys.single.key as BrowserKeyActivator).admit(), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(ItemActionsSheet), findsNothing);
    await tester.tap(find.byTooltip('New'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(ItemActionsSheet), findsNothing);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.slash);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('command-selection-open')), findsOneWidget);
    expect(find.textContaining('Enter with focus on the listing itself'), findsOneWidget);
    expect(find.textContaining('direct item open'), findsNothing);
    expect(api.parents.where((p) => p != null), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected Open rejects retained dispatch and stale palette through loading error filter mode close disposal', (tester) async {
    final (session, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    var action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    var keys = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
        .expand((s) => s.shortcuts.entries)
        .where((e) => e.value is BrowserCommandIntent && (e.value as BrowserCommandIntent).id == 'selection-open').toList();
    expect(keys, hasLength(1));
    void snapshot() {
      action = tester.widgetList<Actions>(find.byType(Actions))
          .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
      keys = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
          .expand((s) => s.shortcuts.entries)
          .where((e) => e.value is BrowserCommandIntent && (e.value as BrowserCommandIntent).id == 'selection-open').toList();
      expect((keys.single.key as BrowserKeyActivator).admit(), isTrue);
    }
    void stale() {
      expect((keys.single.key as BrowserKeyActivator).admit(), isFalse);
      const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-open'));
    }
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    final commandTile = tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-open')));
    final gate = Completer<void>();
    api.gate = gate.future;
    final refreshing = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await tester.pump();
    stale();
    commandTile.onTap!();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    api.fail = true;
    gate.complete();
    await refreshing;
    await tester.pumpAndSettle();
    stale();
    api.gate = null;
    api.fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    stale(); // Same original transport object must not revive an old action.
    snapshot(); // Independently exercise the filter generation, not just refresh.
    await tester.enterText(find.byType(TextField), 'Entry');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    stale();
    snapshot(); // Independently exercise exiting and re-entering selection mode.
    await tapLabel(tester, 'Exit selection');
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    stale();
    snapshot(); // Current commands must also reject session close.
    session.search.close();
    await tester.pumpAndSettle();
    stale();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    stale();
    await tester.pumpAndSettle();
    expect(api.parents.where((p) => p != null), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('item context keyboard and palette reuse real actions and restore listing focus', (tester) async {
    final (_, api, _) = await mount(tester);
    final calls = api.parents.length;
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    await contextKey(tester);
    final folder = tester.widget<ItemActionsSheet>(find.byType(ItemActionsSheet));
    final sheetContext = tester.element(find.byType(ItemActionsSheet));
    final route = ModalRoute.of(sheetContext)! as ModalBottomSheetRoute<void>;
    final localizations = MaterialLocalizations.of(sheetContext);
    expect(route.barrierLabel, localizations.scrimLabel);
    expect(route.barrierOnTapHint, localizations.scrimOnTapHint(localizations.bottomSheetLabel));
    expect(folder.title, 'Entry 00000');
    expect(folder.specs.map((s) => s.kind), contains(ItemActionKind.open));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    // Escape after dismissal proves focus was returned to the listing.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Item actions');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final sheet = tester.widget<ItemActionsSheet>(find.byType(ItemActionsSheet));
    expect(sheet.title, 'Entry 00001');
    expect(sheet.specs.map((s) => s.kind), contains(ItemActionKind.preview));
    expect(sheet.specs.map((s) => s.kind), isNot(contains(ItemActionKind.open)));
    // Explicit choice still enters the existing guarded rename dialog, not inline mutation.
    await tapLabel(tester, 'Rename file');
    expect(find.widgetWithText(AlertDialog, 'Rename file'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(api.parents.length, calls, reason: 'Opening/dismissing menus and cancelling rename performs no listing or write');
    expect(tester.takeException(), isNull);
  });

  testWidgets('item context rejects empty/multiple selection, editing, IME, non-listing focus and modal', (tester) async {
    await mount(tester);
    await select(tester);
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsNothing);
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Item actions');
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-actions'))).enabled, isFalse);
    expect(find.textContaining('Select exactly one item'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00001'));
    await tester.tap(find.text('Entry 00002'));
    await tester.pumpAndSettle();
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsNothing);
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'Item actions');
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-actions'))).enabled, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00002'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextField));
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsNothing);
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection.collapsed(offset: 5), composing: TextRange(start: 0, end: 5));
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsNothing);
    Focus.of(tester.element(find.byTooltip('Refresh'))).requestFocus();
    await tester.pumpAndSettle();
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsNothing);
    await tester.tap(find.text('Entry 00001'));
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('New'));
    await tester.pumpAndSettle();
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsNothing);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.slash);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('command-selection-actions')), findsOneWidget);
    expect(find.text('Shift+F10'), findsOneWidget);
  });

  testWidgets('item context retained actions and sheet choices reject refresh/error/close/disposal', (tester) async {
    final (session, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    final action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    await contextKey(tester);
    final sheet = tester.widget<ItemActionsSheet>(find.byType(ItemActionsSheet));
    final gate = Completer<void>();
    api.gate = gate.future;
    final refreshing = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await tester.pump();
    sheet.onSelected(ItemActionKind.open);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-actions'));
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsNothing);
    api.fail = true;
    gate.complete();
    await refreshing;
    await tester.pumpAndSettle();
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsNothing);
    api.gate = null;
    api.fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    sheet.onSelected(ItemActionKind.open);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-actions'));
    await tester.pumpAndSettle();
    expect(find.byType(ItemActionsSheet), findsNothing, reason: 'Reused models do not revive old listing actions');
    await contextKey(tester);
    final closingSheet = tester.widget<ItemActionsSheet>(find.byType(ItemActionsSheet));
    session.search.close();
    await tester.pumpAndSettle();
    closingSheet.onSelected(ItemActionKind.open);
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsNothing);
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    closingSheet.onSelected(ItemActionKind.open);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-actions'));
    await tester.pumpAndSettle();
    expect(api.parents.where((p) => p != null), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('item context removes open menu on page replacement and rejects retained choices', (tester) async {
    final (_, api, _) = await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    await contextKey(tester);
    final sheet = tester.widget<ItemActionsSheet>(find.byType(ItemActionsSheet));
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await tester.pumpAndSettle();
    expect(find.byType(ItemActionsSheet), findsNothing);
    sheet.onSelected(ItemActionKind.open);
    await tester.pumpAndSettle();
    expect(api.parents.where((p) => p != null), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('item context rejects obsolete filter/mode/navigation and palette callbacks', (tester) async {
    await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    final action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    final keys = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
        .expand((s) => s.shortcuts.entries)
        .where((e) => e.value is BrowserCommandIntent && (e.value as BrowserCommandIntent).id == 'selection-actions').toList();
    expect(keys, hasLength(1));
    await tester.enterText(find.byType(TextField), 'Entry');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    expect(keys.every((e) => !(e.key as BrowserKeyActivator).admit()), isTrue);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-actions'));
    await tester.pumpAndSettle();
    expect(find.byType(ItemActionsSheet), findsNothing);
    await tapLabel(tester, 'Exit selection');
    await select(tester);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-actions'));
    await tester.pumpAndSettle();
    expect(find.byType(ItemActionsSheet), findsNothing);
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    final palette = tester.widget<BrowserCommandPalette>(find.byType(BrowserCommandPalette));
    expect(palette.commands.singleWhere((c) => c.id == 'selection-actions').disabledReason, isNull);
    final refresh = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await tester.pumpAndSettle();
    await refresh;
    expect(find.byType(BrowserCommandPalette), findsNothing);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-actions'));
    await tester.pumpAndSettle();
    expect(find.byType(ItemActionsSheet), findsNothing);
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-actions'));
    await tester.pumpAndSettle();
    expect(find.byType(ItemActionsSheet), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('item context grid menu scrolls at narrow enlarged text and dismisses without writes', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final (_, api, _) = await mount(tester);
    await tapLabel(tester, 'Grid');
    await tester.enterText(find.byType(TextField), '00001');
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    await contextKey(tester);
    expect(find.byType(ItemActionsSheet), findsOneWidget);
    final delete = find.widgetWithText(ListTile, 'Delete file');
    await tester.ensureVisible(delete);
    await tester.pumpAndSettle();
    expect(delete.hitTestable(), findsOneWidget);
    expect(tester.getSize(delete).height, greaterThanOrEqualTo(48));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    expect(api.parents.where((p) => p != null), isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final meta in [false, true]) {
    testWidgets('listing shortcuts select filtered items, details and clear (${meta ? 'Cmd' : 'Ctrl'})', (tester) async {
      final (_, api, _) = await mount(tester, count: 100);
      final calls = api.parents.length;
      await select(tester);
      await chord(tester, LogicalKeyboardKey.keyA, meta: meta);
      await tester.pumpAndSettle();
      expect(find.text('100 selected'), findsOneWidget);
      expect(find.byType(BrowserFileTile).evaluate().length, lessThan(80));
      await chord(tester, LogicalKeyboardKey.enter, alt: true);
      await tester.pumpAndSettle();
      expect(find.byType(BrowserFileDetails), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '00001');
      await tester.pumpAndSettle();
      // Pointer entry into the listing transfers focus out of text editing.
      await tester.tap(find.text('Entry 00001'));
      await tester.pumpAndSettle();
      await chord(tester, LogicalKeyboardKey.keyA, meta: meta);
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      await chord(tester, LogicalKeyboardKey.enter, alt: true);
      await tester.pumpAndSettle();
      expect(tester.widget<BrowserFileDetails>(find.byType(BrowserFileDetails)).file,
          same(api.entries[1]));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BrowserFileDetails), findsNothing);
      expect(find.text('1 selected'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
      expect(api.parents.length, calls, reason: 'No item open/list/download/write');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('listing select-all enters mode and ignores repeats; palette shares safe commands', (tester) async {
    final (_, api, _) = await mount(tester);
    await tester.tap(find.text('Grid'));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    expect(find.text('3 selected'), findsOneWidget);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    expect(find.text('2 selected'), findsOneWidget);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    expect(find.text('2 selected'), findsOneWidget);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'selection details');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<BrowserFileDetails>(find.byType(BrowserFileDetails)).file,
        same(api.entries[1]));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'select all visible');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('3 selected'), findsOneWidget);
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'selection details');
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(find.byKey(const ValueKey('command-selection-details'))).enabled, isFalse);
    expect(find.textContaining('Select exactly one item'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Search commands'), 'clear selection');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
  });

  testWidgets('docked keyboard Details closes before Escape clears selection and navigation invalidates actions', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    final oldAction = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    await chord(tester, LogicalKeyboardKey.enter, alt: true);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('browser-details-pane')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(BrowserFileDetails), findsNothing);
    expect(find.text('1 selected'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    await tapLabel(tester, 'Exit selection');
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(oldAction, const BrowserCommandIntent('select-all'));
    const ActionDispatcher().invokeAction(oldAction, const BrowserCommandIntent('selection-details'));
    await tester.pumpAndSettle();
    expect(find.byType(BrowserFileDetails), findsNothing);
    expect(find.textContaining(' selected'), findsNothing);
  });

  testWidgets('Clear filter invalidates retained listing keys and actions', (tester) async {
    await mount(tester);
    await select(tester);
    await tester.enterText(find.byType(TextField), 'no matching entry');
    await tester.pumpAndSettle();
    final action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    final keys = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
        .expand((s) => s.shortcuts.entries)
        .where((e) => e.value is BrowserCommandIntent && (e.value as BrowserCommandIntent).id == 'select-all')
        .toList();
    await tester.tap(find.text('Clear filter'));
    await tester.pumpAndSettle();
    expect(keys.every((e) => !(e.key as BrowserKeyActivator).admit()), isTrue);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('select-all'));
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    await chord(tester, LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    expect(find.text('3 selected'), findsOneWidget);
  });

  testWidgets('listing shortcuts reject editing, composition and non-listing focus', (tester) async {
    await mount(tester);
    await select(tester);
    await tester.enterText(find.byType(TextField), 'Entry');
    await chord(tester, LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    expect(editable.controller.selection, const TextSelection(baseOffset: 0, extentOffset: 5));
    editable.controller.value = const TextEditingValue(text: 'Entry',
        selection: TextSelection.collapsed(offset: 5), composing: TextRange(start: 0, end: 5));
    await chord(tester, LogicalKeyboardKey.enter, alt: true);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    expect(find.byType(BrowserFileDetails), findsNothing);
    editable.controller.clear();
    await tester.pumpAndSettle();
    // App bar focus must not admit item selection even outside editing.
    final refresh = tester.element(find.byTooltip('Refresh'));
    Focus.of(refresh).requestFocus();
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
  });

  testWidgets('listing shortcut callbacks reject stale filter/mode/refresh and modal/loading/error/close/disposal', (tester) async {
    final (session, api, _) = await mount(tester);
    await select(tester);
    final action = tester.widgetList<Actions>(find.byType(Actions))
        .map((a) => a.actions[BrowserCommandIntent]).whereType<CallbackAction<BrowserCommandIntent>>().single;
    final staleKeys = tester.widgetList<Shortcuts>(find.byType(Shortcuts))
        .expand((s) => s.shortcuts.entries)
        .where((e) => e.value is BrowserCommandIntent && (e.value as BrowserCommandIntent).id == 'select-all')
        .toList();
    expect(staleKeys, isNotEmpty);
    await tester.enterText(find.byType(TextField), 'Entry');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    expect(staleKeys.every((e) => !(e.key as BrowserKeyActivator).admit()), isTrue);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('select-all'));
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('selection-details'));
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget, reason: 'Old filter action is rejected');
    expect(find.byType(BrowserFileDetails), findsNothing);
    await tapLabel(tester, 'Exit selection');
    await select(tester);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('select-all'));
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget, reason: 'Old mode action is rejected');
    await tester.tap(find.byTooltip('New'));
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyA);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('select-all'));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    final gate = Completer<void>();
    api.gate = gate.future;
    final refreshing = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await tester.pump();
    await chord(tester, LogicalKeyboardKey.keyA);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('select-all'));
    api.fail = true;
    gate.complete();
    await refreshing;
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.keyA);
    expect(find.textContaining(' selected'), findsNothing);
    api.fail = false;
    api.gate = null;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await select(tester);
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('select-all'));
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget, reason: 'Same reused models do not revive old actions');
    await chord(tester, LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    expect(find.text('3 selected'), findsOneWidget);
    session.search.close();
    await tester.pumpAndSettle();
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('select-all'));
    await chord(tester, LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    expect(find.textContaining(' selected'), findsNothing);
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    const ActionDispatcher().invokeAction(action, const BrowserCommandIntent('select-all'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  for (final mode in BrowserView.values) {
    testWidgets('production ${mode.name} selection is read-only, exact and filtered', (tester) async {
      final (_, api, _) = await mount(tester);
      if (mode == BrowserView.grid) {
        await tester.tap(find.text('Grid'));
        await tester.pumpAndSettle();
      }
      final calls = api.parents.length;
      await select(tester);
      expect(find.byTooltip('More actions for Entry 00000'), findsNothing);
      await tester.tap(find.text('Entry 00000'));
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      expect(api.parents.length, calls, reason: 'Selection must not navigate');
      final view = tester.widget<BrowserFilesView>(find.byType(BrowserFilesView));
      expect(identical(view.files.first, api.entries.first), isTrue);
      await tapLabel(tester, 'Selection details');
      await tester.pumpAndSettle();
      expect(find.byType(BrowserFileDetails), findsOneWidget);
      expect(tester.widget<BrowserFileDetails>(find.byType(BrowserFileDetails)).file,
          same(api.entries.first));
      await tester.tap(find.text('Close details'));
      await tester.pumpAndSettle();
      await tapLabel(tester, 'Select all visible');
      await tester.pumpAndSettle();
      expect(find.text('3 selected'), findsOneWidget);
      expect(find.text('Selection details'), findsNothing);
      await tester.tap(find.text(mode == BrowserView.list ? 'Grid' : 'List'));
      await tester.pumpAndSettle();
      expect(find.text('3 selected'), findsOneWidget);
      await tester.tap(find.text('Ascending'));
      await tester.pumpAndSettle();
      expect(find.text('3 selected'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '00001');
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget,
          reason: 'Filter changes cannot retain hidden selections');
      await tapLabel(tester, 'Select all visible');
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      await tapLabel(tester, 'Selection details');
      await tester.pumpAndSettle();
      expect(tester.widget<BrowserFileDetails>(find.byType(BrowserFileDetails)).file,
          same(api.entries[1]));
      await tester.tap(find.text('Close details'));
      await tester.pumpAndSettle();
      await tapLabel(tester, 'Clear selection');
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
      await tapLabel(tester, 'Exit selection');
      await tester.pumpAndSettle();
      expect(find.byType(Checkbox), findsNothing);
      expect(api.parents.length, calls);
      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Entry 00000'));
      await tester.pumpAndSettle();
      expect(api.parents, contains(api.entries.first.id),
          reason: 'Ordinary open survives exit');
    });
  }

  testWidgets('refresh/error/navigation/close/dispose reject retained selection callbacks', (tester) async {
    final (session, api, page) = await mount(tester);
    await select(tester);
    await tester.tap(find.byTooltip('Account'));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await tester.pumpAndSettle();
    expect(find.textContaining(' selected'), findsNothing);
    await select(tester);
    final oldTile = tester.widget<ListTile>(find.ancestor(
        of: find.text('Entry 00000'), matching: find.byType(ListTile)));
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    final gate = Completer<void>();
    api.gate = gate.future;
    final refreshing = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
    await tester.pump();
    oldTile.onTap!();
    api.fail = true;
    gate.complete();
    await refreshing;
    await tester.pumpAndSettle();
    expect(find.textContaining(' selected'), findsNothing);
    api.fail = false;
    api.gate = null;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await select(tester);
    oldTile.onTap!();
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    await tapLabel(tester, 'Exit selection');
    await tester.pumpAndSettle();
    await select(tester);
    oldTile.onTap!();
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    await tapLabel(tester, 'Exit selection');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 00000'));
    await tester.pumpAndSettle();
    expect(find.textContaining(' selected'), findsNothing);
    await tester.tap(find.byTooltip('Up one folder'));
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    final disposedTile = tester.widget<ListTile>(find.ancestor(
        of: find.text('Entry 00001'), matching: find.byType(ListTile)));
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    disposedTile.onTap!();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(MaterialApp(home: page));
    await tester.pumpAndSettle();
    await select(tester);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    session.search.close();
    await tester.pumpAndSettle();
    oldTile.onTap!();
    await tester.pumpAndSettle();
    expect(find.textContaining(' selected'), findsNothing);
    expect(find.byType(Checkbox), findsNothing);
  });

  testWidgets('system Back dismisses docked details before selection', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await mount(tester);
    await select(tester);
    await tester.tap(find.text('Entry 00001'));
    await tester.pumpAndSettle();
    await tapLabel(tester, 'Selection details');
    expect(find.byKey(const ValueKey('browser-details-pane')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(BrowserFileDetails), findsNothing);
    expect(find.text('1 selected'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNothing);
    expect(find.byTooltip('Select items'), findsOneWidget);
  });

  testWidgets('10k production selection keeps list/grid construction bounded', (tester) async {
    final (_, api, _) = await mount(tester, count: 10000);
    final calls = api.parents.length;
    await select(tester);
    for (final mode in BrowserView.values) {
      if (mode == BrowserView.grid) {
        await tester.tap(find.text('Grid'));
        await tester.pumpAndSettle();
      }
      await tapLabel(tester, 'Select all visible');
      await tester.pumpAndSettle();
      expect(find.text('10000 selected'), findsOneWidget);
      expect(find.byType(BrowserFileTile).evaluate().length, lessThan(80));
      expect(tester.widgetList<Checkbox>(find.byType(Checkbox)).every((c) => c.value!), isTrue);
      await tester.drag(find.byType(BrowserFilesView), const Offset(0, -700));
      await tester.pumpAndSettle();
      expect(find.byType(BrowserFileTile).evaluate().length, lessThan(80));
      expect(tester.widgetList<Checkbox>(find.byType(Checkbox)).every((c) => c.value!), isTrue);
      await tester.tap(find.byType(Checkbox).hitTestable().first);
      await tester.pumpAndSettle();
      expect(find.text('9999 selected'), findsOneWidget);
      await tapLabel(tester, 'Clear selection');
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
    }
    expect(api.parents.length, calls);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selection controls support narrow 200% text and preserve editing select-all', (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await mount(tester);
    await select(tester);
    for (final label in ['Select all visible', 'Clear selection', 'Exit selection']) {
      final button = find.widgetWithText(TextButton, label);
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      expect(tester.getSize(button).shortestSide, greaterThanOrEqualTo(48));
    }
    await tester.enterText(find.byType(TextField), 'Entry');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.selection,
        const TextSelection(baseOffset: 0, extentOffset: 5));
    await tester.tap(find.text('Grid'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox).hitTestable().first);
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    expect(tester.getSize(find.byType(Checkbox).first).shortestSide,
        greaterThanOrEqualTo(48));
    await chord(tester, LogicalKeyboardKey.enter, alt: true);
    await tester.pumpAndSettle();
    expect(find.byType(BrowserFileDetails), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    await chord(tester, LogicalKeyboardKey.keyA, meta: true);
    await tester.pumpAndSettle();
    expect(find.text('3 selected'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('0 selected'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
