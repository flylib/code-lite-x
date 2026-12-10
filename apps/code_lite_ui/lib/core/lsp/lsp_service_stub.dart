// web 预览用的桩:与 lsp_service.dart 同名同签名。web 起不了语言服务端进程,
// 只提供降级能力:括号诊断 + 正则大纲;status 不报告任何服务端。

import 'dart:async';

import 'lsp_common.dart';

export 'lsp_common.dart'
    show
        LspDiagnosticsEvent,
        LspTextChange,
        LspLaunch,
        LspLaunchResolver,
        LspLocation,
        LspWorkspaceSymbol,
        LspRpcResult,
        LspPosition,
        LspRange,
        LspTextEdit,
        LspApplyEditResult,
        LspApplyEditHandler,
        LspDocumentChange,
        LspTextDocumentEdit,
        LspCreateFile,
        LspRenameFile,
        LspDeleteFile,
        LspWorkspaceEdit,
        LspHover,
        parseLspHover,
        LspCommand,
        LspCodeAction,
        parseLspCodeActions,
        LspPrepareRenameResult,
        LspRenameResult,
        LspCompletionItem,
        LspCompletionList,
        parseLspCompletionItem,
        parseLspCompletionList,
        validateAndSortTextEdits,
        applyTextEdits;

class LspService {
  LspService(
    this.root, {
    Map<String, List<String>>? serverOverrides,
    this.requestTimeout = const Duration(seconds: 10),
    this.initializeTimeout = const Duration(seconds: 30),
    this.jdtlsDataRoot,
    this.launchResolver,
    this.sharedLaunchResolver,
    this.disabled = false,
  });

  final bool disabled;

  final String? jdtlsDataRoot;
  final LspLaunchResolver? launchResolver;

  final String root;
  final Duration requestTimeout;
  final Duration initializeTimeout;

  static const int maxRestarts = 3;

  static const Duration hoverTimeout = Duration(seconds: 2);
  static const Duration definitionTimeout = Duration(seconds: 3);
  static const Duration codeActionTimeout = Duration(seconds: 5);
  static const Duration renameTimeout = Duration(seconds: 5);
  static const Duration formattingTimeout = Duration(seconds: 5);
  static const Duration referencesTimeout = Duration(seconds: 5);
  static const Duration executeCommandTimeout = Duration(seconds: 5);
  static const Duration completionTimeout = Duration(seconds: 3);
  static const Duration completionResolveTimeout = Duration(milliseconds: 500);

  LspApplyEditHandler? onApplyEdit;

  int? documentVersion(String relPath) => null;

  String? relPathFromUri(String uri) => null;

  bool hasReadyServerFor(String relPath) => false;

  final StreamController<LspDiagnosticsEvent> _events = StreamController<LspDiagnosticsEvent>.broadcast();
  final Set<String> _open = {};
  bool _disposed = false;

  Stream<LspDiagnosticsEvent> get diagnostics => _events.stream;

  static String? languageIdFor(String path) => lspLanguageIdFor(path);

  Future<void> didOpen(String relPath, String text) async {
    _open.add(relPath);
    _check(relPath, text);
  }

  Future<void> didChange(String relPath, String text) async {
    _open.add(relPath);
    _check(relPath, text);
  }

  Future<void> reloadServer(String group) async {}

  Future<void> reattachServer(String group) async {}

  void setActive(bool active) {}

  final LspLaunch? Function(String group, String dataRoot)? sharedLaunchResolver;

  static String? Function(String root)? shareKeyFor;
  static Duration idleTimeout = const Duration(minutes: 15);
  static Duration idleCheckInterval = const Duration(minutes: 1);

  /// web 没有语言服务器:返回 false,调用方改用整篇 [didChange]。
  Future<bool> didChangeIncremental(String relPath, List<LspTextChange> changes) async => false;

  Future<void> didClose(String relPath) async {
    if (_open.remove(relPath)) _emit(relPath, const []);
  }

  Future<List<Map<String, dynamic>>> documentSymbols(String relPath, String text) async {
    try {
      return lspRegexOutline(text, lspFallbackLanguageFor(relPath));
    } catch (_) {
      return <Map<String, dynamic>>[];
    }
  }

  Future<LspLocation?> definition(String relPath, String text, int line, int col) async => null;

  Future<LspHover?> hover(String relPath, String text, int line, int col) async => null;

  Future<List<LspCodeAction>> codeActions(
    String relPath,
    String text,
    LspRange range,
    List<Map<String, dynamic>> diagnostics,
  ) async =>
      const [];

  Future<LspCodeAction?> resolveCodeAction(String relPath, LspCodeAction action) async => null;

  Future<LspPrepareRenameResult> prepareRename(String relPath, String text, int line, int col) async =>
      const LspPrepareRenameResult(supported: false, canRename: false);

  Future<LspRenameResult> rename(String relPath, String text, int line, int col, String newName) async =>
      const LspRenameResult(unsupported: true);

  Future<List<LspTextEdit>?> formatting(String relPath, String text, {int tabSize = 4, bool insertSpaces = true}) async =>
      null;

  Future<List<LspTextEdit>?> rangeFormatting(
    String relPath,
    String text,
    LspRange range, {
    int tabSize = 4,
    bool insertSpaces = true,
  }) async =>
      null;

  Future<List<LspLocation>?> references(
    String relPath,
    String text,
    int line,
    int col, {
    bool includeDeclaration = false,
  }) async =>
      null;

  List<String> completionTriggerCharacters(String relPath) => const [];

  Future<LspCompletionList?> completion(
    String relPath,
    String text,
    int line,
    int col, {
    int triggerKind = 1,
    String? triggerCharacter,
  }) async =>
      null;

  Future<LspCompletionItem?> resolveCompletionItem(
    String relPath,
    LspCompletionItem item, {
    Duration? timeout,
  }) async =>
      null;

  Future<List<LspWorkspaceSymbol>> workspaceSymbols(String query) async => const [];

  Future<LspApplyEditResult?> executeCommand(
    String command,
    List<Object?>? arguments, {
    String? relPath,
    String? languageGroup,
  }) async =>
      null;

  Future<Map<String, dynamic>> status() async => {'servers': <Map<String, dynamic>>[]};

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _events.close();
  }

  void _check(String relPath, String text) {
    final lang = lspFallbackLanguageFor(relPath);
    if (lang == null) return;
    try {
      _emit(relPath, lspBracketDiagnostics(text, lang));
    } catch (_) {}
  }

  void _emit(String relPath, List<Map<String, dynamic>> diagnostics) {
    if (_disposed || _events.isClosed) return;
    _events.add(LspDiagnosticsEvent(relPath, diagnostics));
  }
}
