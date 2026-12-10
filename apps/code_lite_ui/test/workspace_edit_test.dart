import 'dart:io';

import 'package:code_lite_ui/core/client/api_client.dart';
import 'package:code_lite_ui/core/lsp/lsp.dart';
import 'package:code_lite_ui/features/editor/code_editor_controller.dart';
import 'package:code_lite_ui/features/editor/editor_session_manager.dart';
import 'package:code_lite_ui/features/editor/workspace_edit.dart';
import 'package:flutter_test/flutter_test.dart';

LspTextEdit _edit(int sl, int sc, int el, int ec, String text) =>
    LspTextEdit(LspRange(LspPosition(sl, sc), LspPosition(el, ec)), text);

void main() {
  group('applyTextEdits (纯函数)', () {
    test('单处与多处非重叠编辑按起点倒序应用，输入顺序无关', () {
      const src = 'int foo = 1;\nint bar = foo + 2;\nreturn foo;';
      // 故意乱序传入
      final out = applyTextEdits(src, [
        _edit(0, 4, 0, 7, 'baz'),
        _edit(2, 7, 2, 10, 'baz'),
        _edit(1, 10, 1, 13, 'baz'),
      ]);
      expect(out, 'int baz = 1;\nint bar = baz + 2;\nreturn baz;');
    });

    test('同位置多条插入按 LSP 规范保留原数组顺序', () {
      const src = 'hello';
      final out = applyTextEdits(src, [
        _edit(0, 0, 0, 0, 'A'),
        _edit(0, 0, 0, 0, 'B'),
        _edit(0, 0, 0, 0, 'C'),
      ]);
      expect(out, 'ABChello');
    });

    test('替换范围首尾边界的空插入不算重叠', () {
      const src = 'abcdef';
      final out = applyTextEdits(src, [
        _edit(0, 2, 0, 2, '['),
        _edit(0, 2, 0, 4, 'CD'),
        _edit(0, 4, 0, 4, ']'),
      ]);
      expect(out, 'ab[CD]ef');
    });

    test('跨行替换、跨行插入与多行删除', () {
      const src = 'line0\nline1\nline2\nline3';
      final out = applyTextEdits(src, [
        _edit(0, 0, 0, 0, 'header1\nheader2\n'),
        _edit(1, 2, 2, 4, 'X\nY'),
        _edit(3, 0, 3, 5, ''),
      ]);
      expect(out, 'header1\nheader2\nline0\nliX\nY2\n');
    });

    test('文档末尾越界行 / 列与空文档自动夹紧', () {
      expect(applyTextEdits('', [_edit(0, 0, 0, 0, 'first\nsecond')]), 'first\nsecond');
      // 很多格式化器用 (lineCount, 0) 表示全文末尾
      expect(applyTextEdits('a\nb', [_edit(0, 0, 2, 0, 'x\ny\n')]), 'x\ny\n');
      expect(applyTextEdits('a\nb\n', [_edit(2, 0, 2, 0, 'c\n')]), 'a\nb\nc\n');
      expect(applyTextEdits('short', [_edit(0, 0, 0, 999, 'replaced')]), 'replaced');
    });

    test('重叠范围与逆序范围抛出 FormatException', () {
      expect(
        () => applyTextEdits('abcdef', [_edit(0, 1, 0, 4, 'X'), _edit(0, 3, 0, 5, 'Y')]),
        throwsFormatException,
      );
      // 在被替换范围内部插入也属于重叠
      expect(
        () => applyTextEdits('abcdef', [_edit(0, 1, 0, 4, 'X'), _edit(0, 2, 0, 2, 'Y')]),
        throwsFormatException,
      );
      // 相同非空范围
      expect(
        () => applyTextEdits('abcdef', [_edit(0, 1, 0, 3, 'X'), _edit(0, 1, 0, 3, 'Y')]),
        throwsFormatException,
      );
      // start > end
      expect(
        () => applyTextEdits('abcdef', [_edit(0, 4, 0, 2, 'X')]),
        throwsFormatException,
      );
    });
  });

  group('CodeEditorController.applyBatchEdits', () {
    test('多处替换合并为一步撤销，⌘Z 一次还原且不与前后输入合并', () {
      final c = CodeEditorController(initialText: 'class Foo {\n  Foo f;\n  void m() { Foo x; }\n}');
      c.setCursor(const EditorPosition(1, 2));
      c.insertText('a'); // 之前的普通输入

      final changed = c.applyBatchEdits([
        _edit(0, 0, 0, 0, 'import java.util.*;\n'),
        _edit(0, 6, 0, 9, 'Bar'),
        _edit(1, 3, 1, 6, 'Bar'),
        _edit(2, 13, 2, 16, 'Bar'),
      ]);
      expect(changed, isTrue);
      expect(
        c.text,
        'import java.util.*;\nclass Bar {\n  aBar f;\n  void m() { Bar x; }\n}',
      );

      // 之后的普通输入不应与批量编辑合并
      c.insertText('Z');
      expect(c.undo(), isTrue); // 撤销 'Z'
      expect(c.text, 'import java.util.*;\nclass Bar {\n  aBar f;\n  void m() { Bar x; }\n}');

      // 一次 undo 撤销整批 4 处替换
      expect(c.undo(), isTrue);
      expect(c.text, 'class Foo {\n  aFoo f;\n  void m() { Foo x; }\n}');

      // 一次 redo 重做整批 4 处替换
      expect(c.redo(), isTrue);
      expect(c.text, 'import java.util.*;\nclass Bar {\n  aBar f;\n  void m() { Bar x; }\n}');
      c.dispose();
    });

    test('重叠编辑抛 FormatException 且不污染缓冲区', () {
      final c = CodeEditorController(initialText: 'hello world');
      expect(
        () => c.applyBatchEdits([_edit(0, 0, 0, 5, 'A'), _edit(0, 3, 0, 7, 'B')]),
        throwsFormatException,
      );
      expect(c.text, 'hello world');
      expect(c.canUndo, isFalse);
      c.dispose();
    });
  });

  group('WorkspaceEditApplier', () {
    late Directory root;
    late ApiClient client;
    late EditorSessionManager sessions;
    late WorkspaceEditApplier applier;
    var treeReloads = 0;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('ws_edit_test_');
      client = ApiClient(initialRoot: root.path);
      sessions = EditorSessionManager(client: client)..autosave = false;
      treeReloads = 0;
      applier = WorkspaceEditApplier(
        client: client,
        sessions: sessions,
        rootPath: () => root.path,
        onWorkspaceMutated: () async => treeReloads++,
      );
      client.onLspApplyEdit = (edit, {label}) => applier.applyJson(edit);
    });

    tearDown(() async {
      sessions.dispose();
      await client.dispose();
      if (root.existsSync()) await root.delete(recursive: true);
    });

    String uriFor(String rel) => Uri.file('${root.path}/$rel').toString();

    test('多文件 changes：打开的标签走一步撤销，未打开的文件写盘', () async {
      File('${root.path}/a.java').writeAsStringSync('class Old { Old x; }');
      File('${root.path}/b.java').writeAsStringSync('class Use { Old y; }');

      final tabA = await sessions.openFile('a.java');
      final res = await applier.applyJson({
        'changes': {
          uriFor('a.java'): [
            {'range': {'start': {'line': 0, 'character': 6}, 'end': {'line': 0, 'character': 9}}, 'newText': 'New'},
            {'range': {'start': {'line': 0, 'character': 12}, 'end': {'line': 0, 'character': 15}}, 'newText': 'New'},
          ],
          uriFor('b.java'): [
            {'range': {'start': {'line': 0, 'character': 12}, 'end': {'line': 0, 'character': 15}}, 'newText': 'New'},
          ],
        },
      });

      expect(res.applied, isTrue);
      expect(res.editedFiles, 2);
      expect(res.editedCount, 3);
      expect(tabA.controller.text, 'class New { New x; }');
      expect(File('${root.path}/b.java').readAsStringSync(), 'class Use { New y; }');

      // 一次 ⌘Z 撤销打开标签里的两处替换
      expect(tabA.controller.undo(), isTrue);
      expect(tabA.controller.text, 'class Old { Old x; }');
    });

    test('documentChanges 含 RenameFile：打开的标签跟到新路径且保留撤销历史', () async {
      File('${root.path}/Foo.java').writeAsStringSync('class Foo {\n  Foo self;\n}');
      File('${root.path}/Main.java').writeAsStringSync('class Main { Foo f; }');

      await sessions.openFile('Foo.java');
      final res = await applier.applyJson({
        'documentChanges': [
          {
            'textDocument': {'uri': uriFor('Foo.java'), 'version': 1},
            'edits': [
              {'range': {'start': {'line': 0, 'character': 6}, 'end': {'line': 0, 'character': 9}}, 'newText': 'Bar'},
              {'range': {'start': {'line': 1, 'character': 2}, 'end': {'line': 1, 'character': 5}}, 'newText': 'Bar'},
            ],
          },
          {
            'kind': 'rename',
            'oldUri': uriFor('Foo.java'),
            'newUri': uriFor('Bar.java'),
          },
          {
            'textDocument': {'uri': uriFor('Main.java'), 'version': null},
            'edits': [
              {'range': {'start': {'line': 0, 'character': 13}, 'end': {'line': 0, 'character': 16}}, 'newText': 'Bar'},
            ],
          },
        ],
      });

      expect(res.applied, isTrue, reason: res.failureReason);
      expect(File('${root.path}/Foo.java').existsSync(), isFalse);
      expect(File('${root.path}/Bar.java').readAsStringSync(), 'class Bar {\n  Bar self;\n}');
      expect(File('${root.path}/Main.java').readAsStringSync(), 'class Main { Bar f; }');
      expect(sessions.openPaths, ['Bar.java']);
      expect(sessions.activePath, 'Bar.java');
      expect(treeReloads, 1);

      // 重命名后的标签仍可一步撤销整批替换
      final barTab = sessions.tabs['Bar.java']!;
      expect(barTab.controller.undo(), isTrue);
      expect(barTab.controller.text, 'class Foo {\n  Foo self;\n}');
    });

    test('版本不符整体拒绝：打开和未打开的文件一处都不改', () async {
      File('${root.path}/a.java').writeAsStringSync('class A {}');
      File('${root.path}/b.java').writeAsStringSync('class B {}');
      final tabA = await sessions.openFile('a.java');
      // 当前 lspDocumentVersion('a.java') == 1，服务端发来 version: 99
      final res = await applier.applyJson({
        'documentChanges': [
          {
            'textDocument': {'uri': uriFor('b.java'), 'version': null},
            'edits': [
              {'range': {'start': {'line': 0, 'character': 6}, 'end': {'line': 0, 'character': 7}}, 'newText': 'BB'},
            ],
          },
          {
            'textDocument': {'uri': uriFor('a.java'), 'version': 99},
            'edits': [
              {'range': {'start': {'line': 0, 'character': 6}, 'end': {'line': 0, 'character': 7}}, 'newText': 'AA'},
            ],
          },
        ],
      });

      expect(res.applied, isFalse);
      expect(res.failureReason, isNotNull);
      expect(tabA.controller.text, 'class A {}');
      expect(File('${root.path}/b.java').readAsStringSync(), 'class B {}');
    });

    test('本地存在未同步防抖改动时拒绝带 version 的编辑', () async {
      File('${root.path}/a.java').writeAsStringSync('class A {}');
      final tabA = await sessions.openFile('a.java');
      tabA.controller.insertText('// local\n');
      expect(sessions.hasPendingLspSync('a.java'), isTrue);

      final res = await applier.applyJson({
        'documentChanges': [
          {
            'textDocument': {'uri': uriFor('a.java'), 'version': 1},
            'edits': [
              {'range': {'start': {'line': 0, 'character': 0}, 'end': {'line': 0, 'character': 0}}, 'newText': 'X'},
            ],
          },
        ],
      });

      expect(res.applied, isFalse);
      expect(tabA.controller.text, startsWith('// local\n'));
    });

    test('CreateFile 与 DeleteFile（含关闭已打开标签）', () async {
      File('${root.path}/obsolete.txt').writeAsStringSync('bye');
      await sessions.openFile('obsolete.txt');

      final res = await applier.applyJson({
        'documentChanges': [
          {'kind': 'create', 'uri': uriFor('sub/created.txt')},
          {
            'textDocument': {'uri': uriFor('sub/created.txt'), 'version': null},
            'edits': [
              {'range': {'start': {'line': 0, 'character': 0}, 'end': {'line': 0, 'character': 0}}, 'newText': 'hello'},
            ],
          },
          {'kind': 'delete', 'uri': uriFor('obsolete.txt')},
        ],
      });

      expect(res.applied, isTrue, reason: res.failureReason);
      expect(File('${root.path}/sub/created.txt').readAsStringSync(), 'hello');
      expect(File('${root.path}/obsolete.txt').existsSync(), isFalse);
      expect(sessions.openPaths, isEmpty);
      expect(treeReloads, 1);
    });

    test('工作区外 URI 整体拒绝', () async {
      final outside = File('${Directory.systemTemp.path}/outside_should_not_touch.txt');
      final res = await applier.applyJson({
        'changes': {
          Uri.file(outside.path).toString(): [
            {'range': {'start': {'line': 0, 'character': 0}, 'end': {'line': 0, 'character': 0}}, 'newText': 'bad'},
          ],
        },
      });
      expect(res.applied, isFalse);
      expect(outside.existsSync(), isFalse);
    });

    test('jdtls java.apply.workspaceEdit 直接在客户端落地', () async {
      File('${root.path}/App.java').writeAsStringSync('class App {}');
      final tab = await sessions.openFile('App.java');

      final res = await client.lspExecuteCommand('java.apply.workspaceEdit', [
        {
          'changes': {
            uriFor('App.java'): [
              {'range': {'start': {'line': 0, 'character': 0}, 'end': {'line': 0, 'character': 0}}, 'newText': 'import java.util.List;\n'},
            ],
          },
        },
      ], path: 'App.java');

      expect(res?.applied, isTrue);
      expect(tab.controller.text, 'import java.util.List;\nclass App {}');
    });
  });
}
