import 'dart:ui' show PointerDeviceKind;

import 'package:code_lite_ui/core/keymap/keymap.dart';
import 'package:code_lite_ui/core/lsp/lsp.dart';
import 'package:code_lite_ui/core/theme/intellij_theme.dart';
import 'package:code_lite_ui/features/editor/code_actions_popup.dart';
import 'package:code_lite_ui/features/editor/code_editor_controller.dart';
import 'package:code_lite_ui/features/editor/editor_view_widget.dart';
import 'package:code_lite_ui/features/editor/lsp_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseLspCodeActions & diagnosticsCoveringRange', () {
    test('首选快速修复排最前，其余快速修复次之，重构在后；过滤 disabled；兼容旧式 Command', () {
      final actions = parseLspCodeActions([
        {'title': 'Extract method', 'kind': 'refactor.extract', 'data': {'id': 1}},
        {'title': 'Disabled fix', 'kind': 'quickfix', 'disabled': {'reason': 'nope'}},
        {'title': 'Import List', 'kind': 'quickfix', 'isPreferred': true, 'edit': {'changes': {}}},
        {'title': 'Create local variable', 'kind': 'quickfix'},
        {'title': 'Legacy cmd', 'command': 'foo.bar', 'arguments': [1]},
      ]);
      expect(actions.map((a) => a.title).toList(), [
        'Import List',
        'Create local variable',
        'Legacy cmd',
        'Extract method',
      ]);
      expect(actions.first.isPreferred, isTrue);
      expect(actions.first.isQuickFix, isTrue);
      expect(actions.last.isQuickFix, isFalse);
      expect(actions.last.needsResolve, isTrue);
      expect(actions[2].command?.command, 'foo.bar');
    });

    test('diagnosticsCoveringRange 包含 isUnnecessary 诊断以便提供移除未使用符号修复', () {
      final hits = diagnosticsCoveringRange(
        const [
          EditorDiagnostic(line: 0, colStart: 0, colEnd: 10, severity: 4, message: 'unused', tags: [1]),
          EditorDiagnostic(line: 0, colStart: 5, colEnd: 12, severity: 1, message: 'error'),
          EditorDiagnostic(line: 2, colStart: 0, colEnd: 5, severity: 1, message: 'other line'),
        ],
        0,
        6,
        0,
        6,
      );
      expect(hits.map((d) => d.message).toList(), ['unused', 'error']);
    });
  });

  group('CodeActionsPopup 交互', () {
    final sampleActions = [
      const LspCodeAction(title: 'Import java.util.List', kind: 'quickfix', isPreferred: true),
      const LspCodeAction(title: 'Create class List', kind: 'quickfix'),
      const LspCodeAction(title: 'Extract local variable', kind: 'refactor.extract'),
    ];

    testWidgets('↑↓ 选择、回车执行、直接打字过滤、Esc 先清过滤再关闭', (tester) async {
      LspCodeAction? picked;
      var cancelled = false;

      await tester.pumpWidget(MaterialApp(
        theme: IntelliJTheme.darkTheme,
        home: Scaffold(
          body: CodeActionsPopup(
            actions: sampleActions,
            onSelect: (a) => picked = a,
            onCancel: () => cancelled = true,
          ),
        ),
      ));
      await tester.pump();

      // 默认选中第 0 项，按 ↓ 移到第 1 项并回车
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(picked?.title, 'Create class List');

      // 直接打字按名字过滤
      picked = null;
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(find.text('Extract local variable'), findsOneWidget);
      expect(find.text('Import java.util.List'), findsNothing);

      // Esc 先清空过滤词，不直接关闭
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(cancelled, isFalse);
      expect(find.text('Import java.util.List'), findsOneWidget);

      // 再按 Esc 关闭
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(cancelled, isTrue);
    });
  });

  group('EditorViewWidget ⌥⏎ 与悬停「更多操作…」入口', () {
    testWidgets('Alt+Enter 触发 onShowCodeActions，悬停浮层点击「更多操作…」同样触发', (tester) async {
      final controller = CodeEditorController(initialText: 'List items;\n');
      addTearDown(controller.dispose);
      var triggerCount = 0;
      int? lastLine;

      await tester.pumpWidget(MaterialApp(
        theme: IntelliJTheme.darkTheme,
        home: Scaffold(
          body: EditorViewWidget(
            openTabs: const ['App.java'],
            activeFile: 'App.java',
            codeContent: controller.text,
            controller: controller,
            diagnostics: const [
              EditorDiagnostic(line: 0, colStart: 0, colEnd: 4, severity: 1, message: '找不到符号 List'),
            ],
            keymap: KeymapStore(mac: true),
            hoverDelay: const Duration(milliseconds: 50),
            onSelectTab: (_) {},
            onCloseTab: (_) {},
            onShowCodeActions: (path, ctrl, diags, anchor, {line, col}) async {
              triggerCount++;
              lastLine = line;
            },
          ),
        ),
      ));

      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('List items'));
      final topLeft = tester.getTopLeft(codeText.first);

      // 点击聚焦后按 Alt+Enter
      await tester.tapAt(topLeft + const Offset(10, 8));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      expect(triggerCount, 1);

      // 悬停到报错的 List 上，浮层里出现「更多操作… (⌥↩)」，点击后触发并关浮层
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(topLeft + const Offset(10, 8));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();

      final moreLink = find.textContaining('更多操作');
      expect(moreLink, findsOneWidget);
      await tester.tap(moreLink);
      await tester.pump(const Duration(milliseconds: 500));
      expect(triggerCount, 2);
      expect(lastLine, 0);
      expect(find.byType(LspHoverPopup), findsNothing);
    });
  });
}
