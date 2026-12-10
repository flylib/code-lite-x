import 'package:code_lite_ui/core/keymap/keymap.dart';
import 'package:code_lite_ui/core/theme/intellij_theme.dart';
import 'package:code_lite_ui/features/editor/code_editor_controller.dart';
import 'package:code_lite_ui/features/editor/editor_view_widget.dart';
import 'package:code_lite_ui/features/editor/syntax/color_schemes.dart';
import 'package:code_lite_ui/features/editor/usages_popup.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('UsagesPopup', () {
    const sampleUsages = [
      UsageEntry(path: 'src/Main.java', line: 10, col: 8, lineText: '    helper(42);'),
      UsageEntry(path: 'src/Service.java', line: 24, col: 12, lineText: '    return helper(id);'),
      UsageEntry(path: 'test/HelperTest.java', line: 5, col: 4, lineText: '    assertEquals(1, helper(1));'),
    ];

    testWidgets('展示用法条数与文件行号，↑↓ 选择、打字过滤、回车返回选中项、Esc 关闭', (tester) async {
      UsageEntry? picked;
      var cancelled = false;

      await tester.pumpWidget(MaterialApp(
        theme: IntelliJTheme.darkTheme,
        home: Scaffold(
          body: UsagesPopup(
            symbolName: 'helper',
            usages: sampleUsages,
            scheme: islandsDarkScheme,
            onSelect: (u) => picked = u,
            onCancel: () => cancelled = true,
          ),
        ),
      ));
      await tester.pump();

      expect(find.text("'helper' 的用法"), findsOneWidget);
      expect(find.text('3 处'), findsOneWidget);
      expect(find.text('Main.java  11'), findsOneWidget);
      expect(find.text('Service.java  25'), findsOneWidget);

      // ↓ 选中第二项并回车
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(picked?.path, 'src/Service.java');
      expect(picked?.line, 24);

      // 打字按文件名过滤
      picked = null;
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(find.text('1 处'), findsOneWidget);
      expect(find.text('HelperTest.java  6'), findsOneWidget);

      // Esc 先清过滤再关闭
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(cancelled, isFalse);
      expect(find.text('3 处'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(cancelled, isTrue);
    });
  });

  group('EditorViewWidget ⌥⌘F7 显示用法', () {
    testWidgets('⌥⌘F7 触发 onShowUsages', (tester) async {
      final controller = CodeEditorController(initialText: 'void helper() {}\n');
      addTearDown(controller.dispose);
      String? calledPath;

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
            onShowUsages: (path, _) => calledPath = path,
          ),
        ),
      ));

      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('void helper'));
      await tester.tapAt(tester.getTopLeft(codeText.first) + const Offset(10, 8));
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f7);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pump(const Duration(milliseconds: 500));

      expect(calledPath, 'App.java');
    });
  });
}
