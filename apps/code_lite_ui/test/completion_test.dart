import 'package:code_lite_ui/core/keymap/keymap.dart';
import 'package:code_lite_ui/core/lsp/lsp.dart';
import 'package:code_lite_ui/core/theme/intellij_theme.dart';
import 'package:code_lite_ui/features/editor/code_editor_controller.dart';
import 'package:code_lite_ui/features/editor/completion_popup.dart';
import 'package:code_lite_ui/features/editor/completion_snippet.dart';
import 'package:code_lite_ui/features/editor/editor_view_widget.dart';
import 'package:code_lite_ui/features/notifications/notifications.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseLspSnippet & SnippetSession', () {
    test(r'解析占位符默认值、选项、转义字符与 $0 排序', () {
      final p = parseLspSnippet(r'foo(${1:bar}, ${2|one,two|}, \$x)$0');
      expect(p.text, r'foo(bar, one, $x)');
      expect(p.stops, const [
        SnippetTabStop(1, 4, 7),
        SnippetTabStop(2, 9, 12),
        SnippetTabStop(0, 17, 17),
      ]);

      // 未显式写 $0 时在末尾自动补退场点
      final noExit = parseLspSnippet('log(\${1:msg})');
      expect(noExit.text, 'log(msg)');
      expect(noExit.stops, const [
        SnippetTabStop(1, 4, 7),
        SnippetTabStop(0, 8, 8),
      ]);
    });

    test('SnippetSession 随编辑同步偏移并支持 Tab / Shift+Tab 跳转', () {
      final p = parseLspSnippet('call(\${1:a}, \${2:b})\$0');
      final session = SnippetSession(baseOffset: 10, stops: p.stops);
      expect(session.current, (start: 15, end: 16));

      // 把 'a' (15..16) 改成 'alpha' (+4 字符)
      session.onEdit(15, 16, 5);
      expect(session.current, (start: 15, end: 20));
      expect(session.advance(), (start: 22, end: 23));
      expect(session.retreat(), (start: 15, end: 20));
      expect(session.advance(), (start: 22, end: 23));
      expect(session.advance(), (start: 24, end: 24));
      expect(session.advance(), isNull);
    });
  });

  group('filterAndRankCompletions', () {
    const items = [
      LspCompletionItem(label: 'substring', kind: 2),
      LspCompletionItem(label: 'StringBuilder', kind: 7),
      LspCompletionItem(label: 'stringBuffer', kind: 6),
      LspCompletionItem(label: 'setBar', kind: 2),
      LspCompletionItem(label: 'myString', kind: 6),
    ];

    test('前缀 > 驼峰分段 > 子串；驼峰 SB / sB 命中 StringBuilder 并返回高亮下标', () {
      final upperCamel = filterAndRankCompletions(items, 'SB');
      expect(upperCamel.map((m) => m.item.label).toList(), containsAllInOrder(['StringBuilder', 'stringBuffer', 'substring']));
      final sb = upperCamel.firstWhere((m) => m.item.label == 'StringBuilder');
      expect(sb.matchedIndices, [0, 6]);

      final lowerCamel = filterAndRankCompletions(items, 'sB');
      expect(lowerCamel.map((m) => m.item.label).toList(), containsAllInOrder(['setBar', 'stringBuffer', 'StringBuilder', 'substring']));

      final prefix = filterAndRankCompletions(items, 'str');
      expect(
        prefix.map((m) => m.item.label).toList(),
        ['stringBuffer', 'StringBuilder', 'myString', 'substring', 'setBar'],
      );
    });

    test('空查询时 preselect 排在最前', () {
      final list = filterAndRankCompletions(const [
        LspCompletionItem(label: 'alpha'),
        LspCompletionItem(label: 'zebra', preselect: true),
      ], '');
      expect(list.first.item.label, 'zebra');
    });
  });

  group('EditorViewWidget 代码补全交互', () {
    Widget buildEditor({
      required CodeEditorController controller,
      required EditorCompletionProvider provider,
      NotificationCenter? notices,
      String file = 'Main.java',
    }) {
      final body = MaterialApp(
        theme: IntelliJTheme.darkTheme,
        home: Scaffold(
          body: EditorViewWidget(
            openTabs: [file],
            activeFile: file,
            codeContent: controller.text,
            controller: controller,
            keymap: KeymapStore(mac: true),
            completionProvider: provider,
            completionDebounce: const Duration(milliseconds: 30),
            onSelectTab: (_) {},
            onCloseTab: (_) {},
          ),
        ),
      );
      return notices == null ? body : NotificationScope(center: notices, child: body);
    }

    testWidgets('触发符 . 立即弹出，Enter 确认并合并 additionalTextEdits 为一步撤销', (tester) async {
      final controller = CodeEditorController(initialText: 'class Main {\n  void f() {\n    obj\n  }\n}\n');
      addTearDown(controller.dispose);
      var reqCount = 0;

      final provider = EditorCompletionProvider(
        hasServer: (_) => true,
        triggerCharacters: (_) => const ['.'],
        request: (_, __, line, col, {required triggerKind, triggerCharacter}) async {
          reqCount++;
          return const LspCompletionList(
            items: [
              LspCompletionItem(
                label: 'toList',
                kind: 2,
                detail: 'List<String>',
                insertText: 'toList()',
                data: {'id': 1},
              ),
              LspCompletionItem(label: 'toString', kind: 2, detail: 'String'),
            ],
          );
        },
        resolve: (_, item, {timeout}) async => LspCompletionItem(
          label: item.label,
          kind: item.kind,
          detail: item.detail,
          documentation: '转成不可变列表',
          insertText: item.insertText,
          additionalTextEdits: const [
            LspTextEdit(LspRange(LspPosition(0, 0), LspPosition(0, 0)), 'import java.util.List;\n'),
          ],
          data: item.data,
        ),
      );

      await tester.pumpWidget(buildEditor(controller: controller, provider: provider));
      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('obj'));
      await tester.tapAt(tester.getTopLeft(codeText.first) + const Offset(10, 8));
      await tester.pump();
      controller.setCursor(const EditorPosition(2, 7));

      // 输入触发字符 '.'
      controller.insertText('.');
      await tester.pump();
      await tester.pump();
      expect(reqCount, 1);
      expect(find.byType(CompletionPopup), findsOneWidget);
      expect(find.text('toList'), findsOneWidget);

      // 150ms 后 resolve 文档并展示侧栏
      await tester.pump(const Duration(milliseconds: 180));
      await tester.pump();
      expect(find.textContaining('转成不可变列表'), findsOneWidget);

      // 回车确认：插入 toList() 且自动导包，合并为一步撤销
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump();
      expect(find.byType(CompletionPopup), findsNothing);
      expect(controller.text, startsWith('import java.util.List;\n'));
      expect(controller.text, contains('obj.toList()'));

      // 一次 undo 同时撤销补全与自动导包
      expect(controller.undo(), isTrue);
      expect(controller.text, isNot(contains('import java.util.List;')));
      expect(controller.text, isNot(contains('toList()')));
      expect(controller.text, contains('obj.'));
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('Snippet 展开后选中首个占位符，Tab 跳到下一占位符再跳出', (tester) async {
      final controller = CodeEditorController(initialText: 'lo\n');
      addTearDown(controller.dispose);

      final provider = EditorCompletionProvider(
        hasServer: (_) => true,
        triggerCharacters: (_) => const ['.'],
        request: (_, __, ___, ____, {required triggerKind, triggerCharacter}) async => const LspCompletionList(
          items: [
            LspCompletionItem(
              label: 'log',
              kind: 15,
              insertText: r'log(${1:tag}, ${2:msg})$0',
              insertTextFormat: 2,
            ),
          ],
        ),
      );

      await tester.pumpWidget(buildEditor(controller: controller, provider: provider));
      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('lo'));
      await tester.tapAt(tester.getTopLeft(codeText.first) + const Offset(10, 8));
      await tester.pump();
      controller.setCursor(const EditorPosition(0, 2));

      // 手动 ⌃Space 触发补全
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump();
      expect(find.byType(CompletionPopup), findsOneWidget);

      // Enter 展开 snippet，光标选中第一个占位符 'tag'
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump();
      expect(controller.text, 'log(tag, msg)\n');
      expect(controller.selectedText, 'tag');

      // Tab 跳到第二个占位符 'msg'
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(controller.selectedText, 'msg');

      // 再按 Tab 跳到 $0（末尾）并退出占位符模式
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump(const Duration(milliseconds: 500));
      expect(controller.hasSelection, isFalse);
      expect(controller.cursorPosition, const EditorPosition(0, 13));
    });

    testWidgets('Tab 替换光标右侧同词剩余部分；输入法组字期间不弹出、不抢回车', (tester) async {
      final controller = CodeEditorController(initialText: 'getOldName()\n');
      addTearDown(controller.dispose);
      var reqCount = 0;

      final provider = EditorCompletionProvider(
        hasServer: (_) => true,
        triggerCharacters: (_) => const ['.'],
        request: (_, __, ___, ____, {required triggerKind, triggerCharacter}) async {
          reqCount++;
          return const LspCompletionList(
            items: [LspCompletionItem(label: 'getNewName', kind: 2)],
          );
        },
      );

      await tester.pumpWidget(buildEditor(controller: controller, provider: provider));
      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('getOldName'));
      await tester.tapAt(tester.getTopLeft(codeText.first) + const Offset(10, 8));
      await tester.pump();
      // 光标放在 get|OldName() 中间
      controller.setCursor(const EditorPosition(0, 3));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump();
      expect(find.byType(CompletionPopup), findsOneWidget);

      // 按 Tab：替换掉右侧的 OldName，得到 getNewName()
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.pump();
      expect(controller.text, 'getNewName()\n');

      // 模拟中文输入法组字中：不触发补全
      final beforeCount = reqCount;
      controller.setComposingRange(const TextRange(start: 0, end: 2));
      controller.insertText('ni');
      await tester.pump(const Duration(milliseconds: 100));
      expect(reqCount, beforeCount);
      expect(find.byType(CompletionPopup), findsNothing);
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('无语言服务器时按 ⌃Space 提示「需要语言服务器」', (tester) async {
      final controller = CodeEditorController(initialText: 'hello\n');
      final notices = NotificationCenter();
      addTearDown(() {
        controller.dispose();
        notices.dispose();
      });

      final provider = EditorCompletionProvider(
        hasServer: (_) => false,
        triggerCharacters: (_) => const [],
        request: (_, __, ___, ____, {required triggerKind, triggerCharacter}) async => null,
      );

      await tester.pumpWidget(buildEditor(controller: controller, provider: provider, notices: notices, file: 'a.txt'));
      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('hello'));
      await tester.tapAt(tester.getTopLeft(codeText.first) + const Offset(10, 8));
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 500));

      expect(notices.all.any((n) => n.text.contains('需要语言服务器')), isTrue);
      expect(find.byType(CompletionPopup), findsNothing);
    });
  });
}
