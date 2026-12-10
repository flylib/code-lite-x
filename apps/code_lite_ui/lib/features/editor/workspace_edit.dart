import '../../core/client/api_client.dart';
import '../../core/l10n/l10n.dart';
import '../../core/lsp/lsp.dart';
import '../../core/platform/paths.dart';
import '../../core/platform/workspace_io.dart' as io;
import 'editor_session_manager.dart';

/// 落地 LSP `WorkspaceEdit`(供 `workspace/applyEdit`、快速修复、重命名、格式化、补全自动导包共用)。
///
/// 遵循「先校验、后应用」:
/// - 任何 URI 落在工作区外、任何 TextEdit 范围重叠 / 非法、任何非空 `version` 与当前已同步版本不一致、
///   或目标文件有尚未同步给语言服务器的本地编辑 → 整体拒绝,一处都不改;
/// - 打开着的标签通过 `CodeEditorController.applyBatchEdits` 整批一步撤销;
/// - 未打开的文件直接读盘、按倒序应用编辑并写盘;
/// - `RenameFile` 复用与文件树改名一致的流程(先保存 → 磁盘挪动 → 标签跟到新路径 → 刷新文件树)。
class WorkspaceEditApplier {
  WorkspaceEditApplier({
    required this.client,
    required this.sessions,
    this.rootPath,
    this.onWorkspaceMutated,
  });

  final ApiClient client;
  final EditorSessionManager sessions;

  /// 工作区根目录(缺省取 `client.rootPath`)。
  final String? Function()? rootPath;

  /// 发生文件创建 / 改名 / 删除后调用(通常挂 `WorkspaceStore.load` 刷新文件树)。
  final Future<void> Function()? onWorkspaceMutated;

  String get _root => rootPath?.call() ?? client.rootPath;

  Future<LspApplyEditResult> applyJson(Map<String, dynamic> json) => apply(LspWorkspaceEdit.fromJson(json));

  Future<LspApplyEditResult> apply(LspWorkspaceEdit edit) async {
    final ops = edit.operations;
    if (ops.isEmpty) return const LspApplyEditResult.ok();

    final root = _root;
    final created = <String>{};
    final deleted = <String>{};

    Future<bool> pathExists(String abs) async {
      if (deleted.contains(abs)) return false;
      if (created.contains(abs)) return true;
      return await io.fileExists(abs) || await io.directoryExists(abs);
    }

    String? resolveRel(String uri) => client.lspRelPathFromUri(uri);

    // -------------------------------------------------------------------------
    // 第一遍:全量校验,不落盘、不改任何缓冲区
    // -------------------------------------------------------------------------
    for (final op in ops) {
      switch (op) {
        case LspTextDocumentEdit(:final uri, :final version, :final edits):
          final rel = resolveRel(uri);
          if (rel == null) {
            return LspApplyEditResult.failed(tr('编辑路径不在当前工作区内', 'Edit path is outside the current workspace'));
          }
          try {
            validateAndSortTextEdits(edits);
          } on FormatException {
            return LspApplyEditResult.failed(tr('编辑范围重叠或无效', 'Overlapping or invalid text edit ranges'));
          }
          final tab = sessions.findTab(rel, root: root);
          if (tab != null && tab.loadError != null) {
            return LspApplyEditResult.failed(tr('文件为只读状态，无法应用编辑: $rel', 'File is read-only; cannot apply edit: $rel'));
          }
          if (version != null) {
            if (sessions.hasPendingLspSync(rel, root: root)) {
              return LspApplyEditResult.failed(tr('文件已有未同步的修改，已取消应用', 'File has unsynced local changes; edit cancelled'));
            }
            final current = client.lspDocumentVersion(rel);
            if (current == null || current != version) {
              return LspApplyEditResult.failed(
                tr(
                  '文档版本不匹配（期望 v$version，当前 v${current ?? '-'}）',
                  'Document version mismatch (expected v$version, current v${current ?? '-'})',
                ),
              );
            }
          }
        case LspCreateFile(:final uri, :final overwrite, :final ignoreIfExists):
          final rel = resolveRel(uri);
          if (rel == null) {
            return LspApplyEditResult.failed(tr('创建路径不在当前工作区内', 'Create path is outside the current workspace'));
          }
          final abs = absoluteFilePath(root, rel);
          if (await pathExists(abs) && !overwrite && !ignoreIfExists) {
            return LspApplyEditResult.failed(tr('文件已存在: $rel', 'File already exists: $rel'));
          }
          deleted.remove(abs);
          created.add(abs);
        case LspRenameFile(:final oldUri, :final newUri, :final overwrite, :final ignoreIfExists):
          final oldRel = resolveRel(oldUri);
          final newRel = resolveRel(newUri);
          if (oldRel == null || newRel == null) {
            return LspApplyEditResult.failed(tr('重命名路径不在当前工作区内', 'Rename path is outside the current workspace'));
          }
          final from = absoluteFilePath(root, oldRel);
          final to = absoluteFilePath(root, newRel);
          if (!await pathExists(from)) {
            return LspApplyEditResult.failed(tr('找不到文件: $oldRel', 'File not found: $oldRel'));
          }
          final sameCaseInsensitive = from.toLowerCase() == to.toLowerCase();
          if (!sameCaseInsensitive && await pathExists(to)) {
            if (!overwrite && !ignoreIfExists) {
              return LspApplyEditResult.failed(tr('目标已存在: $newRel', 'Target already exists: $newRel'));
            }
            if (ignoreIfExists && !overwrite) {
              continue; // LSP 规范:ignoreIfExists 且未开 overwrite 时跳过本次重命名
            }
          }
          created.remove(from);
          deleted.add(from);
          deleted.remove(to);
          created.add(to);
        case LspDeleteFile(:final uri, :final ignoreIfNotExists):
          final rel = resolveRel(uri);
          if (rel == null) {
            return LspApplyEditResult.failed(tr('删除路径不在当前工作区内', 'Delete path is outside the current workspace'));
          }
          final abs = absoluteFilePath(root, rel);
          if (!await pathExists(abs) && !ignoreIfNotExists) {
            return LspApplyEditResult.failed(tr('找不到文件: $rel', 'File not found: $rel'));
          }
          created.remove(abs);
          deleted.add(abs);
      }
    }

    // -------------------------------------------------------------------------
    // 第二遍:按顺序真正落地
    // -------------------------------------------------------------------------
    final editedFiles = <String>{};
    var editedCount = 0;
    var mutatedWorkspace = false;

    for (final op in ops) {
      switch (op) {
        case LspTextDocumentEdit(:final uri, :final edits):
          if (edits.isEmpty) continue;
          final rel = resolveRel(uri)!;
          final tab = sessions.findTab(rel, root: root);
          if (tab != null) {
            if (tab.controller.applyBatchEdits(edits)) {
              editedFiles.add(tab.filePath);
              editedCount += edits.length;
            }
          } else {
            final res = await client.fetchFile(rel);
            if (res['status'] != 'ok') {
              return LspApplyEditResult.failed(
                res['error'] as String? ?? tr('无法读取文件: $rel', 'Unable to read file: $rel'),
              );
            }
            final oldText = res['content'] as String? ?? '';
            final newText = applyTextEdits(oldText, edits);
            if (newText != oldText) {
              final saved = await client.saveFile(rel, newText);
              if (saved['status'] != 'ok') {
                return LspApplyEditResult.failed(
                  saved['error'] as String? ?? tr('无法写入文件: $rel', 'Unable to write file: $rel'),
                );
              }
              editedFiles.add(rel);
              editedCount += edits.length;
            }
          }
        case LspCreateFile(:final uri, :final overwrite, :final ignoreIfExists):
          final rel = resolveRel(uri)!;
          final abs = absoluteFilePath(root, rel);
          final err = await io.createFileAt(abs, overwrite: overwrite, ignoreIfExists: ignoreIfExists);
          if (err != null) return LspApplyEditResult.failed(err);
          if (overwrite) {
            final tab = sessions.findTab(rel, root: root);
            if (tab != null) {
              tab.controller.replaceAllText('');
              tab.diskText = '';
              tab.controller.markSaved();
            }
          }
          mutatedWorkspace = true;
        case LspRenameFile(:final oldUri, :final newUri, :final overwrite, :final ignoreIfExists):
          final oldRel = resolveRel(oldUri)!;
          final newRel = resolveRel(newUri)!;
          final from = absoluteFilePath(root, oldRel);
          final to = absoluteFilePath(root, newRel);
          final sameCaseInsensitive = from.toLowerCase() == to.toLowerCase();
          if (!sameCaseInsensitive && ignoreIfExists && !overwrite && (await io.fileExists(to) || await io.directoryExists(to))) {
            continue;
          }
          await sessions.saveAll();
          final err = await io.movePath(from, to, overwrite: overwrite);
          if (err != null) return LspApplyEditResult.failed(err);
          sessions.retargetPaths(root, from, to);
          editedFiles.add(newRel);
          mutatedWorkspace = true;
        case LspDeleteFile(:final uri, :final recursive, :final ignoreIfNotExists):
          final rel = resolveRel(uri)!;
          final abs = absoluteFilePath(root, rel);
          _closeMatchingTabs(root, abs);
          final err = await io.deletePath(abs, recursive: recursive, ignoreIfNotExists: ignoreIfNotExists);
          if (err != null) return LspApplyEditResult.failed(err);
          mutatedWorkspace = true;
      }
    }

    if (mutatedWorkspace) {
      await onWorkspaceMutated?.call();
    }
    return LspApplyEditResult.ok(editedFiles: editedFiles.length, editedCount: editedCount);
  }

  void _closeMatchingTabs(String root, String absTarget) {
    final toClose = <String>[];
    for (final path in sessions.openPaths) {
      if (sessions.isSpecialTab(path)) continue;
      final abs = absoluteFilePath(root, path);
      if (abs == absTarget || abs.startsWith('$absTarget/')) {
        toClose.add(path);
      }
    }
    for (final path in toClose) {
      sessions.closeTab(path, force: true);
    }
  }
}
