import 'dart:io';

import 'package:code_lite_ui/app.dart' show reformatCodeInEditor;
import 'package:code_lite_ui/core/client/api_client.dart';
import 'package:code_lite_ui/core/keymap/keymap.dart';
import 'package:code_lite_ui/core/theme/intellij_theme.dart';
import 'package:code_lite_ui/features/editor/code_editor_controller.dart';
import 'package:code_lite_ui/features/editor/editor_session_manager.dart';
import 'package:code_lite_ui/features/editor/editor_view_widget.dart';
import 'package:code_lite_ui/features/notifications/notifications.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('⌥⌘L 触发 EditorViewWidget.onReformatCode', (tester) async {
    final controller = CodeEditorController(initialText: 'int a=1;\n');
    addTearDown(controller.dispose);
    String? formattedPath;

    await tester.pumpWidget(MaterialApp(
      theme: IntelliJTheme.darkTheme,
      home: Scaffold(
        body: EditorViewWidget(
          openTabs: const ['App.java'],
          activeFile: 'App.java',
          codeContent: controller.text,
          controller: controller,
          keymap: KeymapStore(mac: true),
          onSelectTab: (_) {},
          onCloseTab: (_) {},
          onReformatCode: (path, _) async => formattedPath = path,
        ),
      ),
    ));

    final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('int a=1;'));
    await tester.tapAt(tester.getTopLeft(codeText.first) + const Offset(10, 8));
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump(const Duration(milliseconds: 500));

    expect(formattedPath, 'App.java');
  });

  testWidgets('无语言服务器时提示「需要语言服务器」且不动文本', (tester) async {
    final root = Directory.systemTemp.createTempSync('reformat_no_lsp_');
    final client = ApiClient(initialRoot: root.path);
    final sessions = EditorSessionManager(client: client)..autosave = false;
    final notices = NotificationCenter();
    final controller = CodeEditorController(initialText: 'int a=1;\n');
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
              onPressed: () => reformatCodeInEditor(
                context,
                client: client,
                sessions: sessions,
                path: 'plain.txt',
                controller: controller,
              ),
              child: const Text('reformat'),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('reformat'));
    await tester.pump();

    expect(notices.all.any((n) => n.text.contains('需要语言服务器')), isTrue);
    expect(controller.text, 'int a=1;\n');
  });
}
