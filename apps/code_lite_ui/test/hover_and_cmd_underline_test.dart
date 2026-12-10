import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:code_lite_ui/core/keymap/keymap.dart';
import 'package:code_lite_ui/core/lsp/lsp.dart';
import 'package:code_lite_ui/core/theme/intellij_theme.dart';
import 'package:code_lite_ui/features/editor/code_editor_controller.dart';
import 'package:code_lite_ui/features/editor/editor_view_widget.dart';
import 'package:code_lite_ui/features/editor/lsp_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseLspHover / diagnosticsAtPosition / underlineSpanRange', () {
    test('parseLspHover 解析 MarkupContent、MarkedString 与数组', () {
      final a = parseLspHover({
        'contents': {'kind': 'markdown', 'value': '```java\nvoid greet()\n```\n打招呼'},
        'range': {
          'start': {'line': 1, 'character': 2},
          'end': {'line': 1, 'character': 7},
        },
      });
      expect(a, isNotNull);
      expect(a!.markdown, contains('void greet()'));
      expect(a.markdown, contains('打招呼'));
      expect(a.range, const LspRange(LspPosition(1, 2), LspPosition(1, 7)));

      final b = parseLspHover({
        'contents': [
          {'language': 'dart', 'value': 'int count'},
          '计数器说明',
        ],
      });
      expect(b!.markdown, contains('```dart\nint count\n```'));
      expect(b.markdown, contains('计数器说明'));

      expect(parseLspHover({'contents': '   '}), isNull);
      expect(parseLspHover(null), isNull);
    });

    test('diagnosticsAtPosition 跳过 isUnnecessary 且错误排在警告前', () {
      const line = 'int foo = bar;';
      final hits = diagnosticsAtPosition(
        [
          const EditorDiagnostic(line: 0, colStart: 4, colEnd: 7, severity: 2, message: 'warn'),
          const EditorDiagnostic(line: 0, colStart: 4, colEnd: 7, severity: 1, message: 'err'),
          const EditorDiagnostic(line: 0, colStart: 4, colEnd: 7, severity: 4, message: 'unused', tags: [1]),
        ],
        line,
        0,
        5,
      );
      expect(hits.map((d) => d.message).toList(), ['err', 'warn']);
    });

    test('underlineSpanRange 精确给指定字符范围加下划线', () {
      final spans = [
        const TextSpan(text: 'int ', style: TextStyle(color: Colors.orange)),
        const TextSpan(text: 'greet', style: TextStyle(color: Colors.white)),
        const TextSpan(text: '();', style: TextStyle(color: Colors.grey)),
      ];
      final out = underlineSpanRange(spans, 4, 9);
      final linked = out.where((s) => s.style?.decoration == TextDecoration.underline).toList();
      expect(linked.map((s) => s.text).join(), 'greet');
    });
  });

  group('EditorViewWidget 悬停文档 + ⌘ 悬停下划线', () {
    Widget wrap({
      required CodeEditorController controller,
      String file = 'Main.java',
      List<EditorDiagnostic> diagnostics = const [],
      Future<LspHover?> Function(String, CodeEditorController, int, int)? onHover,
      Future<bool> Function(String, CodeEditorController, int, int)? onCheckDeclaration,
      KeymapStore? keymap,
    }) {
      return MaterialApp(
        theme: IntelliJTheme.darkTheme,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 600,
            child: EditorViewWidget(
              openTabs: [file],
              activeFile: file,
              codeContent: controller.text,
              controller: controller,
              diagnostics: diagnostics,
              keymap: keymap ?? KeymapStore(mac: true),
              onSelectTab: (_) {},
              onCloseTab: (_) {},
              onHover: onHover,
              onCheckDeclaration: onCheckDeclaration,
              hoverDelay: const Duration(milliseconds: 500),
              cmdHoverDelay: const Duration(milliseconds: 150),
            ),
          ),
        ),
      );
    }

    testWidgets('悬停 500ms 弹出合并的诊断 + Markdown 文档；Esc / 打字关闭', (tester) async {
      final controller = CodeEditorController(initialText: 'void greet() {}\nvoid main() { greet(); }\n');
      addTearDown(controller.dispose);

      await tester.pumpWidget(wrap(
        controller: controller,
        diagnostics: const [
          EditorDiagnostic(line: 0, colStart: 5, colEnd: 10, severity: 1, message: '缺少返回值', source: 'javac'),
          EditorDiagnostic(line: 0, colStart: 5, colEnd: 10, severity: 4, message: '未使用', tags: [1]),
        ],
        onHover: (_, __, line, col) async => const LspHover(
          markdown: '```java\nvoid greet()\n```\n向用户问好',
        ),
      ));

      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('void greet'));
      final topLeft = tester.getTopLeft(codeText.first);
      // 悬停在 "greet" 上（第 0 行第 6 列附近）
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      await mouse.moveTo(topLeft + const Offset(48, 8));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(LspHoverPopup), findsNothing);

      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump();
      expect(find.byType(LspHoverPopup), findsOneWidget);
      // 诊断（跳过 isUnnecessary）与文档合并显示在同一个浮层里
      expect(find.textContaining('缺少返回值'), findsOneWidget);
      expect(find.textContaining('未使用'), findsNothing);
      expect(find.textContaining('向用户问好'), findsOneWidget);

      // 鼠标移进浮层不关
      final popupCenter = tester.getCenter(find.byType(LspHoverPopup));
      await mouse.moveTo(popupCenter);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(LspHoverPopup), findsOneWidget);

      // 点一下编辑器聚焦，按 F1 在光标处弹文档，再按 Esc 关闭
      await tester.tapAt(topLeft + const Offset(48, 8));
      await tester.pump();
      expect(find.byType(LspHoverPopup), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.f1);
      await tester.pump();
      expect(find.byType(LspHoverPopup), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(LspHoverPopup), findsNothing);

      // 再按 F1 打开，打字时自动关闭
      await tester.sendKeyEvent(LogicalKeyboardKey.f1);
      await tester.pump();
      expect(find.byType(LspHoverPopup), findsOneWidget);

      controller.insertText('x');
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(LspHoverPopup), findsNothing);
    });

    testWidgets('过期悬停回包被自增序号丢弃', (tester) async {
      final controller = CodeEditorController(initialText: 'alpha beta\n');
      addTearDown(controller.dispose);
      final first = Completer<LspHover?>();
      final second = Completer<LspHover?>();
      var calls = 0;

      await tester.pumpWidget(wrap(
        controller: controller,
        onHover: (_, __, ___, ____) => ++calls == 1 ? first.future : second.future,
      ));

      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('alpha beta'));
      await tester.tapAt(tester.getTopLeft(codeText.first) + const Offset(10, 8));
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.f1);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.f1);
      await tester.pump();

      second.complete(const LspHover(markdown: '新文档'));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('新文档'), findsOneWidget);

      // 旧请求更晚回来：必须丢弃，不能盖掉新文档
      first.complete(const LspHover(markdown: '旧文档'));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('新文档'), findsOneWidget);
      expect(find.textContaining('旧文档'), findsNothing);
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('按住 ⌘ 悬停 150ms 给可跳标识符画下划线并缓存，松开 ⌘ 立即清除', (tester) async {
      final controller = CodeEditorController(initialText: 'greet();\nvoid greet() {}\n');
      addTearDown(controller.dispose);
      var checks = 0;

      await tester.pumpWidget(wrap(
        controller: controller,
        onCheckDeclaration: (_, __, line, col) async {
          checks++;
          return true;
        },
      ));

      final codeText = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('greet();'));
      final topLeft = tester.getTopLeft(codeText.first);
      final greetPos = topLeft + const Offset(18, 8);

      bool hasUnderline() {
        for (final el in find.byType(RichText).evaluate()) {
          final rt = el.widget as RichText;
          var found = false;
          rt.text.visitChildren((span) {
            if (span is TextSpan && span.style?.decoration == TextDecoration.underline && (span.text ?? '').contains('greet')) {
              found = true;
            }
            return !found;
          });
          if (found) return true;
        }
        return false;
      }

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      // 模拟按住 ⌘（macOS）或 Ctrl（其它平台）
      final modKey = Theme.of(tester.element(find.byType(EditorViewWidget))).platform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(modKey);
      await mouse.moveTo(greetPos);
      await tester.pump(const Duration(milliseconds: 100));
      expect(hasUnderline(), isFalse);

      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(hasUnderline(), isTrue);
      expect(checks, 1);

      // 松开 ⌘：立即清除下划线
      await tester.sendKeyUpEvent(modKey);
      await tester.pump();
      expect(hasUnderline(), isFalse);

      // 同一文档版本下再次按住 ⌘ 悬停同一个词：命中缓存，不重复请求
      await tester.sendKeyDownEvent(modKey);
      await mouse.moveTo(greetPos + const Offset(2, 0));
      await tester.pump();
      expect(hasUnderline(), isTrue);
      expect(checks, 1);

      await tester.sendKeyUpEvent(modKey);
      await tester.pump();
    });
  });
}
