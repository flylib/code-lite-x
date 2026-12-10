import 'dart:io';

import 'package:code_lite_ui/app.dart' show renameSymbolInEditor;
import 'package:code_lite_ui/core/client/api_client.dart';
import 'package:code_lite_ui/core/keymap/keymap.dart';
import 'package:code_lite_ui/core/theme/intellij_theme.dart';
import 'package:code_lite_ui/features/editor/code_editor_controller.dart';
import 'package:code_lite_ui/features/editor/editor_session_manager.dart';
import 'package:code_lite_ui/features/editor/editor_view_widget.dart';
import 'package:code_lite_ui/features/editor/rename_symbol_dialog.dart';
import 'package:code_lite_ui/features/editor/workspace_edit.dart';
import 'package:code_lite_ui/features/notifications/notifications.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('RenameSymbolDialog', () {
    testWidgets('全选旧名、空/含空白标红不关闭、服务端报错标红不关闭、合法提交关闭', (tester) async {
      String? result;
      String? failWith;

      await tester.pumpWidget(MaterialApp(
        theme: IntelliJTheme.darkTheme,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showRenameSymbolDialog(
                  context,
                  currentName: 'oldName',
                  onRename: (name) async => failWith,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text("重命名 'oldName' 为:"), findsOneWidget);
      final field = tester.widget<TextField>(find.byKey(const ValueKey('rename-symbol-field')));
      expect(field.controller!.selection, const TextSelection(baseOffset: 0, extentOffset: 7));

      // 空名称：标红、不关闭
      await tester.enterText(find.byKey(const ValueKey('rename-symbol-field')), '   ');
      await tester.tap(find.byKey(const ValueKey('rename-symbol-confirm')));
      await tester.pump();
      expect(find.byKey(const ValueKey('rename-symbol-error')), findsOneWidget);
      expect(find.byType(RenameSymbolDialog), findsOneWidget);

      // 含空格：标红、不关闭
      await tester.enterText(find.byKey(const ValueKey('rename-symbol-field')), 'bad name');
      await tester.tap(find.byKey(const ValueKey('rename-symbol-confirm')));
      await tester.pump();
      expect(find.byKey(const ValueKey('rename-symbol-error')), findsOneWidget);

      // 服务端返回错误：标红、不关闭
      failWith = '冲突的名称';
      await tester.enterText(find.byKey(const ValueKey('rename-symbol-field')), 'newName');
      await tester.tap(find.byKey(const ValueKey('rename-symbol-confirm')));
      await tester.pump();
      expect(find.text('冲突的名称'), findsOneWidget);
      expect(find.byType(RenameSymbolDialog), findsOneWidget);

      // 成功后关闭并返回新名字
      failWith = null;
      await tester.tap(find.byKey(const ValueKey('rename-symbol-confirm')));
      await tester.pumpAndSettle();
      expect(find.byType(RenameSymbolDialog), findsNothing);
      expect(result, 'newName');
    });
  });

  group('EditorViewWidget ⇧F6 重命名符号', () {
    testWidgets('编辑器聚焦时按 ⇧F6 触发 onRenameSymbol', (tester) async {
      final controller = CodeEditorController(initialText: 'int counter = 1;\n');
      addTearDown(controller.dispose);
      String? calledPath;

      await tester.pumpWidget(MaterialApp(
        theme: IntelliJTheme.darkTheme,
        home: Scaffold(
          body: EditorViewWidget(
            openTabs: const ['Main.java'],
            activeFile: 'Main.java',
            codeContent: controller.text,
            controller: controller,
            keymap: KeymapStore(mac: true),
            onSelectTab: (_) {},
            onCloseTab: (_) {},
            onRenameSymbol: (path, _) async => calledPath = path,
          ),
        ),
      ));

      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('counter'));
      await tester.tapAt(tester.getTopLeft(codeText.first) + const Offset(10, 8));
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f6);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump(const Duration(milliseconds: 500));

      expect(calledPath, 'Main.java');
    });

    testWidgets('无语言服务器时提示「需要语言服务器」，不做纯文本替换', (tester) async {
      final root = Directory.systemTemp.createTempSync('rename_no_lsp_');
      final client = ApiClient(initialRoot: root.path);
      final sessions = EditorSessionManager(client: client)..autosave = false;
      final applier = WorkspaceEditApplier(client: client, sessions: sessions, rootPath: () => root.path);
      final notices = NotificationCenter();
      final controller = CodeEditorController(initialText: 'int foo = 1;\n');
      addTearDown(() async {
        controller.dispose();
        notices.dispose();
        sessions.dispose();
        await tester.runAsync(() async {
          await client.dispose();
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
      });

      await tester.pumpWidget(NotificationScope(
        center: notices,
        child: MaterialApp(
          theme: IntelliJTheme.darkTheme,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => renameSymbolInEditor(
                  context,
                  client: client,
                  sessions: sessions,
                  workspaceEdit: applier,
                  path: 'notes.txt',
                  controller: controller,
                ),
                child: const Text('rename'),
              ),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('rename'));
      await tester.pump();

      expect(notices.all.any((n) => n.text.contains('需要语言服务器')), isTrue);
      expect(controller.text, 'int foo = 1;\n');
    });
  });
}
