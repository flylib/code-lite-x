import 'dart:async';

import '../ffi/pty_frame.dart';
import '../fs/workspace_fs.dart' as fs;
import '../git/git.dart';
import '../github/github_service.dart';
import '../l10n/l10n.dart';
import '../lsp/lsp.dart';
// web 没有 dart:ffi —— 条件导入让 web 拿到桩(isAvailable 恒 false),
// 原生拿到真实的 FFI 绑定。两者类名与签名一致。
import '../ffi/codelite_bindings_stub.dart'
    if (dart.library.ffi) '../ffi/codelite_bindings.dart';

/// 界面访问底层能力的统一门面。Git、文件、搜索、LSP、编辑历史都已是纯 Dart;
/// 仍经由 Rust FFI 的只剩终端(PTY)。
class ApiClient {
  final CodeLiteBindings _ffi;

  /// 这个客户端自己拥有 [_ffi] 的 Rust 上下文:关闭时一并销毁(终端会话随之结束)。
  final bool _ownsFfi;

  /// 当前工作区根目录,以及挂在它上面的 Git 与语言服务器;切换项目时随 [openWorkspace] 一起更新。
  String _root;
  GitService _git;
  GitHubService _github;
  late LspService _lsp;
  StreamSubscription<LspDiagnosticsEvent>? _lspSub;
  final StreamController<LspDiagnosticsEvent> _lspEvents = StreamController.broadcast();
  final StreamController<String> _fileSaved = StreamController.broadcast();

  /// [ffi] 缺省用进程级单例(只有一个项目时那样就够了);同时打开多个项目时,
  /// 每个客户端传 `CodeLiteBindings.create()`,各有各的终端上下文。
  ApiClient({String initialRoot = '.', CodeLiteBindings? ffi, bool ownsFfi = false})
      : _ffi = ffi ?? CodeLiteBindings.instance,
        _ownsFfi = ownsFfi,
        _root = initialRoot,
        _git = GitService(initialRoot),
        _github = GitHubService(initialRoot) {
    _lsp = LspService(initialRoot, launchResolver: _launchFor, sharedLaunchResolver: _sharedLaunchFor)
      ..onApplyEdit = _handleApplyEdit;
    _ffi.initialize(initialRoot);
    _attachLsp();
  }

  bool get isFfiAvailable => _ffi.isAvailable;

  /// 当前工作区根目录(单独打开一个文件时是它所在的目录)。
  String get rootPath => _root;

  /// 单独打开的那个文件(绝对路径);打开的是目录时为 null。
  String? _singleFile;
  String? get singleFile => _singleFile;
  bool get isSingleFile => _singleFile != null;

  String get _singleName => _singleFile!.split('/').last;

  /// 插件提供的语言服务器启动方式(由 PluginManager 设置);语言服务器每次启动时查询。
  LspLaunchResolver? lspLaunchResolver;

  // 转发给当前的 resolver:之后再设置 / 更换 resolver 不必重建 LspService。
  LspLaunch? _launchFor(String group) => lspLaunchResolver?.call(group);

  /// 项目组共用的语言服务器怎么启动(由 PluginManager 设置):第二个参数决定缓存目录(一个组一份)。
  LspLaunch? Function(String group, String dataRoot)? lspSharedLaunchResolver;
  LspLaunch? _sharedLaunchFor(String group, String dataRoot) => lspSharedLaunchResolver?.call(group, dataRoot);

  /// 服务端发来 `workspace/applyEdit`(或客户端落地 `java.apply.workspaceEdit`)时的回调。
  LspApplyEditHandler? onLspApplyEdit;

  Future<LspApplyEditResult> _handleApplyEdit(Map<String, dynamic> edit, {String? label}) async {
    final handler = onLspApplyEdit;
    if (handler == null) {
      return LspApplyEditResult.failed(tr('未连接工作区编辑处理器', 'No workspace edit handler attached'));
    }
    return handler(edit, label: label);
  }

  bool _lspActive = true;

  /// 项目切到前台 / 后台:后台超过一段时间没回来,它的语言服务器会被停掉,切回来再起。
  void lspSetActive(bool active) {
    _lspActive = active;
    _lsp.setActive(active);
  }

  /// 项目换了项目组:离开原来共用的语言服务器,接入新组的。
  Future<void> lspReattachServer(String group) => _lsp.reattachServer(group);

  /// 插件装好 / 卸载之后,让对应分组的语言服务器按新的启动方式重启。
  Future<void> lspReloadServer(String group) => _lsp.reloadServer(group);

  /// GitHub Pull Requests(经本机 gh 命令行);随工作区切换。
  GitHubService get github => _github;

  /// 把 Rust Core 重新指向另一个工作区根目录(File → Open)。
  bool openWorkspace(String path) => _open(path, singleFile: null);

  /// 单独打开一个文件(File → Open 选的是文件):工作目录是它所在的目录(终端从这里开、Git 照常),
  /// 但不把这个目录当工程:不起语言服务器、不监视 / 不索引目录,文件树和搜索只有这一个文件。
  bool openSingleFile(String filePath) {
    final slash = filePath.lastIndexOf('/');
    final dir = slash > 0 ? filePath.substring(0, slash) : '/';
    return _open(dir, singleFile: filePath);
  }

  bool _open(String path, {required String? singleFile}) {
    _singleFile = singleFile;
    _root = path;
    _git = GitService(path);
    _github = GitHubService(path);
    // 旧项目的语言服务器在后台关掉,不阻塞切换。
    final oldLsp = _lsp;
    _lsp = LspService(path, launchResolver: _launchFor, sharedLaunchResolver: _sharedLaunchFor, disabled: singleFile != null)
      ..onApplyEdit = _handleApplyEdit
      ..setActive(_lspActive);
    _attachLsp();
    oldLsp.dispose();
    return _ffi.reinitialize(path);
  }


  /// Fetches the project workspace file tree(纯 Dart 扫描,后台 isolate)。
  /// 只有 web 预览(没有 dart:io)拿不到真实目录,用演示数据兜底。
  Future<Map<String, dynamic>> fetchWorkspaceTree() async {
    if (isSingleFile) return _singleFileTree();
    final tree = await fs.scanTree(_root);
    return tree.isNotEmpty ? tree : _fallbackWorkspace();
  }

  /// 单独打开的文件:文件树只有它(挂在它所在的目录下)。
  Map<String, dynamic> _singleFileTree() => {
        'path': _root,
        'name': _root.split('/').where((s) => s.isNotEmpty).lastOrNull ?? _root,
        'is_dir': true,
        'size_bytes': 0,
        'modified_ms': 0,
        'loaded': true,
        'children': [
          {'path': _singleFile, 'name': _singleName, 'is_dir': false, 'size_bytes': 0, 'modified_ms': 0, 'children': null},
        ],
      };

  /// 展开文件树里还没扫描到的深层目录(`loaded: false` 的节点)。
  Future<Map<String, dynamic>> listDirectory(String path) => fs.listDirectory(path);

  /// 读取文件内容(纯 Dart)。web 预览读不了磁盘,给出占位内容。
  Future<Map<String, dynamic>> fetchFile(String relativePath) async {
    final res = await fs.readTextFile(_root, relativePath);
    if (res['status'] == 'ok') return res;
    return {
      'path': relativePath,
      'content': '// CodeLiteX: ${res['error'] ?? 'unable to open file'}',
      'lines': 1,
      'status': 'error',
    };
  }

  /// 把编辑器里的文本写回磁盘(原子写入)。成功后经 [onFileSaved] 广播该路径。
  Future<Map<String, dynamic>> saveFile(String path, String content) async {
    final res = await fs.writeTextFile(_root, path, content);
    if (res['status'] == 'ok' && !_fileSaved.isClosed) _fileSaved.add(path);
    return res;
  }

  /// 有文件写回了磁盘(编辑器保存、差异视图「>>」恢复):Commit 窗的改动列表、
  /// 行号栏的改动标记据此刷新。参数是相对项目的路径。
  Stream<String> get onFileSaved => _fileSaved.stream;

  // ---------------------------------------------------------------------------
  // LSP:纯 Dart 客户端(LspService),按语言拉起 rust-analyzer / gopls / dart 等;
  // 没装语言服务器时用括号检查与正则大纲兜底。CodeGraph 已移除。
  // ---------------------------------------------------------------------------

  /// 所有语言服务器推送的诊断(路径为工作区相对路径)。切换项目后仍是同一个流。
  Stream<LspDiagnosticsEvent> get lspDiagnostics => _lspEvents.stream;

  Future<void> lspDidOpen(String path, String text) => _lsp.didOpen(path, text);

  Future<void> lspDidChange(String path, String text) => _lsp.didChange(path, text);

  /// 只把这段时间的改动发给语言服务器;文档没打开时返回 false(调用方改发全文)。
  Future<bool> lspDidChangeIncremental(String path, List<LspTextChange> changes) =>
      _lsp.didChangeIncremental(path, changes);

  Future<void> lspDidClose(String path) => _lsp.didClose(path);

  /// 结构大纲:LSP documentSymbol,拿不到时退回正则解析。
  Future<List<Map<String, dynamic>>> documentSymbols(String path, String text) => _lsp.documentSymbols(path, text);

  /// 跳到定义(语言服务器);[line] / [col] 从 0 起。没有服务端、定义在工作区外时为 null。
  Future<LspLocation?> lspDefinition(String path, String text, int line, int col) => _lsp.definition(path, text, line, col);

  /// 悬停文档(`textDocument/hover`);[line] / [col] 从 0 起。服务端未就绪或无文档返回 null。
  Future<LspHover?> lspHover(String path, String text, int line, int col) => _lsp.hover(path, text, line, col);

  /// 快速修复 / 意图操作(`textDocument/codeAction`)。
  Future<List<LspCodeAction>> lspCodeActions(
    String path,
    String text,
    LspRange range,
    List<Map<String, dynamic>> diagnostics,
  ) =>
      _lsp.codeActions(path, text, range, diagnostics);

  /// 延迟解析 CodeAction(`codeAction/resolve`)。
  Future<LspCodeAction?> lspResolveCodeAction(String path, LspCodeAction action) =>
      _lsp.resolveCodeAction(path, action);

  /// 探测符号是否可重命名(`textDocument/prepareRename`)。
  Future<LspPrepareRenameResult> lspPrepareRename(String path, String text, int line, int col) =>
      _lsp.prepareRename(path, text, line, col);

  /// 符号重命名(`textDocument/rename`)。
  Future<LspRenameResult> lspRename(String path, String text, int line, int col, String newName) =>
      _lsp.rename(path, text, line, col, newName);

  /// 整篇格式化(`textDocument/formatting`)。
  Future<List<LspTextEdit>?> lspFormatting(String path, String text, {int tabSize = 4, bool insertSpaces = true}) =>
      _lsp.formatting(path, text, tabSize: tabSize, insertSpaces: insertSpaces);

  /// 选区格式化(`textDocument/rangeFormatting`)。
  Future<List<LspTextEdit>?> lspRangeFormatting(
    String path,
    String text,
    LspRange range, {
    int tabSize = 4,
    bool insertSpaces = true,
  }) =>
      _lsp.rangeFormatting(path, text, range, tabSize: tabSize, insertSpaces: insertSpaces);

  /// 查找用法(`textDocument/references`)。
  Future<List<LspLocation>?> lspReferences(
    String path,
    String text,
    int line,
    int col, {
    bool includeDeclaration = false,
  }) =>
      _lsp.references(path, text, line, col, includeDeclaration: includeDeclaration);

  /// 服务端声明的代码补全触发字符(如 `.`、`::`、`->`、`@`)。
  List<String> lspCompletionTriggerCharacters(String path) => _lsp.completionTriggerCharacters(path);

  /// 代码补全(`textDocument/completion`)。
  Future<LspCompletionList?> lspCompletion(
    String path,
    String text,
    int line,
    int col, {
    int triggerKind = 1,
    String? triggerCharacter,
  }) =>
      _lsp.completion(path, text, line, col, triggerKind: triggerKind, triggerCharacter: triggerCharacter);

  /// 延迟解析补全项文档与 `additionalTextEdits`(`completionItem/resolve`)。
  Future<LspCompletionItem?> lspResolveCompletionItem(
    String path,
    LspCompletionItem item, {
    Duration? timeout,
  }) =>
      _lsp.resolveCompletionItem(path, item, timeout: timeout);

  /// 工作区符号(语言服务器的 workspace/symbol):Search Everywhere 的「类」「符号」用。
  Future<List<LspWorkspaceSymbol>> lspWorkspaceSymbols(String query) => _lsp.workspaceSymbols(query);

  /// 当前已同步给语言服务器的文档版本号(未打开返回 null)。
  int? lspDocumentVersion(String path) => _lsp.documentVersion(path);

  /// 服务端 URI → 工作区相对路径(工作区外返回 null)。
  String? lspRelPathFromUri(String uri) => _lsp.relPathFromUri(uri);

  /// 该文件对应的语言服务器是否可用(未降级)。
  bool hasReadyLspServerFor(String path) => _lsp.hasReadyServerFor(path);

  /// 执行 LSP 命令(`workspace/executeCommand`,含 jdtls 的 `java.apply.workspaceEdit`)。
  Future<LspApplyEditResult?> lspExecuteCommand(
    String command,
    List<Object?>? arguments, {
    String? path,
    String? languageGroup,
  }) =>
      _lsp.executeCommand(command, arguments, relPath: path, languageGroup: languageGroup);

  Future<Map<String, dynamic>> lspStatus() => _lsp.status();

  void _attachLsp() {
    _lspSub?.cancel();
    _lspSub = _lsp.diagnostics.listen(_lspEvents.add);
  }

  /// 关掉所有语言服务器进程(应用退出时调用)。
  Future<void> dispose() async {
    if (_ownsFfi) _ffi.dispose(); // 销毁 Rust 上下文:这个项目的终端会话都结束
    await _lspSub?.cancel();
    await _lsp.dispose();
    await _lspEvents.close();
    // 不等它:close 的 future 要等所有监听者收完事件,监听者已卸载时会一直挂着。
    unawaited(_fileSaved.close());
  }

  /// Searches the workspace(Rust 并行搜索,没有 Rust 库时纯 Dart 在后台 isolate,不卡界面)。
  /// 选项里有 `directory`(相对项目的目录)时只搜那个目录,结果路径仍然相对项目。
  Future<Map<String, dynamic>> searchWorkspace(String query, [Map<String, dynamic>? options]) async {
    final dir = _scopeDirectory(options);
    if (dir == null) return fs.searchWorkspace(_root, query, _scoped(options));
    final res = await fs.searchWorkspace('$_root/$dir', query, options);
    final matches = res['matches'];
    if (matches is! List) return res;
    return {
      ...res,
      'matches': [
        for (final m in matches) {...Map<String, dynamic>.from(m as Map), 'file_path': '$dir/${m['file_path']}'},
      ],
    };
  }

  /// 「目录」范围:相对项目的目录(单独打开的文件没有目录范围)。
  String? _scopeDirectory(Map<String, dynamic>? options) {
    final dir = (options?['directory'] as String?)?.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    return dir == null || dir.isEmpty || isSingleFile ? null : dir;
  }

  /// 单独打开的文件:搜索 / 替换只在这一个文件里。
  Map<String, dynamic>? _scoped(Map<String, dynamic>? options) => isSingleFile ? {...?options, 'only_file': _singleName} : options;

  /// Replaces occurrences across the workspace.
  Future<Map<String, dynamic>> replaceWorkspace(String query, String replacement, [Map<String, dynamic>? options]) {
    final dir = _scopeDirectory(options);
    return dir == null ? fs.replaceWorkspace(_root, query, replacement, _scoped(options)) : fs.replaceWorkspace('$_root/$dir', query, replacement, options);
  }

  /// Executes command in interactive PTY/terminal.
  Future<Map<String, dynamic>> terminalExec(String cmd, List<String> args) async {
    if (_ffi.isAvailable) {
      return _ffi.terminalExec(cmd, args);
    }
    return {'status': 'error', 'error': tr('FFI 不可用', 'FFI unavailable')};
  }

  // 交互式终端(PTY)。同步调用:都是内存操作,轮询频率下开销可忽略。
  // 没有 Rust Core(web 预览)时统一返回 error,终端视图据此显示不可用。
  Map<String, dynamic> ptyOpen(int rows, int cols) => _ffi.ptyOpen(rows, cols);
  Map<String, dynamic> ptyWrite(String id, String data) => _ffi.ptyWrite(id, data);
  Map<String, dynamic> ptyResize(String id, int rows, int cols) => _ffi.ptyResize(id, rows, cols);
  /// 开始监视项目目录(Rust:构建产物、.git 等的事件在 Rust 里就丢掉,顺带让文件清单实时更新)。
  /// 没有 Rust 库 / 系统不让监视时返回 false,调用方用 Dart 的监视。
  bool startWatching() => !isSingleFile && _ffi.watchStart(_root);

  /// 取走攒下的文件变化:`{"changed","created","removed","structure","overflow"}`(相对路径);没在监视时 null。
  Map<String, dynamic>? pollWatch() => _ffi.watchPoll(_root);

  /// 按文件名快速打开(Go to File):在 Rust 常驻的项目文件清单上模糊匹配,返回前 [limit] 个。
  /// `{"status":"ok","ready","files","generation","results":[{"path","score","indices"}]}`;
  /// 没有 Rust 库 / 库太旧时 `{"status":"error"}`。
  Map<String, dynamic> fileIndexQuery(String query, {int limit = 50}) => isSingleFile
      // 单独打开的文件:不给它所在的目录建清单
      ? const {'status': 'ok', 'ready': true, 'files': 0, 'generation': 0, 'results': []}
      : _ffi.indexQuery(_root, query, limit) ?? {'status': 'error', 'error': tr('文件索引不可用(需要 Rust 库)', 'The file index is unavailable (requires the Rust library)')};

  /// 后台重新扫一遍项目文件清单(打开 Go to File 时调,新建 / 删掉的文件跟上)。
  void fileIndexRefresh() {
    if (!isSingleFile) _ffi.indexRefresh(_root);
  }

  /// 一帧终端画面:二进制、只带和上一帧不同的行(Rust `encode_frame`)。
  /// Rust 库太旧没有这个接口时,用 JSON 整屏快照代替。
  PtyFrame ptyFrame(String id, {int sinceSeq = -1, int scrollback = 0}) =>
      _ffi.ptyFrame(id, sinceSeq: sinceSeq, scrollback: scrollback) ??
      PtyFrame.fromSnapshot(ptySnapshot(id, sinceSeq: sinceSeq, scrollback: scrollback));

  Map<String, dynamic> ptySnapshot(String id, {int sinceSeq = -1, int scrollback = 0}) =>
      _ffi.ptySnapshot(id, sinceSeq: sinceSeq, scrollback: scrollback);
  Map<String, dynamic> ptyClose(String id) => _ffi.ptyClose(id);

  // ---------------------------------------------------------------------------
  // Git:纯 Dart 实现(GitService 调用系统 git 命令行),不再经过 Rust FFI。
  // ---------------------------------------------------------------------------

  /// Git Log 工具窗的所有读写操作。返回 `{"status":"ok", ...}` 或 `{"status":"error","error":...}`。
  /// git 进程本身是异步的,慢操作(push、rebase)也不会卡界面。
  Future<Map<String, dynamic>> gitCall(String method, [Map<String, dynamic> params = const {}]) =>
      _git.call(method, params);

  /// HEAD 文件内容;变了说明别处(终端)切了分支。不起进程,可高频调用。
  Future<String> gitHeadFingerprint() => _git.headFingerprint();

  /// Retrieves Git status (branch, staged/unstaged changes).
  Future<Map<String, dynamic>> getGitStatus() => _git.status();

  /// Computes Git diff for a file.
  Future<Map<String, dynamic>> getGitDiff({String? filePath, bool staged = false}) =>
      _git.diff(path: filePath, staged: staged);

  /// Stages a file for commit.
  Future<Map<String, dynamic>> gitStage(String filePath) => _git.stage(filePath);

  /// Unstages a file.
  Future<Map<String, dynamic>> gitUnstage(String filePath) => _git.unstage(filePath);

  /// Commits staged changes with message.
  Future<Map<String, dynamic>> gitCommit(String message, {bool amend = false}) => _git.commit(message, amend: amend);

  /// Retrieves diff hunks (added, modified, deleted) for a file (editor Git gutter).
  Future<List<Map<String, dynamic>>> gitFileDiffHunks(String filePath) async {
    final res = await _git.fileDiffHunks(filePath);
    if (res['status'] == 'ok' && res['hunks'] is List) {
      return (res['hunks'] as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
    }
    return const [];
  }

  /// Retrieves strongly typed Git diff hunks for a file.
  Future<List<GitLineDiff>> getGitLineDiffs(String filePath) async {
    final raw = await gitFileDiffHunks(filePath);
    return raw.map((m) => GitLineDiff.fromJson(m)).toList();
  }

  /// Reverts changes in working tree for a specific file.
  Future<Map<String, dynamic>> gitRevertFile(String filePath) => _git.revertFile(filePath);

  Map<String, dynamic> _fallbackWorkspace() {
    return {
      'name': 'code-lite-x',
      'is_dir': true,
      'children': [
        {
          'name': 'crates',
          'is_dir': true,
          'children': [
            {
              'name': 'code-lite-core',
              'is_dir': true,
              'children': [
                {'name': 'buffer.rs', 'is_dir': false, 'path': 'crates/code-lite-core/src/buffer.rs'},
                {'name': 'cursor.rs', 'is_dir': false, 'path': 'crates/code-lite-core/src/cursor.rs'},
                {'name': 'history.rs', 'is_dir': false, 'path': 'crates/code-lite-core/src/history.rs'},
              ]
            },
            {
              'name': 'code-lite-ffi',
              'is_dir': true,
              'children': [
                {'name': 'lib.rs', 'is_dir': false, 'path': 'crates/code-lite-ffi/src/lib.rs'},
              ]
            },
            {
              'name': 'code-lite-storage',
              'is_dir': true,
              'children': [
                {'name': 'op_store.rs', 'is_dir': false, 'path': 'crates/code-lite-storage/src/op_store.rs'},
                {'name': 'graph_store.rs', 'is_dir': false, 'path': 'crates/code-lite-storage/src/graph_store.rs'},
              ]
            }
          ]
        },
        {'name': 'Cargo.toml', 'is_dir': false, 'path': 'Cargo.toml'},
        {'name': 'README.md', 'is_dir': false, 'path': 'README.md'}
      ]
    };
  }

}


/// Diff hunk kind in Git Gutter (Phase 8.3).
enum DiffHunkKind {
  added,
  modified,
  deleted,
}

/// A line diff item representing an added, modified, or deleted hunk in a file.
class GitLineDiff {
  final int line;
  final DiffHunkKind kind;
  final String originalContent;
  final String newContent;

  const GitLineDiff({
    required this.line,
    required this.kind,
    this.originalContent = '',
    this.newContent = '',
  });

  factory GitLineDiff.fromJson(Map<String, dynamic> json) {
    final kindStr = (json['kind'] as String?)?.toLowerCase() ?? 'modified';
    final kind = kindStr == 'added'
        ? DiffHunkKind.added
        : (kindStr == 'deleted' ? DiffHunkKind.deleted : DiffHunkKind.modified);
    return GitLineDiff(
      line: (json['line'] as num?)?.toInt() ?? 1,
      kind: kind,
      originalContent: (json['original_content'] as String?) ?? '',
      newContent: (json['new_content'] as String?) ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
    'line': line,
    'kind': kind.name,
    'original_content': originalContent,
    'new_content': newContent,
  };
}

