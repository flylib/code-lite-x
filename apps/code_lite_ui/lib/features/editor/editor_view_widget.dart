import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:flutter/services.dart';

import '../../core/build_tools/makefile.dart' show isMakefileName, parseMakeTargets;
import '../project_explorer/project_explorer_widget.dart' show fileTypeIconWidget;
import 'blame.dart';
import 'context_menu_region.dart';
import 'editor_appearance.dart';
import '../../core/client/api_client.dart';
import '../../core/lsp/lsp.dart' show LspCompletionItem, LspHover, LspPosition, LspRange, LspTextEdit;
import '../../core/theme/app_icons.dart';
import '../../core/theme/intellij_theme.dart';
import 'code_editor_controller.dart';
import 'completion_popup.dart';
import 'completion_snippet.dart';
import 'editor_session_manager.dart';
import 'find_bar.dart';
import 'folding.dart';
import 'go_to_line_dialog.dart';
import 'goto_declaration.dart' show identifierAt;
import '../../core/keymap/keymap.dart';
import 'ime_text_input_client.dart';
import 'lsp_overlay.dart';
import 'markdown/markdown_links.dart';
import 'markdown/markdown_preview.dart';
import 'visible_lines.dart';
import 'syntax/document_highlighter.dart';
import 'syntax/language.dart';
import 'syntax/languages.dart';
import '../notifications/notifications.dart';
import '../../core/l10n/l10n.dart';

/// 差异标签的 id 前缀:`diff:<相对仓库根的路径>`。
const String diffTabPrefix = 'diff:';

/// Pull Request 的差异标签(`prdiff:<号>`)与 Timeline 标签(`prtl:<号>`)。
const String prDiffTabPrefix = 'prdiff:';
const String prTimelineTabPrefix = 'prtl:';

/// 不对应文件的特殊标签(内容由 [EditorViewWidget.specialTabBuilder] 提供)。
bool isSpecialTabId(String id) =>
    id.startsWith(diffTabPrefix) || id.startsWith(prDiffTabPrefix) || id.startsWith(prTimelineTabPrefix);

class EditorViewWidget extends StatefulWidget {
  /// 测试用:标签栏构建次数(验证按键不重建标签栏)。
  @visibleForTesting
  static int debugTabBarBuilds = 0;

  final List<String> openTabs;
  final String activeFile;
  final String codeContent;
  final String? activeSymbol;
  final List<EditorDiagnostic> diagnostics;
  final ValueChanged<String> onSelectTab;
  final ValueChanged<String> onCloseTab;
  /// 文本变了。传了它就会在每次按键时拼一次全文,大文件里能不传就不传。
  final ValueChanged<String>? onCodeChanged;

  final CodeEditorController? controller;
  final ScrollController? verticalScroll;
  final ScrollController? horizontalScroll;
  final VoidCallback? onSave;
  final bool Function(String path)? isTabDirty;
  final ApiClient? apiClient;

  // Phase 8.3 Additions: Split Pane & Tabs & Git Gutter
  final SplitDirection splitDirection;
  final EditorTabState? secondaryTab;
  final ValueChanged<SplitDirection>? onSplitChange;
  final VoidCallback? onCloseSplit;
  final void Function(int oldIndex, int newIndex)? onReorderTabs;
  final VoidCallback? onCloseActiveTab;
  final ValueChanged<String>? onSelectSecondaryTab;
  final ValueChanged<String>? onRevertFile;

  /// 当前快捷键表(用户在 Keymap 里改过的);为 null 时按默认键位。
  final KeymapStore? keymap;

  /// 面包屑的根:当前项目目录名。没打开项目时为空,不显示根节点。
  final String projectName;

  /// 编辑器外观(行号 / 缩进参考线 / 面包屑 / blame 显示项),所有标签共用。
  final EditorAppearance? appearance;

  /// Blame 菜单的 Show in File History:打开 Git Log 并按文件筛选、选中该提交。
  final void Function(String hash, String path)? onShowInHistory;

  /// 复制引用(⌥⇧⌘C / 右键 ▸ 复制/粘贴特殊 ▸ 复制引用):[path] 是这个面板的文件,光标在 [controller] 里。
  final void Function(String path, CodeEditorController controller)? onCopyReference;

  /// 转到声明(⌘B / ⌘+单击):[path] 是这个面板的文件,光标在 [controller] 里。
  final void Function(String path, CodeEditorController controller)? onGotoDeclaration;

  /// 显示用法(⌥⌘F7 / Ctrl+Alt+F7):[path] 是这个面板的文件,光标在 [controller] 里。
  final void Function(String path, CodeEditorController controller)? onShowUsages;

  /// 悬停文档(`textDocument/hover` / F1 快速文档):服务端没起来或没有文档返回 null。
  final Future<LspHover?> Function(String path, CodeEditorController controller, int line, int col)? onHover;

  /// ⌘+悬停预探测:[line]:[col] 上的标识符是否可以跳到声明(用于画下划线与手形光标)。
  final Future<bool> Function(String path, CodeEditorController controller, int line, int col)? onCheckDeclaration;

  /// 快速修复 / 意图操作(⌥⏎ 或悬停浮层「更多操作…」)。
  final Future<void> Function(
    String path,
    CodeEditorController controller,
    List<EditorDiagnostic> diagnostics,
    Offset anchorGlobal, {
    int? line,
    int? col,
  })? onShowCodeActions;

  /// 重命名符号(⇧F6,只在编辑器有焦点时触发;文件树有焦点时仍是改文件名)。
  final Future<void> Function(String path, CodeEditorController controller)? onRenameSymbol;

  /// 重新格式化代码(⌥⌘L / Ctrl+Alt+L,有选区格式化选区,否则整篇格式化)。
  final Future<void> Function(String path, CodeEditorController controller)? onReformatCode;

  /// 代码补全数据源(自动触发 + ⌃Space / ⌥⎋ 手动触发);为 null 时不弹补全。
  final EditorCompletionProvider? completionProvider;

  /// 自动补全打字防抖(默认 120ms,测试里可调短)。
  final Duration completionDebounce;

  /// 鼠标悬停触发文档的停顿时间(默认 500ms,测试里可调短)。
  final Duration hoverDelay;

  /// 按住 ⌘ 鼠标滑过时触发可跳探测的防抖时间(默认 150ms)。
  final Duration cmdHoverDelay;

  /// 光标要跳远了(⌘L 转到行):记下现在的位置,⌘[ 能回来。
  final VoidCallback? onBeforeJump;

  /// 非文件标签(比如 `diff:路径` 的「Commit: 文件名」差异视图)的内容。返回 null 表示按普通文件处理。
  final Widget? Function(String tabId)? specialTabBuilder;

  /// 特殊标签的标题(如 PR Timeline 显示「PR 标题 #号」);返回 null 用默认标题。
  final String? Function(String tabId)? specialTabTitle;

  /// 标签栏与编辑区之间的提示条(比如「安装 Java 插件」);只对普通文件标签显示。
  final Widget? Function(String filePath)? bannerBuilder;

  /// Markdown 预览里点了指向本地文件的链接:在编辑器里打开它(绝对路径)。
  final ValueChanged<String>? onOpenFile;

  /// Makefile 行号栏的 ▶(同 IntelliJ):运行 [filePath] 里的目标。为 null 时不显示。
  final void Function(String filePath, String target)? onRunMakeTarget;

  /// 预览用到的系统能力(测试里替换)。
  final MarkdownEnv markdownEnv;

  /// 编辑区右上角浮着的按钮(HTML 文件的「用浏览器打开」);返回 null 不显示。每个面板按自己的文件问一次。
  final Widget? Function(String filePath)? paneActionsBuilder;

  const EditorViewWidget({
    super.key,
    this.projectName = '',
    this.appearance,
    this.onShowInHistory,
    this.onCopyReference,
    this.onGotoDeclaration,
    this.onShowUsages,
    this.onHover,
    this.onCheckDeclaration,
    this.onShowCodeActions,
    this.onRenameSymbol,
    this.onReformatCode,
    this.completionProvider,
    this.completionDebounce = const Duration(milliseconds: 120),
    this.hoverDelay = const Duration(milliseconds: 500),
    this.cmdHoverDelay = const Duration(milliseconds: 150),
    this.onBeforeJump,
    this.specialTabBuilder,
    this.specialTabTitle,
    this.bannerBuilder,
    this.paneActionsBuilder,
    this.onOpenFile,
    this.onRunMakeTarget,
    this.markdownEnv = const MarkdownEnv(),
    required this.openTabs,
    required this.activeFile,
    required this.codeContent,
    this.activeSymbol,
    this.diagnostics = const [],
    required this.onSelectTab,
    required this.onCloseTab,
    this.onCodeChanged,
    this.controller,
    this.verticalScroll,
    this.horizontalScroll,
    this.onSave,
    this.isTabDirty,
    this.apiClient,
    this.splitDirection = SplitDirection.none,
    this.secondaryTab,
    this.onSplitChange,
    this.onCloseSplit,
    this.onReorderTabs,
    this.onCloseActiveTab,
    this.onSelectSecondaryTab,
    this.onRevertFile,
    this.keymap,
  });

  @override
  State<EditorViewWidget> createState() => _EditorViewWidgetState();
}

class _EditorViewWidgetState extends State<EditorViewWidget> with WidgetsBindingObserver {
  late CodeEditorController _controller;
  bool _ownsController = false;

  late ScrollController _verticalScroll;
  bool _ownsVerticalScroll = false;

  late ScrollController _horizontalScroll;
  bool _ownsHorizontalScroll = false;

  final FocusNode _focusNode = FocusNode();
  late ImeTextInputBridge _imeBridge;

  final FocusNode _secondaryFocusNode = FocusNode();
  ImeTextInputBridge? _secondaryImeBridge;

  double _charWidth = 7.2;

  /// 代码行的文字样式:渲染与测量必须用同一个,光标 / 选区 / 点击才能对齐字形。字号来自设置。
  TextStyle get _codeStyle => TextStyle(
        fontSize: _appearance.fontSize,
        height: IntelliJMetrics.codeLineHeight,
        fontFamily: IntelliJMetrics.codeFontFamily,
        fontFamilyFallback: IntelliJMetrics.codeFontFallback,
      );

  /// 代码区内边距(点击坐标要先减掉它)。
  static const double _padH = 12, _padV = 8;

  /// 行高:随字号变化(12 号字 → 20px)。
  double get _lineHeight => _appearance.lineHeight;

  /// 上次测量字宽时的字号;字号变了要重新测量,并作废按旧字号排好的行。
  double _measuredFontSize = 0;

  /// 当前是 Markdown 文件、而且选的是「只看预览」:编辑器不显示,也不能接收输入。
  bool get _previewOnly =>
      _appearance.markdownMode == MarkdownViewMode.preview &&
      isMarkdownFile(widget.activeFile) &&
      !isSpecialTabId(widget.activeFile) &&
      !(widget.splitDirection != SplitDirection.none && widget.secondaryTab != null);

  /// 预览模式下断开输入法(否则敲键盘会改到看不见的文档),切回来再接上。
  void _syncImeForMode() {
    if (_previewOnly) {
      _imeBridge.detach();
    } else if (_focusNode.hasFocus) {
      _imeBridge.attach();
    }
  }

  late MarkdownViewMode _lastMarkdownMode; // initState 里赋值:late 初始化器是第一次读取时才跑,那时已经是新值了

  void _onAppearanceChanged() {
    if (mounted && _lastMarkdownMode != _appearance.markdownMode) {
      _lastMarkdownMode = _appearance.markdownMode;
      setState(() {}); // Markdown 显示方式变了
      _syncImeForMode();
    }
    if (_appearance.fontSize == _measuredFontSize) return;
    _measureCharWidth();
    for (final p in _linePainters.values) {
      p.dispose();
    }
    _linePainters.clear();
  }

  /// 行文本 → 排好版的 TextPainter(LRU)。光标、选区、点击定位都按真实字形宽度测量,
  /// 中文等全角字符、Tab、回退字体都不会再让光标和插入点错位。
  final Map<String, TextPainter> _linePainters = {};

  List<GitLineDiff> _diffHunks = [];
  GitLineDiff? _activeHunkOverlay;

  late final EditorAppearance _appearance = widget.appearance ?? EditorAppearance();

  /// 打开了 blame 注释的编辑器(按 controller 区分:分屏两侧各自开关)。
  final Map<CodeEditorController, _BlameSession> _blame = {};

  /// 代码区容器的 key(主/副窗格各一个),用于把行/列坐标转成屏幕坐标放浮层。
  final GlobalKey _primaryCodeKey = GlobalKey();
  final GlobalKey _secondaryCodeKey = GlobalKey();

  // ---------------------------------------------------------------------------
  // 悬停文档(500ms / F1)与 ⌘+悬停下划线(150ms)
  // ---------------------------------------------------------------------------
  Timer? _hoverTimer;
  Timer? _hoverDismissTimer;
  int _hoverSerial = 0;
  OverlayEntry? _hoverOverlay;
  bool _pointerInHoverPopup = false;
  ({CodeEditorController controller, int version, int line, int start, int end})? _hoverAnchorKey;

  Timer? _cmdHoverTimer;
  int _cmdHoverSerial = 0;
  ({CodeEditorController controller, int line, int start, int end})? _cmdHoverLink;
  ({CodeEditorController controller, int version, int line, int start, int end})? _cmdHoverPending;
  ({CodeEditorController controller, int version, int line, int start, int end, bool navigable})? _cmdHoverCache;
  ({
    CodeEditorController controller,
    String filePath,
    Offset localPos,
    Offset globalPos,
    DocumentHighlighter highlighter,
    List<EditorDiagnostic> diagnostics,
  })? _lastPointer;

  // ---------------------------------------------------------------------------
  // 代码补全(自动触发 / ⌃Space / 本地过滤 / isIncomplete / resolve / snippet)
  // ---------------------------------------------------------------------------
  OverlayEntry? _completionOverlay;
  CodeEditorController? _completionController;
  String? _completionPath;
  bool _completionIsPrimary = true;
  int _completionLine = 0;
  int _completionStartCol = 0;
  List<LspCompletionItem> _completionRawItems = const [];
  List<CompletionMatch> _completionMatches = const [];
  bool _completionIncomplete = false;
  int _completionSelected = 0;
  String? _completionResolvedDoc;
  bool _completionShowDocs = true;
  Timer? _completionTriggerTimer;
  Timer? _completionDocTimer;
  int _completionSerial = 0;
  int _completionDocSerial = 0;
  bool _applyingCompletion = false;

  /// 正在进行的 snippet 占位符跳转会话(Tab / Shift+Tab 跳占位符,Esc / 移出退出)。
  SnippetSession? _snippetSession;
  CodeEditorController? _snippetController;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_onGlobalKeyEvent);
    _initController();
    _initScrollControllers();
    _measureCharWidth();
    _lastMarkdownMode = _appearance.markdownMode;
    _appearance.addListener(_onAppearanceChanged);

    _imeBridge = ImeTextInputBridge(
      controller: _controller,
      focusNode: _focusNode,
      onNewline: () => _handleImeNewline(_controller),
    );

    // 只在焦点就在编辑器本身时挂输入法:焦点在里面的查找框上时(hasFocus 仍为真)要让给查找框
    _focusNode.addListener(() {
      if (_focusNode.hasPrimaryFocus) {
        if (!_previewOnly) _imeBridge.attach();
      } else {
        _imeBridge.detach();
        if (_completionController == _controller) _dismissCompletion();
      }
    });

    _initSecondaryBridge();
    _fetchDiffHunks();
    // 保存后行号栏的改动标记(相对 HEAD)要跟着更新。
    _savedSub = widget.apiClient?.onFileSaved.listen((path) {
      if (path == widget.activeFile) _fetchDiffHunks();
    });
  }

  StreamSubscription<String>? _savedSub;

  void _initSecondaryBridge() {
    if (widget.secondaryTab != null) {
      final secCtrl = widget.secondaryTab!.controller;
      _secondaryImeBridge = ImeTextInputBridge(
        controller: secCtrl,
        focusNode: _secondaryFocusNode,
        onNewline: () => _handleImeNewline(secCtrl),
      );
      _secondaryFocusNode.addListener(() {
        if (_secondaryFocusNode.hasPrimaryFocus) {
          _secondaryImeBridge?.attach();
        } else {
          _secondaryImeBridge?.detach();
          if (_completionController == secCtrl) _dismissCompletion();
        }
      });
    }
  }

  void _fetchDiffHunks() async {
    final client = widget.apiClient;
    if (client == null) return;
    try {
      final hunks = await client.getGitLineDiffs(widget.activeFile);
      if (mounted) {
        setState(() {
          _diffHunks = hunks;
        });
      }
    } catch (_) {}
  }

  void _initController() {
    if (widget.controller != null) {
      _controller = widget.controller!;
      _ownsController = false;
    } else {
      _controller = CodeEditorController(initialText: widget.codeContent);
      _ownsController = true;
    }

    _controller.addTextListener(_onControllerText);
    _controller.addChangeListener(_onPrimaryEdit);
  }

  void _onPrimaryEdit(EditorTextChange change) => _onEditorTextChange(_controller, widget.activeFile, change, isPrimary: true);

  bool _handleImeNewline(CodeEditorController controller) {
    if (_completionOverlay != null && _completionController == controller && _completionMatches.isNotEmpty) {
      unawaited(_acceptCompletion(replaceMode: false));
      return true;
    }
    return false;
  }

  static bool _isAsciiIdentChar(int c) =>
      (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95 || c == 36;

  static bool _isAsciiIdentStart(int c) => (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36;

  void _clearSnippet() {
    _snippetSession = null;
    _snippetController = null;
  }

  void _dismissCompletion() {
    _completionTriggerTimer?.cancel();
    _completionTriggerTimer = null;
    _completionDocTimer?.cancel();
    _completionDocTimer = null;
    _completionSerial++;
    _completionDocSerial++;
    _completionOverlay?.remove();
    _completionOverlay = null;
    _completionController = null;
    _completionPath = null;
    _completionRawItems = const [];
    _completionMatches = const [];
    _completionIncomplete = false;
    _completionSelected = 0;
    _completionResolvedDoc = null;
  }

  void _onEditorTextChange(CodeEditorController controller, String filePath, EditorTextChange change, {required bool isPrimary}) {
    // 1. 维护 snippet 占位符偏移
    if (_snippetSession != null && _snippetController == controller) {
      if (change.reset) {
        _clearSnippet();
      } else {
        final startOff = controller.offsetOf(change.start);
        final removedLen = change.start.line == change.end.line ? (change.end.col - change.start.col) : 0;
        _snippetSession!.onEdit(startOff, startOff + removedLen, change.text.length);
      }
    }

    if (_applyingCompletion) return;

    // 2. 中文 / 日文输入法正在组字:立即关闭并不触发补全
    if (controller.composingRange.isValid && !controller.composingRange.isCollapsed) {
      _dismissCompletion();
      return;
    }

    // 多行改动 / 重置文档:关闭补全
    if (change.reset || change.text.contains('\n') || change.start.line != change.end.line) {
      _dismissCompletion();
      return;
    }

    // 需要等本次 _edit 把光标更新完毕后再读光标和当前行文字
    scheduleMicrotask(() {
      if (!mounted || controller.isDisposed || _applyingCompletion) return;
      if (controller.composingRange.isValid && !controller.composingRange.isCollapsed) {
        _dismissCompletion();
        return;
      }
      _afterEditForCompletion(controller, filePath, change, isPrimary: isPrimary);
    });
  }

  void _afterEditForCompletion(CodeEditorController controller, String filePath, EditorTextChange change, {required bool isPrimary}) {
    final provider = widget.completionProvider;
    if (provider == null) return;
    final pos = controller.cursorPosition;
    final lines = controller.lines;
    if (pos.line < 0 || pos.line >= lines.length) {
      _dismissCompletion();
      return;
    }
    final lineText = lines[pos.line];
    final col = pos.col.clamp(0, lineText.length);

    // A. 补全浮层已开着:先本地即时过滤;若是 isIncomplete 再防抖重拉
    if (_completionOverlay != null && _completionController == controller) {
      if (pos.line != _completionLine || col < _completionStartCol) {
        _dismissCompletion();
        return;
      }
      final query = lineText.substring(_completionStartCol, col);
      final trig = change.text.isNotEmpty ? _matchingTrigger(provider.triggerCharacters(filePath), lineText, col) : null;
      if (trig != null) {
        _triggerCompletionNow(controller, filePath, isPrimary: isPrimary, triggerKind: 2, triggerCharacter: trig);
        return;
      }
      if (query.isNotEmpty && !query.codeUnits.every(_isAsciiIdentChar)) {
        _dismissCompletion();
        return;
      }
      _completionMatches = filterAndRankCompletions(_completionRawItems, query);
      _completionSelected = 0;
      _completionResolvedDoc = null;
      if (_completionMatches.isEmpty && !_completionIncomplete) {
        _dismissCompletion();
        return;
      }
      if (_completionMatches.isEmpty) {
        _completionOverlay?.remove();
        _completionOverlay = null;
      } else {
        _rebuildCompletionOverlay();
        _scheduleCompletionDocResolve();
      }
      if (_completionIncomplete) {
        _completionTriggerTimer?.cancel();
        _completionTriggerTimer = Timer(const Duration(milliseconds: 150), () {
          if (mounted && !controller.isDisposed && _completionController == controller) {
            _triggerCompletionNow(controller, filePath, isPrimary: isPrimary, triggerKind: 3);
          }
        });
      }
      return;
    }

    // B. 补全浮层未开:有就绪语言服务器时自动触发
    if (!provider.hasServer(filePath)) return;
    if (change.text.isEmpty) return;

    final triggers = provider.triggerCharacters(filePath);
    final trig = _matchingTrigger(triggers, lineText, col);
    if (trig != null) {
      _completionTriggerTimer?.cancel();
      _triggerCompletionNow(controller, filePath, isPrimary: isPrimary, triggerKind: 2, triggerCharacter: trig);
      return;
    }

    // 输入 ASCII 标识符字符:120ms 防抖自动弹出
    if (change.text.length == 1 && _isAsciiIdentChar(change.text.codeUnitAt(0))) {
      final wordStart = _wordStartBefore(lineText, col);
      if (wordStart < col && _isAsciiIdentStart(lineText.codeUnitAt(wordStart))) {
        _completionTriggerTimer?.cancel();
        _completionTriggerTimer = Timer(widget.completionDebounce, () {
          if (!mounted || controller.isDisposed) return;
          if (controller.composingRange.isValid && !controller.composingRange.isCollapsed) return;
          _triggerCompletionNow(controller, filePath, isPrimary: isPrimary, triggerKind: 1);
        });
      }
    }
  }

  String? _matchingTrigger(List<String> triggers, String lineText, int col) {
    final before = lineText.substring(0, col);
    for (final t in triggers) {
      if (t.isNotEmpty && before.endsWith(t)) return t;
    }
    return null;
  }

  int _wordStartBefore(String lineText, int col) {
    var s = col.clamp(0, lineText.length);
    while (s > 0 && _isAsciiIdentChar(lineText.codeUnitAt(s - 1))) {
      s--;
    }
    return s;
  }

  int _wordEndAfter(String lineText, int col) {
    var e = col.clamp(0, lineText.length);
    while (e < lineText.length && _isAsciiIdentChar(lineText.codeUnitAt(e))) {
      e++;
    }
    return e;
  }

  void _triggerManualCompletion(CodeEditorController controller, String filePath, {required bool isPrimary}) {
    final provider = widget.completionProvider;
    if (provider == null || !provider.hasServer(filePath)) {
      showNotice(context, tr('代码补全需要语言服务器', 'Code completion requires a language server'));
      return;
    }
    _dismissHoverPopup();
    _completionTriggerTimer?.cancel();
    _triggerCompletionNow(controller, filePath, isPrimary: isPrimary, triggerKind: 1, manual: true);
  }

  Future<void> _triggerCompletionNow(
    CodeEditorController controller,
    String filePath, {
    required bool isPrimary,
    required int triggerKind,
    String? triggerCharacter,
    bool manual = false,
  }) async {
    final provider = widget.completionProvider;
    if (provider == null || !provider.hasServer(filePath)) return;
    if (controller.composingRange.isValid && !controller.composingRange.isCollapsed) return;

    final serial = ++_completionSerial;
    final startVersion = controller.version;
    final pos = controller.cursorPosition;
    final lines = controller.lines;
    if (pos.line < 0 || pos.line >= lines.length) return;
    final lineText = lines[pos.line];
    final col = pos.col.clamp(0, lineText.length);
    final startCol = triggerKind == 2 ? col : _wordStartBefore(lineText, col);

    final list = await provider.request(
      filePath,
      controller,
      pos.line,
      col,
      triggerKind: triggerKind,
      triggerCharacter: triggerCharacter,
    );
    if (!mounted || serial != _completionSerial || controller.isDisposed) return;
    if (controller.composingRange.isValid && !controller.composingRange.isCollapsed) {
      _dismissCompletion();
      return;
    }
    final curPos = controller.cursorPosition;
    if (curPos.line != pos.line || curPos.col < startCol) {
      _dismissCompletion();
      return;
    }
    if (controller.version != startVersion && curPos.col < col) {
      _dismissCompletion();
      return;
    }
    final curLine = controller.lines[curPos.line];
    final curQuery = curLine.substring(startCol, curPos.col.clamp(startCol, curLine.length));
    if (curQuery.isNotEmpty && !curQuery.codeUnits.every(_isAsciiIdentChar)) {
      _dismissCompletion();
      return;
    }

    if (list == null || list.items.isEmpty) {
      _dismissCompletion();
      if (manual) showNotice(context, tr('没有建议', 'No suggestions'));
      return;
    }

    final ranked = filterAndRankCompletions(list.items, curQuery);
    if (ranked.isEmpty) {
      _dismissCompletion();
      if (manual) showNotice(context, tr('没有建议', 'No suggestions'));
      return;
    }

    _completionController = controller;
    _completionPath = filePath;
    _completionIsPrimary = isPrimary;
    _completionLine = pos.line;
    _completionStartCol = startCol;
    _completionRawItems = list.items;
    _completionMatches = ranked;
    _completionIncomplete = list.isIncomplete;
    _completionSelected = 0;
    _completionResolvedDoc = null;
    _dismissHoverPopup();
    _rebuildCompletionOverlay();
    _scheduleCompletionDocResolve();
  }

  void _rebuildCompletionOverlay() {
    final controller = _completionController;
    final filePath = _completionPath;
    if (controller == null || filePath == null || _completionMatches.isEmpty) {
      _completionOverlay?.remove();
      _completionOverlay = null;
      return;
    }
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;

    final anchor = _caretAnchorGlobal(
      controller,
      filePath,
      isPrimary: _completionIsPrimary,
      atLine: _completionLine,
      atCol: _completionStartCol,
    );
    final screen = MediaQuery.sizeOf(context);
    final sel = _completionSelected.clamp(0, _completionMatches.length - 1);
    final selectedItem = _completionMatches[sel].item;
    final doc = _completionResolvedDoc ?? selectedItem.documentation;
    final hasDoc = _completionShowDocs && doc != null && doc.trim().isNotEmpty;
    final totalW = CompletionPopup.listWidth + (hasDoc ? CompletionPopup.docWidth + 4 : 0);
    final left = anchor.dx.clamp(8.0, math.max(8.0, screen.width - totalW - 8.0)).toDouble();
    final showAbove = anchor.dy + CompletionPopup.maxHeight > screen.height && anchor.dy > CompletionPopup.maxHeight;
    final top = showAbove ? null : anchor.dy.clamp(8.0, math.max(8.0, screen.height - 80.0)).toDouble();
    final bottom = showAbove
        ? (screen.height - anchor.dy + _lineHeight).clamp(8.0, math.max(8.0, screen.height - 80.0)).toDouble()
        : null;

    _completionOverlay?.remove();
    _completionOverlay = OverlayEntry(
      builder: (_) => _buildCompletionEntry(left: left, top: top, bottom: bottom),
    );
    overlay.insert(_completionOverlay!);
  }

  Widget _buildCompletionEntry({required double left, double? top, double? bottom}) {
    if (_completionMatches.isEmpty) return const SizedBox.shrink();
    final sel = _completionSelected.clamp(0, _completionMatches.length - 1);
    final selectedItem = _completionMatches[sel].item;
    final doc = _completionResolvedDoc ?? selectedItem.documentation;
    return Positioned(
      left: left,
      top: top,
      bottom: bottom,
      child: CompletionPopup(
        matches: _completionMatches,
        selectedIndex: sel,
        scheme: _appearance.colorScheme,
        selectedDocumentation: doc,
        showDocumentation: _completionShowDocs,
        onSelectIndex: (i) {
          _completionSelected = i;
          _completionResolvedDoc = null;
          _rebuildCompletionOverlay();
          _scheduleCompletionDocResolve();
        },
        onAccept: (item) => unawaited(_acceptCompletion(replaceMode: false, explicitItem: item)),
      ),
    );
  }

  void _moveCompletionSelection(int delta) {
    if (_completionMatches.isEmpty) return;
    final len = _completionMatches.length;
    _completionSelected = (_completionSelected + delta) % len;
    if (_completionSelected < 0) _completionSelected += len;
    _completionResolvedDoc = null;
    _rebuildCompletionOverlay();
    _scheduleCompletionDocResolve();
  }

  void _scheduleCompletionDocResolve() {
    _completionDocTimer?.cancel();
    if (!_completionShowDocs || _completionMatches.isEmpty) return;
    final sel = _completionSelected.clamp(0, _completionMatches.length - 1);
    final item = _completionMatches[sel].item;
    final path = _completionPath;
    final resolve = widget.completionProvider?.resolve;
    if (path == null || resolve == null || !item.canResolve || item.documentation != null) return;
    final serial = ++_completionDocSerial;
    _completionDocTimer = Timer(const Duration(milliseconds: 150), () async {
      final resolved = await resolve(path, item, timeout: const Duration(seconds: 1));
      if (!mounted || serial != _completionDocSerial || _completionOverlay == null) return;
      if (resolved?.documentation != null) {
        _completionResolvedDoc = resolved!.documentation;
        _rebuildCompletionOverlay();
      }
    });
  }

  Future<void> _acceptCompletion({required bool replaceMode, LspCompletionItem? explicitItem}) async {
    final controller = _completionController;
    final path = _completionPath;
    if (controller == null || path == null || _completionMatches.isEmpty) {
      _dismissCompletion();
      return;
    }
    final sel = _completionSelected.clamp(0, _completionMatches.length - 1);
    var item = explicitItem ?? _completionMatches[sel].item;
    final startVersion = controller.version;
    final line = _completionLine;
    final startCol = _completionStartCol;
    final caretCol = controller.cursorPosition.col;
    final isPrimary = _completionIsPrimary;
    _dismissCompletion();

    // 若服务端带 data 且尚缺 additionalTextEdits(自动导包),快速 resolve 一次(≤500ms)
    final resolve = widget.completionProvider?.resolve;
    if (resolve != null && item.canResolve && item.additionalTextEdits.isEmpty) {
      final resolved = await resolve(path, item, timeout: const Duration(milliseconds: 500));
      if (!mounted || controller.isDisposed || controller.version != startVersion) return;
      if (resolved != null) item = resolved;
    }

    final lines = controller.lines;
    if (line < 0 || line >= lines.length) return;
    final lineText = lines[line];
    final wordEnd = _wordEndAfter(lineText, caretCol);
    final LspRange primaryRange;
    if (replaceMode) {
      primaryRange = item.replaceRange ??
          item.textEdit?.range ??
          LspRange(LspPosition(line, startCol.clamp(0, lineText.length)), LspPosition(line, wordEnd));
    } else {
      primaryRange = item.insertRange ??
          item.textEdit?.range ??
          LspRange(LspPosition(line, startCol.clamp(0, lineText.length)), LspPosition(line, caretCol.clamp(startCol, lineText.length)));
    }

    final rawInsert = item.effectiveInsertText;
    final parsed = item.isSnippet ? parseLspSnippet(rawInsert) : ParsedSnippet(rawInsert, const []);

    final primaryStartOff = controller.offsetOf(EditorPosition(primaryRange.start.line, primaryRange.start.character));
    var offsetShift = 0;
    for (final add in item.additionalTextEdits) {
      if (add.range.end <= primaryRange.start) {
        final sOff = controller.offsetOf(EditorPosition(add.range.start.line, add.range.start.character));
        final eOff = controller.offsetOf(EditorPosition(add.range.end.line, add.range.end.character));
        final norm = add.newText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
        offsetShift += norm.length - (eOff - sOff);
      }
    }

    final allEdits = <LspTextEdit>[
      ...item.additionalTextEdits,
      LspTextEdit(primaryRange, parsed.text),
    ];

    _applyingCompletion = true;
    try {
      controller.applyBatchEdits(allEdits);
    } on FormatException {
      controller.applyBatchEdits([LspTextEdit(primaryRange, parsed.text)]);
      offsetShift = 0;
    } finally {
      _applyingCompletion = false;
    }

    final baseOff = primaryStartOff + offsetShift;
    if (parsed.stops.isNotEmpty) {
      final session = SnippetSession(baseOffset: baseOff, stops: parsed.stops);
      _snippetSession = session;
      _snippetController = controller;
      final first = session.current;
      controller.setSelection(controller.positionOf(first.start), controller.positionOf(first.end));
    } else {
      _clearSnippet();
      controller.setCursor(controller.positionOf(baseOff + parsed.text.length));
    }

    (isPrimary ? _imeBridge : _secondaryImeBridge)?.syncState();
  }

  void _onControllerText() {
    _dismissHoverPopup();
    _clearCmdHover();
    widget.onCodeChanged?.call(_controller.text);
    _imeBridge.syncState();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _dismissHoverPopup();
      _dismissCompletion();
      _clearCmdHover();
    }
  }

  bool _isCmdHoverModPressed() {
    final keys = HardwareKeyboard.instance;
    final mod = defaultTargetPlatform == TargetPlatform.macOS ? keys.isMetaPressed : keys.isControlPressed;
    return mod && !keys.isShiftPressed && !keys.isAltPressed;
  }

  bool _onGlobalKeyEvent(KeyEvent event) {
    if (!mounted) return false;
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape && _hoverOverlay != null) {
      _dismissHoverPopup();
      return true;
    }
    final isModKey = defaultTargetPlatform == TargetPlatform.macOS
        ? (event.logicalKey == LogicalKeyboardKey.metaLeft || event.logicalKey == LogicalKeyboardKey.metaRight)
        : (event.logicalKey == LogicalKeyboardKey.controlLeft || event.logicalKey == LogicalKeyboardKey.controlRight);
    if (isModKey) {
      if (event is KeyUpEvent) {
        _clearCmdHover();
      } else if (event is KeyDownEvent && _isCmdHoverModPressed()) {
        final last = _lastPointer;
        if (last != null && !last.controller.isDisposed) {
          _dismissHoverPopup();
          _scheduleCmdHover(last.controller, last.filePath, last.localPos, last.highlighter);
        }
      }
    }
    return false;
  }

  void _clearCmdHover() {
    _cmdHoverTimer?.cancel();
    _cmdHoverTimer = null;
    _cmdHoverSerial++;
    _cmdHoverPending = null;
    if (_cmdHoverLink != null) {
      _cmdHoverLink = null;
      if (mounted) setState(() {});
    }
  }

  void _dismissHoverPopup() {
    _hoverTimer?.cancel();
    _hoverTimer = null;
    _hoverDismissTimer?.cancel();
    _hoverDismissTimer = null;
    _hoverSerial++;
    _hoverAnchorKey = null;
    _pointerInHoverPopup = false;
    _hoverOverlay?.remove();
    _hoverOverlay = null;
  }

  void _scheduleHoverDismiss() {
    _hoverDismissTimer?.cancel();
    _hoverDismissTimer = Timer(const Duration(milliseconds: 140), () {
      if (!_pointerInHoverPopup) _dismissHoverPopup();
    });
  }

  void _onCodePointerHover(
    PointerHoverEvent event, {
    required CodeEditorController controller,
    required String filePath,
    required DocumentHighlighter highlighter,
    required List<EditorDiagnostic> diagnostics,
  }) {
    _lastPointer = (
      controller: controller,
      filePath: filePath,
      localPos: event.localPosition,
      globalPos: event.position,
      highlighter: highlighter,
      diagnostics: diagnostics,
    );
    if (_isCmdHoverModPressed()) {
      _dismissHoverPopup();
      _scheduleCmdHover(controller, filePath, event.localPosition, highlighter);
      return;
    }
    _clearCmdHover();
    _scheduleDocHover(
      controller: controller,
      filePath: filePath,
      localPos: event.localPosition,
      globalPos: event.position,
      highlighter: highlighter,
      diagnostics: diagnostics,
    );
  }

  void _onCodePointerExit() {
    _lastPointer = null;
    _clearCmdHover();
    _hoverTimer?.cancel();
    _hoverTimer = null;
    if (_hoverOverlay != null) _scheduleHoverDismiss();
  }

  void _scheduleCmdHover(
    CodeEditorController controller,
    String filePath,
    Offset localPos,
    DocumentHighlighter highlighter,
  ) {
    if (widget.onCheckDeclaration == null) return;
    final lines = controller.lines;
    final pos = _positionAt(localPos, lines, highlighter, controller.folds);
    final id = identifierAt(controller.text, pos.line, pos.col);
    if (id == null) {
      _clearCmdHover();
      return;
    }
    final version = controller.version;
    // 同一 (文档版本, 行, 词) 命中缓存:立刻生效,不重复请求
    final cached = _cmdHoverCache;
    if (cached != null &&
        cached.controller == controller &&
        cached.version == version &&
        cached.line == pos.line &&
        cached.start == id.start &&
        cached.end == id.end) {
      _cmdHoverTimer?.cancel();
      _cmdHoverPending = null;
      final next = cached.navigable ? (controller: controller, line: pos.line, start: id.start, end: id.end) : null;
      if (_cmdHoverLink != next) {
        _cmdHoverLink = next;
        if (mounted) setState(() {});
      }
      return;
    }
    final pending = _cmdHoverPending;
    if (pending != null &&
        pending.controller == controller &&
        pending.version == version &&
        pending.line == pos.line &&
        pending.start == id.start &&
        pending.end == id.end) {
      return;
    }
    _clearCmdHover();
    _cmdHoverPending = (controller: controller, version: version, line: pos.line, start: id.start, end: id.end);
    final serial = ++_cmdHoverSerial;
    _cmdHoverTimer = Timer(widget.cmdHoverDelay, () async {
      if (!mounted || serial != _cmdHoverSerial || controller.isDisposed || controller.version != version) return;
      if (!_isCmdHoverModPressed()) {
        _clearCmdHover();
        return;
      }
      final ok = await widget.onCheckDeclaration!(filePath, controller, pos.line, pos.col);
      if (!mounted || serial != _cmdHoverSerial || controller.isDisposed || controller.version != version) return;
      _cmdHoverCache = (controller: controller, version: version, line: pos.line, start: id.start, end: id.end, navigable: ok);
      if (!_isCmdHoverModPressed()) {
        _clearCmdHover();
        return;
      }
      if (ok) {
        _cmdHoverLink = (controller: controller, line: pos.line, start: id.start, end: id.end);
        setState(() {});
      }
    });
  }

  void _scheduleDocHover({
    required CodeEditorController controller,
    required String filePath,
    required Offset localPos,
    required Offset globalPos,
    required DocumentHighlighter highlighter,
    required List<EditorDiagnostic> diagnostics,
  }) {
    final lines = controller.lines;
    if (lines.isEmpty) return;
    final pos = _positionAt(localPos, lines, highlighter, controller.folds);
    final lineText = lines[pos.line];
    final id = identifierAt(controller.text, pos.line, pos.col);
    final diags = diagnosticsAtPosition(diagnostics, lineText, pos.line, pos.col);
    if (id == null && diags.isEmpty) {
      _hoverTimer?.cancel();
      _hoverTimer = null;
      if (_hoverOverlay != null) _scheduleHoverDismiss();
      return;
    }
    final wordStart = id?.start ?? pos.col;
    final wordEnd = id?.end ?? pos.col;
    final key = (controller: controller, version: controller.version, line: pos.line, start: wordStart, end: wordEnd);
    if (_hoverOverlay != null && _hoverAnchorKey == key) {
      _hoverDismissTimer?.cancel();
      return;
    }
    _hoverTimer?.cancel();
    _hoverTimer = Timer(widget.hoverDelay, () {
      _showHoverAt(
        controller: controller,
        filePath: filePath,
        line: pos.line,
        col: pos.col,
        wordStart: wordStart,
        wordEnd: wordEnd,
        diagnostics: diagnostics,
        anchorGlobal: Offset(globalPos.dx, globalPos.dy + _lineHeight * 0.6),
      );
    });
  }

  Offset _caretAnchorGlobal(CodeEditorController controller, String filePath, {required bool isPrimary, int? atLine, int? atCol}) {
    final lines = controller.lines;
    if (lines.isEmpty) return const Offset(120, 120);
    final pos = atLine != null && atCol != null ? EditorPosition(atLine, atCol) : controller.cursorPosition;
    final line = pos.line.clamp(0, lines.length - 1);
    final lineText = lines[line];
    final hl = _highlightFor(controller, filePath, lines);
    final id = identifierAt(controller.text, line, pos.col);
    final key = isPrimary ? _primaryCodeKey : _secondaryCodeKey;
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (box != null && box.hasSize) {
      final x = _padH + _xForCol(hl, line, lineText, id?.start ?? pos.col);
      final row = controller.folds.rowOfLine(line);
      final y = _padV + (row + 1) * _lineHeight;
      return box.localToGlobal(Offset(x, y));
    }
    return const Offset(120, 120);
  }

  void _showQuickDocumentation(CodeEditorController controller, String filePath, {required bool isPrimary}) {
    final pos = controller.cursorPosition;
    final lines = controller.lines;
    if (lines.isEmpty) return;
    final id = identifierAt(controller.text, pos.line, pos.col);
    final anchor = _caretAnchorGlobal(controller, filePath, isPrimary: isPrimary);
    final diags = isPrimary ? widget.diagnostics : (widget.secondaryTab?.diagnostics ?? const <EditorDiagnostic>[]);
    _showHoverAt(
      controller: controller,
      filePath: filePath,
      line: pos.line,
      col: pos.col,
      wordStart: id?.start ?? pos.col,
      wordEnd: id?.end ?? pos.col,
      diagnostics: diags,
      anchorGlobal: anchor,
    );
  }

  void _triggerCodeActions(CodeEditorController controller, String filePath, {required bool isPrimary, int? line, int? col}) {
    final cb = widget.onShowCodeActions;
    if (cb == null) return;
    _dismissHoverPopup();
    final diags = isPrimary ? widget.diagnostics : (widget.secondaryTab?.diagnostics ?? const <EditorDiagnostic>[]);
    final anchor = _caretAnchorGlobal(controller, filePath, isPrimary: isPrimary, atLine: line, atCol: col);
    cb(filePath, controller, diags, anchor, line: line, col: col);
  }

  Future<void> _showHoverAt({
    required CodeEditorController controller,
    required String filePath,
    required int line,
    required int col,
    required int wordStart,
    required int wordEnd,
    required List<EditorDiagnostic> diagnostics,
    required Offset anchorGlobal,
  }) async {
    final serial = ++_hoverSerial;
    final version = controller.version;
    final lines = controller.lines;
    if (line < 0 || line >= lines.length) return;
    final diags = diagnosticsAtPosition(diagnostics, lines[line], line, col);
    final hover = widget.onHover == null ? null : await widget.onHover!(filePath, controller, line, col);
    if (!mounted || serial != _hoverSerial || controller.isDisposed || controller.version != version) return;

    final doc = hover?.markdown.trim() ?? '';
    if (diags.isEmpty && doc.isEmpty) {
      _dismissHoverPopup();
      return;
    }

    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    _hoverOverlay?.remove();
    _hoverDismissTimer?.cancel();
    _hoverAnchorKey = (controller: controller, version: version, line: line, start: wordStart, end: wordEnd);

    final screen = MediaQuery.sizeOf(context);
    const maxW = 540.0;
    const maxH = 340.0;
    final left = anchorGlobal.dx.clamp(8.0, math.max(8.0, screen.width - maxW - 8.0)).toDouble();
    final showAbove = anchorGlobal.dy + 220 > screen.height && anchorGlobal.dy > 200;

    final shortcutLabel = (widget.keymap ?? _defaultKeymap).labelOf(KeymapIds.showIntentionActions) ?? '⌥↩';
    final isPrimary = controller == _controller;
    _hoverOverlay = OverlayEntry(
      builder: (_) => Positioned(
        left: left,
        top: showAbove ? null : anchorGlobal.dy.clamp(8.0, math.max(8.0, screen.height - 80.0)).toDouble(),
        bottom: showAbove ? (screen.height - anchorGlobal.dy + _lineHeight).clamp(8.0, math.max(8.0, screen.height - 80.0)).toDouble() : null,
        child: MouseRegion(
          onEnter: (_) {
            _pointerInHoverPopup = true;
            _hoverDismissTimer?.cancel();
          },
          onExit: (_) {
            _pointerInHoverPopup = false;
            _scheduleHoverDismiss();
          },
          child: LspHoverPopup(
            diagnostics: diags,
            markdown: doc.isEmpty ? null : doc,
            scheme: _appearance.colorScheme,
            moreActionsLabel: widget.onShowCodeActions != null && diags.isNotEmpty
                ? tr('更多操作… ($shortcutLabel)', 'More actions... ($shortcutLabel)')
                : null,
            onMoreActions: widget.onShowCodeActions != null && diags.isNotEmpty
                ? () => _triggerCodeActions(controller, filePath, isPrimary: isPrimary, line: line, col: col)
                : null,
            maxWidth: maxW,
            maxHeight: maxH,
          ),
        ),
      ),
    );
    overlay.insert(_hoverOverlay!);
  }

  void _initScrollControllers() {
    if (widget.verticalScroll != null) {
      _verticalScroll = widget.verticalScroll!;
      _ownsVerticalScroll = false;
    } else {
      _verticalScroll = ScrollController();
      _ownsVerticalScroll = true;
    }

    if (widget.horizontalScroll != null) {
      _horizontalScroll = widget.horizontalScroll!;
      _ownsHorizontalScroll = false;
    } else {
      _horizontalScroll = ScrollController();
      _ownsHorizontalScroll = true;
    }
  }

  void _measureCharWidth() {
    _measuredFontSize = _appearance.fontSize;
    final painter = TextPainter(
      text: TextSpan(text: 'M', style: _codeStyle),
      textDirection: TextDirection.ltr,
    )..layout();
    if (painter.width > 0) {
      _charWidth = painter.width;
    }
    painter.dispose();
    final digits = TextPainter(
      text: TextSpan(text: '0000000000', style: _gutterNumberStyle),
      textDirection: TextDirection.ltr,
    )..layout();
    if (digits.width > 0) _gutterDigitWidth = digits.width / 10;
    digits.dispose();
  }

  TextStyle get _gutterNumberStyle => TextStyle(
        color: _appearance.colorScheme.lineNumber,
        fontSize: _appearance.fontSize - 1,
        fontFamily: IntelliJMetrics.codeFontFamily,
        fontFamilyFallback: IntelliJMetrics.codeFontFallback,
      );
  double _gutterDigitWidth = 7;

  /// 代码区宽度(横向滚动长度):按最长一行估算 —— 全角字符算两格、Tab 算四格。
  /// 不逐行排版(那正是要避免的整文件开销);同一版文本只算一次。
  /// 内容宽度:最宽一行的列数由文本模型增量维护,这里只做换算(O(1))。
  double _contentWidth(CodeEditorController controller) => controller.maxColumns * _charWidth + 2 * _padH + 48;

  /// 关掉的文档(controller 已释放)不能再被缓存攥着:高亮缓存一个 2 万行的文件就有约 30 MB。
  /// 以前只有缓存里超过两个文档时才清理,关掉标签、甚至换了项目之后旧文档还一直留着。
  void _dropClosedDocuments() {
    _finds.removeWhere((controller, f) {
      if (!controller.isDisposed) return false;
      f.dispose();
      return true;
    });
    _highlighters.removeWhere((controller, hl) {
      if (!controller.isDisposed) return false;
      hl.dispose(); // 连带关掉 Rust 里的语法树
      return true;
    });
    _blame.removeWhere((controller, session) {
      if (!controller.isDisposed) return false;
      session.dispose(controller);
      return true;
    });
  }

  /// 测试用:缓存里还挂着的文档。
  @visibleForTesting
  Set<CodeEditorController> get debugCachedDocuments => {..._highlighters.keys, ..._blame.keys};

  /// 每个文档(controller)一份高亮缓存;分屏两侧各自一份。
  final Map<CodeEditorController, DocumentHighlighter> _highlighters = {};

  /// 按文件名(无扩展名时看首行 #!)识别语言,并刷新该文档的高亮缓存。
  DocumentHighlighter _highlightFor(CodeEditorController controller, String filePath, List<String> lines) {
    final lang = languageOf(filePath, lines);
    // 按键只重建窗格、不走整个 build,所以这里也清一次(缓存里最多两三个文档,不费事)
    _dropClosedDocuments();
    // 只保留当前两侧在用的文档:关掉的标签不再占着缓存。
    if (_highlighters.length > 2 && !_highlighters.containsKey(controller)) {
      _highlighters.removeWhere((c, hl) {
        if (c == _controller || c == widget.secondaryTab?.controller) return false;
        hl.dispose();
        return true;
      });
    }
    final hl = _highlighterOf(controller)..update(lang, lines, scheme: _appearance.colorScheme, path: filePath);
    controller.foldRegionsProvider = hl.foldsIn;
    return hl;
  }

  /// 编辑器的高亮带语法树(tree-sitter,在 Rust 里);语法树后台解析完时重画这个窗格。
  DocumentHighlighter _highlighterOf(CodeEditorController controller) =>
      _highlighters.putIfAbsent(controller, () => DocumentHighlighter(treeSitter: true));

  static LanguageSpec languageOf(String filePath, List<String> lines) =>
      languages.detect(filePath, firstLine: lines.isEmpty ? null : lines.first);

  TextPainter _painterFor(DocumentHighlighter hl, int line, String lineText) {
    final key = '${hl.language?.id}\u0000${hl.styleKeyAt(line)}\u0000$lineText';
    final cached = _linePainters.remove(key);
    if (cached != null) return _linePainters[key] = cached; // 重新插入 = 标为最近使用
    if (_linePainters.length >= 512) {
      _linePainters.remove(_linePainters.keys.first)!.dispose();
    }
    return _linePainters[key] = TextPainter(
      text: TextSpan(style: _codeStyle, children: hl.spansAt(line)),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
  }

  /// 第 [line] 行第 [col] 列(字符偏移)左边缘的 x 坐标。
  double _xForCol(DocumentHighlighter hl, int line, String lineText, int col) {
    if (col <= 0 || lineText.isEmpty) return 0;
    final c = math.min(col, lineText.length);
    return _painterFor(hl, line, lineText).getOffsetForCaret(TextPosition(offset: c), Rect.zero).dx;
  }

  /// 代码区内的点击坐标 → 行列(取离点击点最近的字符边界)。
  EditorPosition _positionAt(Offset local, List<String> lines, DocumentHighlighter hl, [FoldState? folds]) {
    if (lines.isEmpty) return const EditorPosition(0, 0);
    // 按可见行算:上面收起的段不占地方
    final rows = folds?.rowCount ?? lines.length;
    final row = ((local.dy - _padV) / _lineHeight).floor().clamp(0, rows - 1);
    final line = (folds?.lineOfRow(row) ?? row).clamp(0, lines.length - 1);
    final x = local.dx - _padH;
    final text = lines[line];
    if (x <= 0 || text.isEmpty) return EditorPosition(line, 0);
    final col = _painterFor(hl, line, text).getPositionForOffset(Offset(x, _lineHeight / 2)).offset;
    return EditorPosition(line, col);
  }

  @override
  void didUpdateWidget(EditorViewWidget oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (widget.activeFile != oldWidget.activeFile) {
      _dismissHoverPopup();
      _dismissCompletion();
      _clearSnippet();
      _clearCmdHover();
      _fetchDiffHunks();
      _activeHunkOverlay = null;
      _syncImeForMode();
    }

    if (widget.secondaryTab != oldWidget.secondaryTab) {
      _secondaryImeBridge?.detach();
      _initSecondaryBridge();
    }

    if (widget.controller != oldWidget.controller) {
      _controller.removeTextListener(_onControllerText);
      _controller.removeChangeListener(_onPrimaryEdit);
      if (_ownsController) _controller.dispose();
      _initController();
      _imeBridge = ImeTextInputBridge(
        controller: _controller,
        focusNode: _focusNode,
        onNewline: () => _handleImeNewline(_controller),
      );
    } else if (_ownsController &&
        widget.codeContent != oldWidget.codeContent &&
        widget.codeContent != _controller.text) {
      _controller.setText(widget.codeContent, markDirty: false);
    }

    if (widget.verticalScroll != oldWidget.verticalScroll) {
      if (_ownsVerticalScroll) _verticalScroll.dispose();
      _verticalScroll = widget.verticalScroll ?? ScrollController();
      _ownsVerticalScroll = widget.verticalScroll == null;
    }

    if (widget.horizontalScroll != oldWidget.horizontalScroll) {
      if (_ownsHorizontalScroll) _horizontalScroll.dispose();
      _horizontalScroll = widget.horizontalScroll ?? ScrollController();
      _ownsHorizontalScroll = widget.horizontalScroll == null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_onGlobalKeyEvent);
    _dismissHoverPopup();
    _dismissCompletion();
    _clearSnippet();
    _clearCmdHover();
    for (final f in _finds.values) {
      f.dispose();
    }
    _finds.clear();
    _gutterHover.dispose();
    for (final hl in _highlighters.values) {
      hl.dispose();
    }
    _highlighters.clear();
    _appearance.removeListener(_onAppearanceChanged);
    _savedSub?.cancel();
    for (final p in _linePainters.values) {
      p.dispose();
    }
    _linePainters.clear();
    _imeBridge.detach();
    _secondaryImeBridge?.detach();
    _focusNode.dispose();
    _secondaryFocusNode.dispose();
    _controller.removeTextListener(_onControllerText);
    _controller.removeChangeListener(_onPrimaryEdit);
    for (final entry in _blame.entries) {
      entry.value.dispose(entry.key);
    }
    if (widget.appearance == null) _appearance.dispose();
    if (_ownsController) _controller.dispose();
    if (_ownsVerticalScroll) _verticalScroll.dispose();
    if (_ownsHorizontalScroll) _horizontalScroll.dispose();
    super.dispose();
  }

  /// 每个窗格(按 controller)一份查找状态(⌘F)。
  final Map<CodeEditorController, FindState> _finds = {};

  FindState _findOf(CodeEditorController controller) => _finds.putIfAbsent(controller, FindState.new);

  /// 打开查找条:选中了一行之内的文字就拿来当查询;输入框获得焦点、全选。
  void _openFind(CodeEditorController controller) {
    final f = _findOf(controller);
    final sel = controller.getSelectedText();
    if (sel.isNotEmpty && !sel.contains('\n')) {
      f.text.text = sel;
      f.query = sel;
    }
    f.text.selection = TextSelection(baseOffset: 0, extentOffset: f.text.text.length);
    f.open = true;
    f.refresh(controller.lines, controller.version, force: true);
    final start = controller.selection.start;
    f.current = f.indexAtOrAfter(start.line, start.col);
    setState(() {});
    f.changed();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) f.focus.requestFocus();
    });
  }

  /// 查询或选项变了:从光标处往后找第一个,选中并滚过去(同 IntelliJ 边输边找)。
  void _onFindQueryChanged(CodeEditorController controller) {
    final f = _findOf(controller);
    f.refresh(controller.lines, controller.version, force: true);
    final start = controller.selection.start;
    f.current = f.indexAtOrAfter(start.line, start.col);
    if (f.current >= 0) _revealMatch(controller, f.matches[f.current]);
    f.changed();
    setState(() {});
  }

  /// 下一个([dir] = 1)/ 上一个(-1),到头绕回。
  void _findStep(CodeEditorController controller, int dir) {
    final f = _findOf(controller);
    f.refresh(controller.lines, controller.version);
    final n = f.matches.length;
    if (n == 0) return;
    final sel = controller.selection;
    final cur = f.current >= 0 && f.current < n ? f.matches[f.current] : null;
    final onCurrent = cur != null && sel.start == EditorPosition(cur.line, cur.start) && sel.end == EditorPosition(cur.line, cur.end);
    int next;
    if (onCurrent) {
      next = (f.current + dir + n) % n;
    } else if (dir > 0) {
      next = f.indexAtOrAfter(sel.end.line, sel.end.col);
    } else {
      // 光标之前的最后一个
      next = n - 1;
      for (var i = n - 1; i >= 0; i--) {
        final m = f.matches[i];
        if (m.line < sel.start.line || (m.line == sel.start.line && m.end <= sel.start.col)) {
          next = i;
          break;
        }
      }
    }
    f.current = next;
    _revealMatch(controller, f.matches[next]);
    f.changed();
    setState(() {});
  }

  /// [line] 跑出可视区了就滚一点让它刚好露出来(上移 / 下移行时用)。
  void _keepLineVisible(CodeEditorController controller, int line) {
    final primary = identical(controller, _controller);
    final vScroll = primary ? _verticalScroll : widget.secondaryTab?.verticalScroll;
    if (vScroll == null || !vScroll.hasClients) return;
    final p = vScroll.position;
    final top = _padV + controller.folds.rowOfLine(line) * _lineHeight;
    if (top < p.pixels) {
      vScroll.jumpTo(top.clamp(0.0, p.maxScrollExtent));
    } else if (top + _lineHeight > p.pixels + p.viewportDimension) {
      vScroll.jumpTo((top + _lineHeight - p.viewportDimension).clamp(0.0, p.maxScrollExtent));
    }
  }

  /// 选中这处匹配并滚到能看见(收起的段会展开)。
  void _revealMatch(CodeEditorController controller, FindMatch m) {
    controller.setSelection(EditorPosition(m.line, m.start), EditorPosition(m.line, m.end));
    final primary = identical(controller, _controller);
    final vScroll = primary ? _verticalScroll : widget.secondaryTab?.verticalScroll;
    final hScroll = primary ? _horizontalScroll : widget.secondaryTab?.horizontalScroll;
    if (vScroll != null && vScroll.hasClients) {
      final p = vScroll.position;
      final y = controller.folds.rowOfLine(m.line) * _lineHeight;
      if (y < p.pixels || y + _lineHeight + 2 * _padV > p.pixels + p.viewportDimension) {
        vScroll.jumpTo((y - p.viewportDimension / 3).clamp(0.0, p.maxScrollExtent));
      }
    }
    final hl = _highlighters[controller];
    if (hScroll != null && hScroll.hasClients && hl != null && m.line < controller.lines.length) {
      final p = hScroll.position;
      final text = controller.lines[m.line];
      final x0 = _padH + _xForCol(hl, m.line, text, m.start);
      final x1 = _padH + _xForCol(hl, m.line, text, m.end);
      if (x0 < p.pixels || x1 > p.pixels + p.viewportDimension - 24) {
        hScroll.jumpTo((x0 - p.viewportDimension / 3).clamp(0.0, p.maxScrollExtent));
      }
    }
  }

  void _closeFind(CodeEditorController controller, FocusNode editorFocus) {
    final f = _finds[controller];
    if (f == null || !f.open) return;
    f.open = false;
    f.changed();
    setState(() {});
    editorFocus.requestFocus();
  }

  /// ⌘F / ⌘G / ⇧⌘G(查找条输入框里也走这里)。没处理返回 ignored。
  KeyEventResult _handleFindKeys(CodeEditorController controller, KeyEvent event) {
    if (_isShortcut(KeymapIds.find, event)) {
      _openFind(controller);
      return KeyEventResult.handled;
    }
    final hasQuery = _finds[controller]?.query.isNotEmpty ?? false;
    if (hasQuery && _isShortcut(KeymapIds.findNext, event)) {
      _findStep(controller, 1);
      return KeyEventResult.handled;
    }
    if (hasQuery && _isShortcut(KeymapIds.findPrevious, event)) {
      _findStep(controller, -1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 没传快捷键表(测试、独立使用)时按默认键位。
  static final KeymapStore _defaultKeymap = KeymapStore();

  /// 这次按键是不是 [id] 这个操作的快捷键(用户在 Keymap 里改过的按改过的算)。
  bool _isShortcut(String id, KeyEvent event) =>
      (widget.keymap ?? _defaultKeymap).shortcutsOf(id).any((k) => k.activator.accepts(event, HardwareKeyboard.instance));

  KeyEventResult _handlePaneKeyEvent(
    CodeEditorController controller,
    ImeTextInputBridge? imeBridge,
    KeyEvent event, {
    required bool isPrimary,
  }) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    // 输入法正在组字(拼音还没上屏):退格、回车、方向键都是给输入法的,不能动文档
    if (controller.composingRange.isValid && !controller.composingRange.isCollapsed) {
      return KeyEventResult.ignored;
    }

    final isCmd = HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed;
    final isShift = HardwareKeyboard.instance.isShiftPressed;
    final isAlt = HardwareKeyboard.instance.isAltPressed;
    final isCtrl = HardwareKeyboard.instance.isControlPressed;
    final isMeta = HardwareKeyboard.instance.isMetaPressed;

    // 只看预览时编辑器不显示:除了关标签、保存,别的按键都不能落到看不见的文档上
    if (isPrimary && _previewOnly) {
      if (isCmd && event.logicalKey == LogicalKeyboardKey.keyW) {
        widget.onCloseActiveTab != null ? widget.onCloseActiveTab!.call() : widget.onCloseTab(widget.activeFile);
        return KeyEventResult.handled;
      }
      if (isCmd && event.logicalKey == LogicalKeyboardKey.keyS) {
        widget.onSave?.call();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    // 补全浮层开着时:接管 ↑/↓/PageUp/PageDown/Enter/Tab/Esc/F1
    if (_completionOverlay != null && _completionController == controller) {
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        _dismissCompletion();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
        _moveCompletionSelection(1);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
        _moveCompletionSelection(-1);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.pageDown) {
        _moveCompletionSelection(8);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.pageUp) {
        _moveCompletionSelection(-8);
        return KeyEventResult.handled;
      }
      if ((event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
          !isCmd &&
          !isAlt &&
          !isShift) {
        unawaited(_acceptCompletion(replaceMode: false));
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.tab && !isCmd && !isAlt && !isShift) {
        unawaited(_acceptCompletion(replaceMode: true));
        return KeyEventResult.handled;
      }
      if (_isShortcut(KeymapIds.quickJavaDoc, event)) {
        _completionShowDocs = !_completionShowDocs;
        _rebuildCompletionOverlay();
        _scheduleCompletionDocResolve();
        return KeyEventResult.handled;
      }
    }

    // 手动触发代码补全(默认 ⌃Space / macOS 备用 ⌥⎋,IntelliJ 的 CodeCompletion)
    if (widget.completionProvider != null && _isShortcut(KeymapIds.codeCompletion, event)) {
      final path = isPrimary ? widget.activeFile : widget.secondaryTab?.filePath;
      if (path != null) _triggerManualCompletion(controller, path, isPrimary: isPrimary);
      return KeyEventResult.handled;
    }

    // Esc 退出 snippet 模式或关悬停浮层
    if (event.logicalKey == LogicalKeyboardKey.escape && _snippetSession != null && _snippetController == controller) {
      _clearSnippet();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape && _hoverOverlay != null) {
      _dismissHoverPopup();
      return KeyEventResult.handled;
    }

    // 编辑:当前文件中查找(⌘F)、下一个 / 上一个(⌘G / ⇧⌘G);Esc 关掉查找条
    if (_handleFindKeys(controller, event) == KeyEventResult.handled) return KeyEventResult.handled;
    if (event.logicalKey == LogicalKeyboardKey.escape && (_finds[controller]?.open ?? false)) {
      _closeFind(controller, isPrimary ? _focusNode : _secondaryFocusNode);
      return KeyEventResult.handled;
    }

    // 编辑:复制行 / 选中内容(默认 ⌘D,Keymap 里可改;只有编辑器有焦点时才走到这里)
    if (_isShortcut(KeymapIds.duplicate, event)) {
      controller.duplicateLineOrSelection();
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // 上移 / 下移行(默认 ⇧⌘↑ / ⇧⌘↓,IntelliJ 的 Move Statement Up / Down);要在方向键之前,否则成了选到文件头 / 尾
    for (final (id, delta) in [(KeymapIds.moveLineUp, -1), (KeymapIds.moveLineDown, 1)]) {
      if (_isShortcut(id, event)) {
        if (controller.moveLines(delta)) _keepLineVisible(controller, controller.cursorPosition.line);
        imeBridge?.syncState();
        return KeyEventResult.handled;
      }
    }

    // 转到声明(默认 ⌘B)
    if (widget.onGotoDeclaration != null && _isShortcut(KeymapIds.gotoDeclaration, event)) {
      _dismissHoverPopup();
      final path = isPrimary ? widget.activeFile : widget.secondaryTab?.filePath;
      if (path != null) widget.onGotoDeclaration!(path, controller);
      return KeyEventResult.handled;
    }

    // 显示用法(默认 ⌥⌘F7 / Ctrl+Alt+F7,IntelliJ 的 ShowUsages)
    if (widget.onShowUsages != null && _isShortcut(KeymapIds.showUsages, event)) {
      _dismissHoverPopup();
      final path = isPrimary ? widget.activeFile : widget.secondaryTab?.filePath;
      if (path != null) widget.onShowUsages!(path, controller);
      return KeyEventResult.handled;
    }

    // 快速文档(默认 F1 / Ctrl+Q,IntelliJ 的 QuickJavaDoc)
    if (_isShortcut(KeymapIds.quickJavaDoc, event)) {
      final path = isPrimary ? widget.activeFile : widget.secondaryTab?.filePath;
      if (path != null) _showQuickDocumentation(controller, path, isPrimary: isPrimary);
      return KeyEventResult.handled;
    }

    // 快速修复 / 意图操作(默认 Alt+Enter,IntelliJ 的 ShowIntentionActions)
    if (widget.onShowCodeActions != null && _isShortcut(KeymapIds.showIntentionActions, event)) {
      final path = isPrimary ? widget.activeFile : widget.secondaryTab?.filePath;
      if (path != null) _triggerCodeActions(controller, path, isPrimary: isPrimary);
      return KeyEventResult.handled;
    }

    // 重命名符号(默认 ⇧F6,编辑器有焦点时重命名光标处符号)
    if (widget.onRenameSymbol != null && _isShortcut(KeymapIds.rename, event)) {
      _dismissHoverPopup();
      final path = isPrimary ? widget.activeFile : widget.secondaryTab?.filePath;
      if (path != null) widget.onRenameSymbol!(path, controller);
      return KeyEventResult.handled;
    }

    // 重新格式化代码(默认 ⌥⌘L / Ctrl+Alt+L,IntelliJ 的 ReformatCode)
    if (widget.onReformatCode != null && _isShortcut(KeymapIds.reformatCode, event)) {
      _dismissHoverPopup();
      final path = isPrimary ? widget.activeFile : widget.secondaryTab?.filePath;
      if (path != null) widget.onReformatCode!(path, controller);
      return KeyEventResult.handled;
    }

    // 转到行:列(默认 ⌘L,其它平台 Ctrl+G)
    if (_isShortcut(KeymapIds.gotoLine, event)) {
      _goToLine(controller);
      return KeyEventResult.handled;
    }

    // 复制引用(默认 ⌥⇧⌘C)
    if (widget.onCopyReference != null && _isShortcut(KeymapIds.copyReference, event)) {
      final path = isPrimary ? widget.activeFile : widget.secondaryTab?.filePath;
      if (path != null) widget.onCopyReference!(path, controller);
      return KeyEventResult.handled;
    }

    // 书签:F3 开关、⌥F3 助记书签、⌃数字 跳到对应助记书签(与 IntelliJ 一致)。
    if (event.logicalKey == LogicalKeyboardKey.f3 && !isCmd && !isShift) {
      final line = controller.cursorPosition.line;
      if (isAlt) {
        _editMnemonic(controller, line);
      } else {
        controller.toggleBookmark(line);
      }
      return KeyEventResult.handled;
    }
    if (isCtrl && !isMeta && !isAlt && !isShift) {
      final label = event.logicalKey.keyLabel;
      if (label.length == 1 && RegExp(r'[0-9]').hasMatch(label)) {
        final target = controller.lineOfMnemonic(label);
        if (target != null) {
          _jumpToLine(controller, target);
          imeBridge?.syncState();
        }
        return KeyEventResult.handled;
      }
    }

    // Shortcuts: Close active tab (Cmd+W / Ctrl+W)
    if (isCmd && event.logicalKey == LogicalKeyboardKey.keyW) {
      if (widget.onCloseActiveTab != null) {
        widget.onCloseActiveTab!.call();
      } else {
        widget.onCloseTab(widget.activeFile);
      }
      return KeyEventResult.handled;
    }

    // Shortcuts: Escape closes MiniDiffOverlay
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (_activeHunkOverlay != null) {
        setState(() => _activeHunkOverlay = null);
        return KeyEventResult.handled;
      }
    }

    // Shortcuts: Save
    if (isCmd && event.logicalKey == LogicalKeyboardKey.keyS) {
      widget.onSave?.call();
      return KeyEventResult.handled;
    }

    // Shortcuts: Undo
    // 撤销历史在 controller 里,直接作用于当前面板 —— 分屏的副面板也能撤销。
    if (isCmd && !isShift && event.logicalKey == LogicalKeyboardKey.keyZ) {
      controller.undo();
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // Shortcuts: Redo
    if ((isCmd && isShift && event.logicalKey == LogicalKeyboardKey.keyZ) ||
        (isCmd && event.logicalKey == LogicalKeyboardKey.keyY)) {
      controller.redo();
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // Shortcuts: Select All
    if (isCmd && event.logicalKey == LogicalKeyboardKey.keyA) {
      controller.selectAll();
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // Shortcuts: Copy
    if (isCmd && event.logicalKey == LogicalKeyboardKey.keyC) {
      controller.copy();
      return KeyEventResult.handled;
    }

    // Shortcuts: Cut
    if (isCmd && event.logicalKey == LogicalKeyboardKey.keyX) {
      controller.cut();
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // Shortcuts: Paste
    if (isCmd && event.logicalKey == LogicalKeyboardKey.keyV) {
      controller.paste();
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // 后退 / 前进(默认 ⌥⌘← / ⌥⌘→,也认 ⌘[ / ⌘])是应用级快捷键:不能被下面的方向键当成「按词 / 到行首」吃掉
    if (_isShortcut(KeymapIds.back, event) || _isShortcut(KeymapIds.forward, event)) return KeyEventResult.ignored;

    // Navigation: Arrows
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      controller.moveCursor(
        direction: NavigationDirection.left,
        extendSelection: isShift,
        wordJump: isAlt,
        lineJump: isCmd,
      );
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      controller.moveCursor(
        direction: NavigationDirection.right,
        extendSelection: isShift,
        wordJump: isAlt,
        lineJump: isCmd,
      );
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      controller.moveCursor(
        direction: NavigationDirection.up,
        extendSelection: isShift,
        documentJump: isCmd,
      );
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      controller.moveCursor(
        direction: NavigationDirection.down,
        extendSelection: isShift,
        documentJump: isCmd,
      );
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // Home / End
    if (event.logicalKey == LogicalKeyboardKey.home) {
      controller.moveCursor(direction: NavigationDirection.left, extendSelection: isShift, lineJump: true);
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.end) {
      controller.moveCursor(direction: NavigationDirection.right, extendSelection: isShift, lineJump: true);
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // Backspace / Delete
    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      controller.deleteBackward();
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.delete) {
      controller.deleteForward();
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // Enter
    if (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      controller.insertNewline();
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // Tab / Shift+Tab(⌃⇥ 是 Switcher,不在这里):在 snippet 会话中优先跳占位符
    if (event.logicalKey == LogicalKeyboardKey.tab && !isCmd) {
      if (_snippetSession != null && _snippetController == controller && !isAlt) {
        final next = isShift ? _snippetSession!.retreat() : _snippetSession!.advance();
        if (next != null) {
          controller.setSelection(controller.positionOf(next.start), controller.positionOf(next.end));
          if (!_snippetSession!.hasNext && next.start == next.end) _clearSnippet();
          imeBridge?.syncState();
          return KeyEventResult.handled;
        }
        _clearSnippet();
      }
      if (isShift) {
        controller.unindent();
      } else {
        controller.insertTab();
      }
      imeBridge?.syncState();
      return KeyEventResult.handled;
    }

    // Printable character input。Windows / Linux 上 Alt+键是快捷键(Alt+1 打开项目窗),不当字符输入;
    // macOS 的 ⌥+键是在打特殊字符(⌥2 = ™),照常输入。
    // 接上输入法时字符交给输入法(中文 / 日文要先组字,自己插进去的话输入法就收不到第一个字母),
    // 由它经 updateEditingValue 写回;没有输入法连接时(测试 / 无 IME 平台)直接插入。
    final altShortcut = isAlt && defaultTargetPlatform != TargetPlatform.macOS;
    if (!isCmd && !altShortcut && (imeBridge?.isAttached ?? false)) return KeyEventResult.ignored;
    if (!isCmd && !altShortcut && event.character != null && event.character!.isNotEmpty) {
      final code = event.character!.codeUnitAt(0);
      if (code >= 32) {
        controller.insertText(event.character!);
        imeBridge?.syncState();
        return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  /// 标签上的文件图标:和文件树、Go to File 用同一套([fileTypeIconWidget])。
  Widget _buildFileTypeIcon(String filePath) => fileTypeIconWidget(filePath.split('/').last, size: 14);

  /// 一个编辑面板:只订阅它自己的 controller 和外观设置。按键 / 光标移动只重建这一块,
  /// 标签栏等外层不动(标签上的「已修改」圆点随会话层的 dirty 变化刷新)。
  Widget _paneFor({
    required CodeEditorController controller,
    required ScrollController verticalScroll,
    required ScrollController horizontalScroll,
    required String filePath,
    required List<EditorDiagnostic> diagnostics,
    required FocusNode focusNode,
    required ImeTextInputBridge? imeBridge,
    required bool isPrimary,
  }) {
    return ListenableBuilder(
      listenable: Listenable.merge([_appearance, controller, _highlighterOf(controller).repaint]),
      builder: (context, _) => _buildPane(
        controller: controller,
        verticalScroll: verticalScroll,
        horizontalScroll: horizontalScroll,
        filePath: filePath,
        diagnostics: diagnostics,
        focusNode: focusNode,
        imeBridge: imeBridge,
        isPrimary: isPrimary,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _dropClosedDocuments();
    final isSplit = widget.splitDirection != SplitDirection.none && widget.secondaryTab != null;
    Widget primary() => _paneFor(
          controller: _controller,
          verticalScroll: _verticalScroll,
          horizontalScroll: _horizontalScroll,
          filePath: widget.activeFile,
          diagnostics: widget.diagnostics,
          focusNode: _focusNode,
          imeBridge: _imeBridge,
          isPrimary: true,
        );
    Widget secondary() => _paneFor(
          controller: widget.secondaryTab!.controller,
          verticalScroll: widget.secondaryTab!.verticalScroll,
          horizontalScroll: widget.secondaryTab!.horizontalScroll,
          filePath: widget.secondaryTab!.filePath,
          diagnostics: widget.secondaryTab!.diagnostics,
          focusNode: _secondaryFocusNode,
          imeBridge: _secondaryImeBridge,
          isPrimary: false,
        );

    // 没有外部提供的 dirty 查询时,标签栏的「已修改」圆点只能看 controller:这时才让它订阅 controller。
    final tabBar = widget.isTabDirty != null
        ? _buildTabBar()
        : ListenableBuilder(listenable: _controller, builder: (context, _) => _buildTabBar());

    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      // 焦点在查找框上时,冒泡上来的按键不归编辑器(否则会把字插进编辑器);查找框自己处理回车 / Esc / ⌘G
      onKeyEvent: (node, event) =>
          node.hasPrimaryFocus ? _handlePaneKeyEvent(_controller, _imeBridge, event, isPrimary: true) : KeyEventResult.ignored,
      child: Container(
        color: IntelliJTheme.editorBg,
        child: Column(
          children: [
            // 1. Tab Bar
            tabBar,
            if (widget.activeFile.isNotEmpty && !isSpecialTabId(widget.activeFile))
              widget.bannerBuilder?.call(widget.activeFile) ?? const SizedBox.shrink(),

            // 2. Editor Panes(非文件标签换成它自己的内容,比如差异视图)
            Expanded(
              child: widget.specialTabBuilder?.call(widget.activeFile) ??
                  (!isSplit
                      ? _markdownAware(primary)
                      : widget.splitDirection == SplitDirection.horizontal
                          ? Row(
                              children: [
                                Expanded(child: primary()),
                                Container(width: 1, color: IntelliJTheme.borderSubtle),
                                Expanded(child: secondary()),
                              ],
                            )
                          : Column(
                              children: [
                                Expanded(child: primary()),
                                Container(height: 1, color: IntelliJTheme.borderSubtle),
                                Expanded(child: secondary()),
                              ],
                            )),
            ),
          ],
        ),
      ),
    );
  }

  /// Markdown 文件按选的显示方式摆:编辑器 / 编辑器 | 预览 / 预览。其它文件就是编辑器。
  Widget _markdownAware(Widget Function() editor) {
    final file = widget.activeFile;
    if (!isMarkdownFile(file) || isSpecialTabId(file)) return editor();
    Widget preview({required bool synced}) => MarkdownPreview(
          key: ValueKey('markdown-preview-$file'),
          controller: _controller,
          filePath: file,
          root: widget.apiClient?.rootPath ?? '',
          scheme: _appearance.colorScheme,
          syncWith: synced ? _verticalScroll : null,
          onOpenFile: widget.onOpenFile,
          env: widget.markdownEnv,
        );
    return switch (_appearance.markdownMode) {
      MarkdownViewMode.editor => editor(),
      MarkdownViewMode.preview => preview(synced: false),
      MarkdownViewMode.split => Row(
          children: [
            Expanded(child: editor()),
            Container(width: 1, color: IntelliJTheme.borderSubtle),
            Expanded(child: preview(synced: true)),
          ],
        ),
    };
  }

  /// 标签栏右边的三个按钮:Editor Only / Editor and Preview / Preview Only(只有 Markdown 文件才显示)。
  Widget _markdownModeButtons() {
    Widget button(MarkdownViewMode mode, IconData icon, String tip) {
      final active = _appearance.markdownMode == mode;
      return Tooltip(
        message: tip,
        waitDuration: const Duration(milliseconds: 400),
        child: InkWell(
          key: ValueKey('markdown-mode-${mode.name}'),
          onTap: () => _appearance.setMarkdownMode(mode),
          borderRadius: BorderRadius.circular(5),
          child: Container(
            width: 26,
            height: 24,
            alignment: Alignment.center,
            decoration: active ? BoxDecoration(color: const Color(0xFF2F3236), borderRadius: BorderRadius.circular(5)) : null,
            child: Icon(icon, size: 16, color: active ? IntelliJTheme.textHigh : IntelliJTheme.icon),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          button(MarkdownViewMode.editor, Icons.notes, tr('仅编辑器', 'Editor Only')),
          button(MarkdownViewMode.split, Icons.chrome_reader_mode_outlined, tr('编辑器和预览', 'Editor and Preview')),
          button(MarkdownViewMode.preview, Icons.visibility_outlined, tr('仅预览', 'Preview Only')),
          const SizedBox(width: 4),
          Container(width: 1, height: 16, color: IntelliJTheme.border),
        ],
      ),
    );
  }

  Widget _buildTabBar() {
    EditorViewWidget.debugTabBarBuilds++;
    return Container(
      height: IntelliJMetrics.tabStrip,
      padding: const EdgeInsets.only(left: 6),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: IntelliJTheme.borderSubtle)),
      ),
      child: Row(
        children: [
          Expanded(
            child: ReorderableListView.builder(
              scrollDirection: Axis.horizontal,
              buildDefaultDragHandles: false,
              padding: EdgeInsets.zero,
              itemCount: widget.openTabs.length,
              onReorder: (oldIndex, newIndex) {
                widget.onReorderTabs?.call(oldIndex, newIndex);
              },
              itemBuilder: (context, index) {
                final path = widget.openTabs[index];
                final isDiffTab = path.startsWith(diffTabPrefix) || path.startsWith(prDiffTabPrefix);
                final isPrTimeline = path.startsWith(prTimelineTabPrefix);
                final fileName = widget.specialTabTitle?.call(path) ??
                    (path.startsWith(diffTabPrefix)
                        ? tr('提交: ${path.split('/').last}', 'Commit: ${path.split('/').last}')
                        : path.startsWith(prDiffTabPrefix)
                            ? tr('拉取请求 #${path.substring(prDiffTabPrefix.length)} 的差异', 'Diff for Pull Request #${path.substring(prDiffTabPrefix.length)}')
                            : isPrTimeline
                                ? tr('拉取请求 #${path.substring(prTimelineTabPrefix.length)}', 'Pull Request #${path.substring(prTimelineTabPrefix.length)}')
                                : path.split('/').last);
                final isActive = path == widget.activeFile;
                final isDirty = widget.isTabDirty?.call(path) ?? (isActive && _controller.isDirty);

                return ReorderableDelayedDragStartListener(
                  key: ValueKey('tab_$path'),
                  index: index,
                  // 标签是一个个圆角块(IntelliJ 新 UI):选中的是蓝灰底,没有下划线;× 只在选中或悬停时出现
                  child: _HoverBuilder(
                    builder: (hovered) => Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 1, vertical: 4),
                      child: InkWell(
                        onTap: () => widget.onSelectTab(path),
                        borderRadius: BorderRadius.circular(6),
                        hoverColor: isActive ? Colors.transparent : IntelliJTheme.hoverBg,
                        child: Container(
                          padding: const EdgeInsets.only(left: 10, right: 6),
                          decoration: BoxDecoration(
                            color: isActive ? IntelliJTheme.tabActiveBg : null,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (isDiffTab)
                                const Icon(Icons.compare_arrows, size: 14, color: IntelliJTheme.accentBlue)
                              else if (isPrTimeline)
                                const PullRequestIcon(color: Color(0xFF5FB865), size: 14)
                              else
                                _buildFileTypeIcon(path),
                              const SizedBox(width: 6),
                              Text(
                                fileName,
                                style: TextStyle(
                                  color: isActive ? IntelliJTheme.textHigh : IntelliJTheme.textTab,
                                  fontSize: 13,
                                ),
                              ),
                              if (isDirty) ...[
                                const SizedBox(width: 5),
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: const BoxDecoration(
                                    color: Color(0xFF6CB4F8),
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ],
                              const SizedBox(width: 4),
                              SizedBox(
                                width: 16,
                                child: isActive || hovered
                                    ? InkWell(
                                        onTap: () => widget.onCloseTab(path),
                                        borderRadius: BorderRadius.circular(3),
                                        child: const Icon(Icons.close, size: 12, color: IntelliJTheme.textSecondary),
                                      )
                                    : null,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          if (isMarkdownFile(widget.activeFile) && !isSpecialTabId(widget.activeFile)) _markdownModeButtons(),
          // Split Pane Action Icons
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Tooltip(
                message: tr('向右拆分(水平)', 'Split Right (Horizontal)'),
                child: InkWell(
                  onTap: () => widget.onSplitChange?.call(
                    widget.splitDirection == SplitDirection.horizontal
                        ? SplitDirection.none
                        : SplitDirection.horizontal,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                    child: Icon(
                      Icons.vertical_split,
                      size: 14,
                      color: widget.splitDirection == SplitDirection.horizontal
                          ? IntelliJTheme.accentBlue
                          : IntelliJTheme.icon,
                    ),
                  ),
                ),
              ),
              Tooltip(
                message: tr('向下拆分(垂直)', 'Split Down (Vertical)'),
                child: InkWell(
                  onTap: () => widget.onSplitChange?.call(
                    widget.splitDirection == SplitDirection.vertical
                        ? SplitDirection.none
                        : SplitDirection.vertical,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                    child: Icon(
                      Icons.horizontal_split,
                      size: 14,
                      color: widget.splitDirection == SplitDirection.vertical
                          ? IntelliJTheme.accentBlue
                          : IntelliJTheme.icon,
                    ),
                  ),
                ),
              ),
              if (widget.splitDirection != SplitDirection.none)
                Tooltip(
                  message: tr('关闭拆分', 'Close Split'),
                  child: InkWell(
                    onTap: () => widget.onCloseSplit?.call(),
                    child: const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                      child: Icon(
                        Icons.close_fullscreen,
                        size: 13,
                        color: IntelliJTheme.icon,
                      ),
                    ),
                  ),
                ),
              const SizedBox(width: 4),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPane({
    required CodeEditorController controller,
    required ScrollController verticalScroll,
    required ScrollController horizontalScroll,
    required String filePath,
    required List<EditorDiagnostic> diagnostics,
    required FocusNode focusNode,
    required ImeTextInputBridge? imeBridge,
    required bool isPrimary,
  }) {
    final lines = controller.lines;
    final showGuides = _appearance.showIndentGuides;
    final highlighter = _highlightFor(controller, filePath, lines);
    // 按行号建好索引:行号栏 / 代码行每行直接查,不再各自把整张诊断列表扫一遍。
    final diagByLine = <int, List<EditorDiagnostic>>{};
    for (final d in diagnostics) {
      (diagByLine[d.line] ??= []).add(d);
    }

    Widget content = Column(
      children: [
        _buildSubHeader(
          lines.length,
          filePath: filePath,
          isPrimary: isPrimary,
          isDirty: controller.isDirty,
        ),
        if (_finds[controller] case final find? when find.open)
          FindBar(
            state: find..refresh(lines, controller.version),
            onQueryChanged: () => _onFindQueryChanged(controller),
            onNext: () => _findStep(controller, 1),
            onPrevious: () => _findStep(controller, -1),
            onClose: () => _closeFind(controller, focusNode),
            onKey: (event) => _handleFindKeys(controller, event),
          ),
        Expanded(
          child: ColoredBox(
          // 代码区底色跟随配色方案
          color: _appearance.colorScheme.background,
          child: Stack(
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) {
                        if (n is ScrollStartNotification || n is ScrollUpdateNotification) {
                          _dismissHoverPopup();
                          _dismissCompletion();
                          _clearCmdHover();
                        }
                        return false;
                      },
                      child: SingleChildScrollView(
                      controller: verticalScroll,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (_blame.containsKey(controller) && widget.apiClient != null)
                            BlameColumn(
                              data: _blame[controller]!.data,
                              loading: _blame[controller]!.loading,
                              appearance: _appearance,
                              totalLines: controller.folds.rowCount,
                              lineOfRow: controller.folds.lineOfRow,
                              lineHeight: _lineHeight,
                              menuBuilder: (line, commit) => blameMenu(
                                context: context,
                                commit: commit,
                                appearance: _appearance,
                                client: widget.apiClient!,
                                onClose: () => _toggleBlame(controller, filePath),
                                onShowInHistory: widget.onShowInHistory,
                              ),
                            ),
                          ContextMenuRegion(
                            menuBuilder: (pos) => _gutterMenu(
                              controller,
                              filePath,
                              controller.folds.lineOfRow(((pos.dy - 8) / _lineHeight).floor().clamp(0, controller.folds.rowCount - 1)),
                            ),
                            child: _buildGutter(
                              lines.length,
                              diagByLine: diagByLine,
                              controller: controller,
                              highlighter: highlighter,
                              makeTargets: _makeTargetsOf(controller, filePath),
                              onRunTarget: widget.onRunMakeTarget == null ? null : (t) => widget.onRunMakeTarget!(filePath, t),
                            ),
                          ),
                          _buildGitDiffStripe(
                            controller.folds,
                            hunks: isPrimary ? _diffHunks : const [],
                            onHunkTap: (hunk) {
                              if (isPrimary) {
                                setState(() {
                                  if (_activeHunkOverlay?.line == hunk.line) {
                                    _activeHunkOverlay = null;
                                  } else {
                                    _activeHunkOverlay = hunk;
                                  }
                                });
                              }
                            },
                          ),
                          Expanded(
                            child: LayoutBuilder(
                              builder: (context, viewport) => SingleChildScrollView(
                              controller: horizontalScroll,
                              scrollDirection: Axis.horizontal,
                              child: ContextMenuRegion(
                                // 右键点在选区外:光标先挪过去(同 IntelliJ),再弹菜单
                                onOpen: (local) {
                                  focusNode.requestFocus();
                                  final pos = _positionAt(local, lines, highlighter, controller.folds);
                                  final sel = controller.selection;
                                  if (sel.isCollapsed || pos < sel.start || sel.end < pos) controller.setCursor(pos);
                                  imeBridge?.syncState();
                                },
                                menuBuilder: (_) => _codeMenu(controller, filePath, imeBridge),
                                child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onDoubleTapDown: (details) {
                                  final pos = _positionAt(details.localPosition, lines, highlighter, controller.folds);
                                  controller.selectWord(pos);
                                  imeBridge?.syncState();
                                },
                                onPanStart: (details) {
                                  focusNode.requestFocus();
                                  final pos = _positionAt(details.localPosition, lines, highlighter, controller.folds);
                                  controller.setCursor(pos);
                                  imeBridge?.syncState();
                                },
                                onPanUpdate: (details) {
                                  final pos = _positionAt(details.localPosition, lines, highlighter, controller.folds);
                                  controller.setCursor(pos, extendSelection: true);
                                  imeBridge?.syncState();
                                },
                                // 光标在鼠标按下的那一刻就放过去(IntelliJ 如此)。用 Listener 而不是 onTapDown:
                                // 这里同时有双击(选词)和拖动(选区),单击要等手势竞争判定(约 100 ms)才触发,
                                // 点完光标「慢半拍」跟过来。Listener 放在手势识别的里层,先收到按下:
                                // 双击的第二下由双击识别随后选词,不会被这里放回光标。右键不动光标。
                                child: Listener(
                                behavior: HitTestBehavior.opaque,
                                onPointerDown: (event) {
                                  _dismissHoverPopup();
                                  _dismissCompletion();
                                  _clearSnippet();
                                  _clearCmdHover();
                                  if (event.buttons != kPrimaryButton) return;
                                  focusNode.requestFocus();
                                  imeBridge?.attach();
                                  final pos = _positionAt(event.localPosition, lines, highlighter, controller.folds);
                                  controller.setCursor(pos);
                                  imeBridge?.syncState();
                                  // ⌘+单击(其它平台 Ctrl+单击):转到声明,同 IntelliJ
                                  final keys = HardwareKeyboard.instance;
                                  final mod = defaultTargetPlatform == TargetPlatform.macOS ? keys.isMetaPressed : keys.isControlPressed;
                                  if (mod && !keys.isShiftPressed && !keys.isAltPressed && widget.onGotoDeclaration != null) {
                                    widget.onGotoDeclaration!(filePath, controller);
                                  }
                                },
                                // 代码区至少铺满视口:点击最长行右侧的空白也能把光标放到该行末尾。
                                // 高度按全部行数给足(滚动条长度正确),里面只摆视口附近的行。
                                child: MouseRegion(
                                cursor: _cmdHoverLink?.controller == controller ? SystemMouseCursors.click : SystemMouseCursors.text,
                                onHover: (e) => _onCodePointerHover(
                                  e,
                                  controller: controller,
                                  filePath: filePath,
                                  highlighter: highlighter,
                                  diagnostics: diagnostics,
                                ),
                                onExit: (_) => _onCodePointerExit(),
                                child: ConstrainedBox(
                                key: isPrimary ? _primaryCodeKey : _secondaryCodeKey,
                                constraints: BoxConstraints(minWidth: viewport.maxWidth),
                                child: SizedBox(
                                  width: _contentWidth(controller),
                                  height: controller.folds.rowCount * _lineHeight + 2 * _padV,
                                  child: VisibleLines(
                                    lineCount: controller.folds.rowCount,
                                    lineHeight: _lineHeight,
                                    topPadding: _padV,
                                    builder: (context, first, last) {
                                      // 第 first..last 个可见行对应的文档行(收起的段跳过)
                                      final rowLines = [for (var r = first; r <= last; r++) controller.folds.lineOfRow(r)];
                                      final guides = showGuides ? _indentLevelsForLines(lines, rowLines) : null;
                                      return Stack(
                                        clipBehavior: Clip.none,
                                        children: [
                                          for (var k = 0; k < rowLines.length; k++)
                                            Positioned(
                                              key: ValueKey(rowLines[k]),
                                              top: _padV + (first + k) * _lineHeight,
                                              left: _padH,
                                              height: _lineHeight,
                                              child: _buildCodeLine(
                                                rowLines[k],
                                                lines[rowLines[k]],
                                                guideLevel: guides?[k] ?? 0,
                                                controller: controller,
                                                highlighter: highlighter,
                                                diagnostics: diagByLine[rowLines[k]] ?? const [],
                                              ),
                                            ),
                                        ],
                                      );
                                    },
                                  ),
                                ),
                                ),
                                ), // MouseRegion
                              ), // Listener
                            ), // GestureDetector
                            ), // ContextMenuRegion
                            ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    ), // NotificationListener
                  ),
                  _buildRightErrorStripe(lines.length, diagnostics: diagnostics, controller: controller),
                ],
              ),
              if (isPrimary) _buildMiniDiffOverlay(),
              // 右上角的浮动按钮:让开右边的错误条
              if (widget.paneActionsBuilder?.call(filePath) case final actions?)
                Positioned(top: 8, right: errorStripeWidth + 8, child: actions),
            ],
          ),
          ),
        ),
      ],
    );

    if (!isPrimary) {
      return Focus(
        focusNode: focusNode,
        onKeyEvent: (node, event) =>
            node.hasPrimaryFocus ? _handlePaneKeyEvent(controller, imeBridge, event, isPrimary: false) : KeyEventResult.ignored,
        child: content,
      );
    }

    return content;
  }

  Widget _buildSubHeader(
    int lineCount, {
    required String filePath,
    required bool isPrimary,
    required bool isDirty,
  }) {
    final segments = filePath.split('/').where((s) => s.isNotEmpty).toList();

    // 和编辑区同一块底色(岛),只留底部一条细线
    return Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: IntelliJTheme.borderSubtle)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: !_appearance.showBreadcrumbs
                ? const SizedBox.shrink()
                : SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  if (widget.projectName.isNotEmpty) ...[
                    const Icon(Icons.folder_open, size: 12, color: IntelliJTheme.accentYellow),
                    const SizedBox(width: 4),
                    Text(widget.projectName, style: const TextStyle(color: IntelliJTheme.textMuted, fontSize: 11)),
                  ],
                  ...segments.map((seg) {
                    final isLast = seg == segments.last;
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 4),
                          child: Icon(Icons.chevron_right, size: 11, color: IntelliJTheme.textMuted),
                        ),
                        Text(
                          seg,
                          style: TextStyle(
                            color: isLast ? IntelliJTheme.textPrimary : IntelliJTheme.textMuted,
                            fontSize: 11,
                            fontWeight: isLast ? FontWeight.w500 : FontWeight.normal,
                          ),
                        ),
                      ],
                    );
                  }),
                  if (isPrimary && widget.activeSymbol != null && widget.activeSymbol!.isNotEmpty) ...[
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 4),
                      child: Icon(Icons.chevron_right, size: 11, color: IntelliJTheme.textMuted),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                      decoration: BoxDecoration(
                        color: const Color(0xFF353B48),
                        borderRadius: BorderRadius.circular(3),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('⌘', style: TextStyle(color: Color(0xFFFFC66D), fontSize: 10)),
                          const SizedBox(width: 3),
                          Text(
                            widget.activeSymbol!,
                            style: const TextStyle(color: Color(0xFFFFC66D), fontSize: 10, fontWeight: FontWeight.bold),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                tr('$lineCount 行 • UTF-8${isDirty ? ' • 已修改' : ''}', '$lineCount lines • UTF-8${isDirty ? ' • Modified' : ''}'),
                style: const TextStyle(color: IntelliJTheme.textMuted, fontSize: 10),
              ),
              if (!isPrimary) ...[
                const SizedBox(width: 8),
                InkWell(
                  onTap: () => widget.onCloseSplit?.call(),
                  child: Tooltip(
                    message: tr('关闭拆分窗格', 'Close Split Pane'),
                    child: const Icon(Icons.close, size: 13, color: IntelliJTheme.textMuted),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  /// 行号栏宽度:按最大行号的位数加宽(1000 行以上时四位数不再被截掉)。
  double _gutterWidthFor(int totalLines) {
    final digits = math.max(3, '$totalLines'.length);
    // 书签 14 + 左右留白 + 诊断圆点 10 + 数字
    return math.max(58, 2 + 14 + 10 + digits * _gutterDigitWidth + 8).ceilToDouble();
  }

  /// 鼠标在哪个窗格的行号栏上:展开着的段的折叠箭头只在这时显示(IntelliJ 新 UI 的做法),收起的段一直显示。
  final ValueNotifier<CodeEditorController?> _gutterHover = ValueNotifier(null);

  /// 折叠箭头那一栏的宽度。
  static const double foldMarkerWidth = 14;

  /// Makefile 里每个目标所在的行 → 目标名(行号栏的 ▶);不是 Makefile 或没接运行时为空。按文本版本缓存。
  final Map<CodeEditorController, (int, Map<int, String>)> _makeTargets = {};

  Map<int, String> _makeTargetsOf(CodeEditorController controller, String filePath) {
    if (widget.onRunMakeTarget == null || !isMakefileName(filePath)) return const {};
    final cached = _makeTargets[controller];
    if (cached != null && cached.$1 == controller.version) return cached.$2;
    _makeTargets.removeWhere((c, _) => c.isDisposed);
    final map = {for (final t in parseMakeTargets(controller.text)) if (!t.special) t.line: t.name};
    _makeTargets[controller] = (controller.version, map);
    return map;
  }

  Widget _buildGutter(
    int totalLines, {
    required Map<int, List<EditorDiagnostic>> diagByLine,
    required CodeEditorController controller,
    required DocumentHighlighter highlighter,
    Map<int, String> makeTargets = const {},
    void Function(String target)? onRunTarget,
  }) {
    final bookmarks = controller.bookmarks;
    final showNumbers = _appearance.showLineNumbers;
    final folds = controller.folds;
    return MouseRegion(
      onEnter: (_) => _gutterHover.value = controller,
      onExit: (_) {
        if (_gutterHover.value == controller) _gutterHover.value = null;
      },
      child: Container(
        // 关掉行号后仍留出书签 / 诊断标记的位置。
        width: (showNumbers ? _gutterWidthFor(totalLines) : 30) + foldMarkerWidth,
        padding: const EdgeInsets.symmetric(vertical: 8),
        color: _appearance.colorScheme.background,
        child: SizedBox(
          height: folds.rowCount * _lineHeight,
          child: VisibleLines(
            lineCount: folds.rowCount,
            lineHeight: _lineHeight,
            topPadding: 8,
            builder: (context, first, last) {
              final rowLines = [for (var r = first; r <= last; r++) folds.lineOfRow(r)];
              final regions = rowLines.isEmpty ? const <FoldRange>[] : highlighter.foldsIn(rowLines.first, rowLines.last + 1);
              final byStart = {for (final r in regions) r.start: r};
              // 语法树稳定了:核对收起的段(花括号删了的展开、结束行跟上)。不能在构建时改状态,放到这一帧之后
              if (folds.hasCollapsed && highlighter.treeSettled && rowLines.isNotEmpty) {
                final from = rowLines.first, to = rowLines.last + 1;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!controller.isDisposed) controller.reconcileFolds(highlighter.foldsIn(from, to), from, to);
                });
              }
              return Stack(
                children: [
                  for (var k = 0; k < rowLines.length; k++)
                    Positioned(
                      key: ValueKey(rowLines[k]),
                      top: (first + k) * _lineHeight,
                      left: 0,
                      right: 0,
                      height: _lineHeight,
                      child: _gutterRow(
                        rowLines[k],
                        diagByLine[rowLines[k]] ?? const [],
                        bookmarks,
                        showNumbers,
                        // Makefile 的目标行:▶ 运行(占折叠箭头那一栏,Makefile 没有折叠)
                        fold: onRunTarget != null && makeTargets.containsKey(rowLines[k])
                            ? _runMarker(makeTargets[rowLines[k]]!, onRunTarget)
                            : _foldMarker(controller, rowLines[k], byStart[rowLines[k]]),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  /// 行号栏里的折叠箭头:收起的段一直显示 ›,展开着的段鼠标在行号栏上时显示 ⌄。点一下收起 / 展开。
  Widget _foldMarker(CodeEditorController controller, int line, FoldRange? region) {
    if (controller.folds.isCollapsed(line)) {
      return _foldArrow(Icons.chevron_right, () => controller.expandFold(line), key: const ValueKey('fold-collapsed'));
    }
    if (region == null) return const SizedBox(width: foldMarkerWidth);
    return ValueListenableBuilder<CodeEditorController?>(
      valueListenable: _gutterHover,
      builder: (context, hovered, _) => hovered == controller
          ? _foldArrow(Icons.expand_more, () => controller.collapseFold(region), key: const ValueKey('fold-expanded'))
          : const SizedBox(width: foldMarkerWidth),
    );
  }

  /// 行号栏的运行按钮(绿色 ▶)。
  Widget _runMarker(String target, void Function(String target) onRun) => Tooltip(
        message: tr("运行 'make $target'", "Run 'make $target'"),
        waitDuration: const Duration(milliseconds: 400),
        child: _foldArrow(Icons.play_arrow, () => onRun(target), key: ValueKey('make-run-$target'), color: const Color(0xFF5FB865)),
      );

  Widget _foldArrow(IconData icon, VoidCallback onTap, {Key? key, Color? color}) => MouseRegion(
        key: key,
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: foldMarkerWidth,
            child: Icon(icon, size: 14, color: color ?? _appearance.colorScheme.lineNumber),
          ),
        ),
      );

  Widget _gutterRow(int index, List<EditorDiagnostic> lineDiags, Map<int, String?> bookmarks, bool showNumbers, {Widget? fold}) {
    final hasError = lineDiags.any((d) => d.isError);
    final hasWarning = lineDiags.any((d) => d.isWarning);
    final hasBookmark = bookmarks.containsKey(index);
    final mnemonic = bookmarks[index];
    return SizedBox(
      height: _lineHeight,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          const SizedBox(width: 2),
          SizedBox(
            width: 14,
            child: !hasBookmark
                ? null
                : mnemonic == null
                    ? const Icon(Icons.bookmark, size: 13, color: Color(0xFF8C9AB8))
                    : Container(
                        height: 14,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: const Color(0xFF3C4A63),
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(color: const Color(0xFF8C9AB8)),
                        ),
                        child: Text(
                          mnemonic,
                          style: const TextStyle(color: IntelliJTheme.textHigh, fontSize: 9, fontWeight: FontWeight.bold),
                        ),
                      ),
          ),
          const Spacer(),
          if (hasError)
            Tooltip(
              message: lineDiags.firstWhere((d) => d.isError).message,
              child: Container(
                width: 6,
                height: 6,
                margin: const EdgeInsets.only(right: 4),
                decoration: const BoxDecoration(
                  color: Color(0xFFF97A7A),
                  shape: BoxShape.circle,
                ),
              ),
            )
          else if (hasWarning)
            Tooltip(
              message: lineDiags.firstWhere((d) => d.isWarning).message,
              child: Container(
                width: 6,
                height: 6,
                margin: const EdgeInsets.only(right: 4),
                decoration: const BoxDecoration(
                  color: Color(0xFFE5C07B),
                  shape: BoxShape.circle,
                ),
              ),
            ),
          if (showNumbers)
            Text('${index + 1}', style: _gutterNumberStyle),
          const SizedBox(width: 4),
          fold ?? const SizedBox(width: foldMarkerWidth),
        ],
      ),
    );
  }

  static const int _indentUnit = 4;

  /// [first]..[last] 每行的缩进层级(按 4 列一级,tab 记 4 列)。空行取上下非空行中较小的层级,
  /// 这样代码块中间的空行也有连续的参考线。只看可见行及其邻近的非空行,不扫整个文件。
  /// [rowLines](按可见行排、收起的段之间不连续)每行的缩进层级:按连续的几段分别算。
  static List<int> _indentLevelsForLines(List<String> lines, List<int> rowLines) {
    final out = <int>[];
    var k = 0;
    while (k < rowLines.length) {
      var j = k;
      while (j + 1 < rowLines.length && rowLines[j + 1] == rowLines[j] + 1) {
        j++;
      }
      out.addAll(_indentLevelsRange(lines, rowLines[k], rowLines[j]));
      k = j + 1;
    }
    return out;
  }

  static List<int> _indentLevelsRange(List<String> lines, int first, int last) {
    if (last < first) return const [];
    int? levelOf(int i) => lines[i].trim().isEmpty ? null : _indentOf(lines[i]);
    final out = List<int>.filled(last - first + 1, 0);
    int? prev;
    for (var j = first - 1; j >= 0; j--) {
      final l = levelOf(j);
      if (l != null) {
        prev = l;
        break;
      }
    }
    int? next;
    var nextAt = -1; // 已找到的「下一个非空行」位置,连续空行共用
    for (var i = first; i <= last; i++) {
      final l = levelOf(i);
      if (l != null) {
        prev = l;
        out[i - first] = l;
        continue;
      }
      if (nextAt <= i) {
        next = null;
        for (var j = i + 1; j < lines.length; j++) {
          final n = levelOf(j);
          if (n != null) {
            next = n;
            nextAt = j;
            break;
          }
        }
        if (next == null) nextAt = lines.length;
      }
      out[i - first] = (prev == null || next == null) ? 0 : (prev < next ? prev : next);
    }
    return out;
  }

  static int _indentOf(String l) {
    var cols = 0;
    for (final c in l.codeUnits) {
      if (c == 0x20) {
        cols++;
      } else if (c == 0x09) {
        cols += _indentUnit;
      } else {
        break;
      }
    }
    return cols ~/ _indentUnit;
  }

  /// 代码区右键菜单(照 IntelliJ 编辑区的右键菜单,一项项补)。
  List<Widget> _codeMenu(CodeEditorController controller, String filePath, ImeTextInputBridge? imeBridge) {
    MenuSerializableShortcut? shortcutOf(String id) =>
        (widget.keymap ?? _defaultKeymap).shortcutsOf(id).firstOrNull?.activator as MenuSerializableShortcut?;
    final meta = defaultTargetPlatform == TargetPlatform.macOS;
    return [
      MenuItemButton(
        shortcut: SingleActivator(LogicalKeyboardKey.keyX, meta: meta, control: !meta),
        onPressed: () {
          controller.cut();
          imeBridge?.syncState();
        },
        child: Text(tr('剪切', 'Cut')),
      ),
      MenuItemButton(
        shortcut: SingleActivator(LogicalKeyboardKey.keyC, meta: meta, control: !meta),
        onPressed: controller.copy,
        child: Text(tr('复制', 'Copy')),
      ),
      MenuItemButton(
        shortcut: SingleActivator(LogicalKeyboardKey.keyV, meta: meta, control: !meta),
        onPressed: () {
          controller.paste();
          imeBridge?.syncState();
        },
        child: Text(tr('粘贴', 'Paste')),
      ),
      SubmenuButton(
        menuChildren: [
          MenuItemButton(
            key: const ValueKey('editor-copy-reference'),
            shortcut: shortcutOf(KeymapIds.copyReference),
            onPressed: widget.onCopyReference == null ? null : () => widget.onCopyReference!(filePath, controller),
            child: Text(tr('复制引用', 'Copy Reference')),
          ),
        ],
        child: Text(tr('复制/粘贴特殊', 'Copy / Paste Special')),
      ),
    ];
  }

  /// 行号栏右键菜单。
  List<Widget> _gutterMenu(CodeEditorController controller, String filePath, int line) {
    final hasBookmark = controller.hasBookmark(line);
    final mnemonic = controller.bookmarks[line];
    final blameOn = _blame.containsKey(controller);
    return [
      MenuItemButton(
        onPressed: widget.apiClient == null ? null : () => _toggleBlame(controller, filePath),
        child: Text(blameOn ? tr('关闭注解', 'Close Annotations') : tr('使用 Git Blame 注解', 'Annotate with Git Blame')),
      ),
      const MenuDivider(),
      MenuItemButton(
        shortcut: const SingleActivator(LogicalKeyboardKey.f3),
        onPressed: () => controller.toggleBookmark(line),
        child: Text(hasBookmark ? tr('移除书签', 'Remove Bookmark') : tr('添加书签', 'Add Bookmark')),
      ),
      MenuItemButton(
        shortcut: const SingleActivator(LogicalKeyboardKey.f3, alt: true),
        onPressed: () => _editMnemonic(controller, line),
        child: Text(mnemonic == null ? tr('添加助记书签…', 'Add Mnemonic Bookmark…') : tr('编辑助记书签…', 'Edit Mnemonic Bookmark…')),
      ),
      const MenuDivider(),
      SubmenuButton(
        menuChildren: [
          CheckboxMenuButton(
            value: _appearance.showLineNumbers,
            onChanged: (_) => _appearance.toggleLineNumbers(),
            child: Text(tr('显示行号', 'Show Line Numbers')),
          ),
          CheckboxMenuButton(
            value: _appearance.showIndentGuides,
            onChanged: (_) => _appearance.toggleIndentGuides(),
            child: Text(tr('显示缩进参考线', 'Show Indent Guides')),
          ),
          CheckboxMenuButton(
            value: _appearance.showBreadcrumbs,
            onChanged: (_) => _appearance.toggleBreadcrumbs(),
            child: Text(tr('痕迹导航', 'Breadcrumbs')),
          ),
        ],
        child: Text(tr('外观', 'Appearance')),
      ),
    ];
  }

  Future<void> _editMnemonic(CodeEditorController controller, int line) async {
    final current = controller.bookmarks[line];
    final taken = {for (final m in controller.bookmarks.values) if (m != null) m};
    final picked = await pickMnemonic(context, current: current, taken: taken);
    if (picked == null || !mounted) return;
    controller.setMnemonicBookmark(line, picked);
  }

  /// ⌘L:弹「转到行:列」,确定后光标跳过去(收起的段会展开)、那一行滚到可视区上三分之一,焦点回编辑器。
  Future<void> _goToLine(CodeEditorController controller) async {
    final focus = identical(controller, _controller) ? _focusNode : _secondaryFocusNode;
    final cur = controller.cursorPosition;
    final at = await showGoToLineDialog(context, line: cur.line, col: cur.col, lineLengths: [for (final l in controller.lines) l.length]);
    if (!mounted) return;
    if (at != null) {
      if (at.line != cur.line) widget.onBeforeJump?.call();
      _jumpToLine(controller, at.line, col: at.col);
    }
    focus.requestFocus();
  }

  void _jumpToLine(CodeEditorController controller, int line, {int col = 0}) {
    controller.setCursor(EditorPosition(line, col)); // 落在收起的段里会先展开
    final scroll = identical(controller, _controller) ? _verticalScroll : widget.secondaryTab?.verticalScroll;
    if (scroll == null || !scroll.hasClients) return;
    final row = controller.folds.rowOfLine(line);
    final target = (row * _lineHeight - scroll.position.viewportDimension / 3).clamp(0.0, scroll.position.maxScrollExtent);
    scroll.jumpTo(target);
  }

  /// 打开 / 关闭 blame 注释。打开期间文本变化会防抖重算(带上未保存的内容),行号始终对得上。
  void _toggleBlame(CodeEditorController controller, String filePath) {
    final existing = _blame.remove(controller);
    if (existing != null) {
      existing.dispose(controller);
      setState(() {});
      return;
    }
    final session = _BlameSession();
    session.listener = () {
      session.timer?.cancel();
      session.timer = Timer(const Duration(milliseconds: 600), () => _loadBlame(controller, filePath, session));
    };
    controller.addTextListener(session.listener!);
    setState(() => _blame[controller] = session);
    _loadBlame(controller, filePath, session);
  }

  Future<void> _loadBlame(CodeEditorController controller, String filePath, _BlameSession session) async {
    final client = widget.apiClient;
    if (client == null) return;
    setState(() => session.loading = true);
    final data = await BlameData.load(client, filePath, contents: controller.isDirty ? controller.text : null);
    if (!mounted || _blame[controller] != session) return;
    setState(() {
      session.loading = false;
      session.data = data;
    });
    if (data == null) {
      showNotice(context, tr('无法获取 Git Blame: $filePath 不在 Git 仓库中或尚未提交', 'Cannot get Git Blame: $filePath is not in a Git repository or not committed yet'), error: true);
      _blame.remove(controller)?.dispose(controller);
      setState(() {});
    }
  }

  Widget _buildGitDiffStripe(
    FoldState folds, {
    required List<GitLineDiff> hunks,
    required ValueChanged<GitLineDiff> onHunkTap,
  }) {
    // 按行号(1 起)索引,每行直接查。
    final byLine = {for (final h in hunks) h.line: h};
    return Container(
      width: 5,
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: SizedBox(
        height: folds.rowCount * _lineHeight,
        child: VisibleLines(
        lineCount: folds.rowCount,
        lineHeight: _lineHeight,
        topPadding: 8,
        builder: (context, first, last) => Stack(
        children: [for (var index = first; index <= last; index++)
          if (byLine[folds.lineOfRow(index) + 1] case final hunk?)
            Positioned(
              key: ValueKey(index),
              top: index * _lineHeight,
              left: 0,
              right: 0,
              height: _lineHeight,
              child: _stripeCell(hunk, onHunkTap),
            ),
        ],
        ),
        ),
      ),
    );
  }

  Widget _stripeCell(GitLineDiff hunk, ValueChanged<GitLineDiff> onHunkTap) {
    final color = switch (hunk.kind) {
      DiffHunkKind.added => const Color(0xFF59A869),
      DiffHunkKind.modified => const Color(0xFF3574F0),
      DiffHunkKind.deleted => const Color(0xFFDB5860),
    };
    return Tooltip(
      message: tr('${_hunkKindLabel(hunk.kind)}(第 ${hunk.line} 行)- 点击查看差异', '${_hunkKindLabel(hunk.kind)} (Line ${hunk.line}) - Click to inspect diff'),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onHunkTap(hunk),
        child: Container(height: _lineHeight, color: color),
      ),
    );
  }

  Widget _buildMiniDiffOverlay() {
    if (_activeHunkOverlay == null) return const SizedBox.shrink();
    final hunk = _activeHunkOverlay!;
    final topOffset = (_controller.folds.rowOfLine(hunk.line - 1) * _lineHeight).clamp(0.0, 450.0);

    Color badgeColor = const Color(0xFF3574F0);
    if (hunk.kind == DiffHunkKind.added) badgeColor = const Color(0xFF59A869);
    if (hunk.kind == DiffHunkKind.deleted) badgeColor = const Color(0xFFDB5860);

    return Positioned(
      top: topOffset,
      left: 56,
      right: 20,
      child: Material(
        elevation: 8,
        color: Colors.transparent,
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xFF2B2D30),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: badgeColor, width: 1.2),
            boxShadow: const [
              BoxShadow(color: Colors.black54, blurRadius: 10, offset: Offset(0, 4)),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: const BoxDecoration(
                  color: Color(0xFF1E1F22),
                  borderRadius: BorderRadius.vertical(top: Radius.circular(5)),
                  border: Border(bottom: BorderSide(color: Color(0xFF393B40))),
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: badgeColor.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(3),
                        border: Border.all(color: badgeColor, width: 0.8),
                      ),
                      child: Text(
                        _hunkKindLabel(hunk.kind),
                        style: TextStyle(color: badgeColor, fontSize: 10, fontWeight: FontWeight.bold),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      tr('第 ${hunk.line} 行', 'Line ${hunk.line}'),
                      style: const TextStyle(color: IntelliJTheme.textPrimary, fontSize: 11, fontWeight: FontWeight.w600),
                    ),
                    const Spacer(),
                    InkWell(
                      onTap: () async {
                        final client = widget.apiClient;
                        if (client != null) {
                          await client.gitRevertFile(widget.activeFile);
                        }
                        widget.onRevertFile?.call(widget.activeFile);
                        setState(() {
                          _activeHunkOverlay = null;
                        });
                        _fetchDiffHunks();
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: const Color(0xFF353B48),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: const Color(0xFF4C5052), width: 0.8),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.undo, size: 11, color: Color(0xFF6CB4F8)),
                            const SizedBox(width: 4),
                            Text(tr('还原', 'Revert'), style: const TextStyle(color: Color(0xFF6CB4F8), fontSize: 10, fontWeight: FontWeight.w600)),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      onTap: () => setState(() => _activeHunkOverlay = null),
                      child: const Icon(Icons.close, size: 14, color: IntelliJTheme.textMuted),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (hunk.originalContent.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        color: const Color(0xFF3C1F24),
                        child: Text(
                          '- ${hunk.originalContent}',
                          style: const TextStyle(
                            color: Color(0xFFFF8B8B),
                            fontFamily: 'monospace',
                            fontSize: 11,
                          ),
                        ),
                      ),
                    if (hunk.newContent.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        color: const Color(0xFF1D3528),
                        child: Text(
                          '+ ${hunk.newContent}',
                          style: const TextStyle(
                            color: Color(0xFF70D28E),
                            fontFamily: 'monospace',
                            fontSize: 11,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCodeLine(
    int lineIndex,
    String lineText, {
    required CodeEditorController controller,
    required DocumentHighlighter highlighter,
    required List<EditorDiagnostic> diagnostics,
    int guideLevel = 0,
  }) {
    final hl = highlighter;

    final lineDiags = diagnostics.where((d) => d.line == lineIndex).toList();
    // 没用到的变量 / 字段 / import:文字变灰,不画下划线(IntelliJ 的做法)
    var spans = colorDiagnosticRanges(hl.spansAt(lineIndex), lineText, lineDiags, lineIndex);
    final cmdLink = _cmdHoverLink;
    if (cmdLink != null && cmdLink.controller == controller && cmdLink.line == lineIndex) {
      spans = underlineSpanRange(spans, cmdLink.start, cmdLink.end);
    }
    final hasWarning = lineDiags.any((d) => d.isWarning);

    final sel = controller.selection;
    final isLineSelected = !sel.isCollapsed && lineIndex >= sel.start.line && lineIndex <= sel.end.line;

    int selStartCol = 0;
    int selEndCol = 0;
    if (isLineSelected) {
      if (sel.start.line == sel.end.line) {
        selStartCol = sel.start.col;
        selEndCol = sel.end.col;
      } else if (lineIndex == sel.start.line) {
        selStartCol = sel.start.col;
        selEndCol = lineText.length;
      } else if (lineIndex == sel.end.line) {
        selStartCol = 0;
        selEndCol = sel.end.col;
      } else {
        selStartCol = 0;
        selEndCol = lineText.length;
      }
    }

    final isCaretLine = lineIndex == controller.cursorPosition.line;
    final caretCol = controller.cursorPosition.col;

    Widget lineContent = SizedBox(
      height: _lineHeight,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // 0. 缩进参考线:每个缩进层级一条细竖线(含空行,取上下文的层级)。
          for (var k = 0; k < guideLevel; k++)
            Positioned(
              left: k * _indentUnit * _charWidth,
              top: 0,
              bottom: 0,
              child: Container(width: 1, color: _appearance.colorScheme.indentGuide),
            ),

          // 0.5 查找的匹配(查找条开着时):整块底色,当前那个另有选区盖在上面
          if (_finds[controller] case final find? when find.open)
            for (final m in find.byLine[lineIndex] ?? const <FindMatch>[])
              Positioned(
                left: _xForCol(hl, lineIndex, lineText, m.start),
                width: _xForCol(hl, lineIndex, lineText, m.end) - _xForCol(hl, lineIndex, lineText, m.start),
                top: 1,
                bottom: 1,
                // 当前那个(选中的)再加一圈蓝框,同 IntelliJ
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF32593D),
                    borderRadius: BorderRadius.circular(2),
                    border: find.current >= 0 && find.current < find.matches.length && find.matches[find.current] == m
                        ? Border.all(color: IntelliJTheme.caret)
                        : null,
                  ),
                ),
              ),

          // 1. Selection Highlight Box
          if (isLineSelected && selEndCol > selStartCol)
            Positioned(
              left: _xForCol(hl, lineIndex, lineText, selStartCol),
              width: _xForCol(hl, lineIndex, lineText, selEndCol) - _xForCol(hl, lineIndex, lineText, selStartCol),
              top: 0,
              bottom: 0,
              child: Container(
                color: _appearance.colorScheme.selection,
              ),
            ),

          // 2. Syntax Token Text(收起的段:行尾接一个「...」块和结尾的括号,点一下展开)
          if (controller.folds.collapsedEndAt(lineIndex) case final foldEnd?)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                RichText(
                  text: TextSpan(style: _codeStyle.copyWith(color: _appearance.colorScheme.foreground), children: spans),
                  softWrap: false,
                  overflow: TextOverflow.clip,
                ),
                _foldPlaceholder(controller, lineIndex, foldEnd),
              ],
            )
          else
            RichText(
              text: TextSpan(style: _codeStyle.copyWith(color: _appearance.colorScheme.foreground), children: spans),
              softWrap: false,
              overflow: TextOverflow.clip,
            ),

          // 3. Caret (Blinking Cursor)
          if (isCaretLine)
            Positioned(
              left: _xForCol(hl, lineIndex, lineText, caretCol),
              top: 2,
              bottom: 2,
              // 只有这一块随闪烁重绘
              child: _ImeCaretAnchor(
                bridge: identical(controller, _controller)
                    ? _imeBridge
                    : (identical(controller, widget.secondaryTab?.controller) ? _secondaryImeBridge : null),
                child: ValueListenableBuilder<bool>(
                  valueListenable: controller.caretBlink,
                  builder: (context, visible, _) => Container(
                    width: 2,
                    color: visible ? _appearance.colorScheme.caret : Colors.transparent,
                  ),
                ),
              ),
            ),

          // 4. Diagnostic Squiggle
          // 只有普通警告画下划线;错误是把出问题的词染红(见 colorDiagnosticRanges),没用到的符号是变灰
          if (hasWarning)
            Positioned(
              left: 0,
              right: 0,
              bottom: 2,
              child: Container(
                height: 2,
                decoration: const BoxDecoration(
                  border: Border(bottom: BorderSide(color: Color(0xFFE5C07B), width: 1.5)),
                ),
              ),
            ),
        ],
      ),
    );

    // 没用到的变量 / 字段 / import 只变灰,不弹提示(IntelliJ 也是这样);
    // 这一行里如果还有真正的错误 / 警告,提示显示它们的消息。
    final tipDiags = lineDiags.where((d) => !d.isUnnecessary);
    if (tipDiags.isNotEmpty) {
      final diag = tipDiags.first;
      return Tooltip(
        message: '[${diag.code ?? (diag.isError ? tr('错误', 'Error') : tr('警告', 'Warning'))}] ${diag.message}',
        child: lineContent,
      );
    }

    return lineContent;
  }



  /// 收起的段在起始行行尾显示的「...」块(IntelliJ 的折叠占位),后面接上结束行开头的右括号 / 注释结尾。
  Widget _foldPlaceholder(CodeEditorController controller, int start, int end) {
    final lines = controller.lines;
    final last = end < lines.length ? lines[end].trimLeft() : '';
    final closes = ['}', ')', ']', '*/', '</', '>'].any(last.startsWith);
    return MouseRegion(
      key: const ValueKey('fold-placeholder'),
      cursor: SystemMouseCursors.click,
      // 按下就展开:外面的代码区有双击选词,用点击手势要等双击判定超时(约 300 ms)才轮到这里
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          if (e.buttons == kPrimaryButton) controller.expandFold(start);
        },
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 2),
              padding: const EdgeInsets.symmetric(horizontal: 4),
              decoration: BoxDecoration(
                color: _appearance.colorScheme.foreground.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(3),
              ),
              child: Text('...', style: _codeStyle.copyWith(color: _appearance.colorScheme.foreground.withValues(alpha: 0.7))),
            ),
            if (closes) Text(last, style: _codeStyle.copyWith(color: _appearance.colorScheme.foreground), softWrap: false),
          ],
        ),
      ),
    );
  }

  /// 编辑区最右边的错误条(IntelliJ 的 error stripe):错误 / 警告在整个文件里的位置。
  /// 用户要求窄一点:8px,标记条两边各留 1px。
  static const double errorStripeWidth = 8;

  /// 鼠标停在错误条的哪个标记上(显示它的提示、手形光标)。
  EditorDiagnostic? _stripeHover;

  /// 点错误条(IntelliJ 的做法):点在标记上跳到那个问题(行、列),点空白处滚到文件里对应的位置。
  Widget _buildRightErrorStripe(int totalLines, {required List<EditorDiagnostic> diagnostics, required CodeEditorController controller}) {
    final marks = [for (final d in diagnostics) if (!d.isUnnecessary) d];
    // 没有底色和边线:标记直接画在岛上(IntelliJ 新 UI)
    return SizedBox(
      width: errorStripeWidth,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final height = constraints.maxHeight;
          final hover = _stripeHover;
          void onHover(Offset p) {
            final d = errorStripeHit(marks, totalLines, height, p.dy);
            if (!identical(d, _stripeHover)) setState(() => _stripeHover = d);
          }

          void onTap(Offset p) {
            final d = errorStripeHit(marks, totalLines, height, p.dy);
            if (d != null) {
              _jumpToLine(controller, d.line, col: d.colStart);
            } else if (totalLines > 0 && height > 0) {
              _jumpToLine(controller, ((p.dy / height) * totalLines).floor().clamp(0, totalLines - 1));
            }
          }

          final stripe = Stack(
            children: [
              for (final d in marks)
                Positioned(
                  top: errorStripeMarkTop(d.line, totalLines, height),
                  left: 1,
                  right: 1,
                  child: Container(
                    height: 3,
                    decoration: BoxDecoration(
                      color: d.isError ? const Color(0xFFF97A7A) : const Color(0xFFE5C07B),
                      borderRadius: BorderRadius.circular(1),
                    ),
                  ),
                ),
            ],
          );
          return MouseRegion(
            key: const ValueKey('error-stripe'),
            cursor: hover != null ? SystemMouseCursors.click : MouseCursor.defer,
            onHover: (e) => onHover(e.localPosition),
            onExit: (_) {
              if (_stripeHover != null) setState(() => _stripeHover = null);
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (e) => onTap(e.localPosition),
              child: hover == null
                  ? stripe
                  : Tooltip(
                      message: tr('${hover.isError ? '错误' : '警告'}(第 ${hover.line + 1} 行):${hover.message}', '${hover.isError ? 'Error' : 'Warning'} (line ${hover.line + 1}): ${hover.message}'),
                      waitDuration: const Duration(milliseconds: 300),
                      child: stripe,
                    ),
            ),
          );
        },
      ),
    );
  }
}

/// 错误条上一个标记的顶边:按它所在行在整个文件里的比例(高 3px,不出界)。
double errorStripeMarkTop(int line, int totalLines, double height) =>
    (totalLines > 0 ? (line / totalLines) * height : 0.0).clamp(0.0, height < 4 ? 0.0 : height - 4);

/// 错误条上 [y] 处点到的问题:离得最近、相差不超过 5px 的标记;一样近时错误优先于警告。没点到返回 null。
EditorDiagnostic? errorStripeHit(List<EditorDiagnostic> marks, int totalLines, double height, double y) {
  EditorDiagnostic? best;
  var bestDist = double.infinity;
  for (final d in marks) {
    final dist = (errorStripeMarkTop(d.line, totalLines, height) + 1.5 - y).abs();
    if (dist > 5) continue;
    final better = dist < bestDist - 0.5 || (dist <= bestDist + 0.5 && d.isError && !(best?.isError ?? false));
    if (best == null || better) {
      best = d;
      bestDist = dist;
    }
  }
  return best;
}

class _BlameSession {
  BlameData? data;
  bool loading = false;
  Timer? timer;
  VoidCallback? listener;

  void dispose(CodeEditorController controller) {
    timer?.cancel();
    final l = listener;
    if (l != null) controller.removeTextListener(l);
  }
}

/// 给子树一个「鼠标是否在上面」的状态(编辑器标签的 × 只在悬停时出现)。
class _HoverBuilder extends StatefulWidget {
  const _HoverBuilder({required this.builder});

  final Widget Function(bool hovered) builder;

  @override
  State<_HoverBuilder> createState() => _HoverBuilderState();
}

class _HoverBuilderState extends State<_HoverBuilder> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: widget.builder(_hovered),
    );
  }
}

/// 改动块类型的显示名(行号栏色条的提示、改动块浮层的标签)。
String _hunkKindLabel(DiffHunkKind kind) => switch (kind) {
      DiffHunkKind.added => tr('新增', 'ADDED'),
      DiffHunkKind.modified => tr('修改', 'MODIFIED'),
      DiffHunkKind.deleted => tr('删除', 'DELETED'),
    };

/// 包住光标:每次画光标时把它在屏幕上的位置告诉输入法(候选窗跟着光标走)。
class _ImeCaretAnchor extends SingleChildRenderObjectWidget {
  const _ImeCaretAnchor({required this.bridge, super.child});

  final ImeTextInputBridge? bridge;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderImeCaretAnchor(bridge);

  @override
  void updateRenderObject(BuildContext context, _RenderImeCaretAnchor renderObject) => renderObject.bridge = bridge;
}

class _RenderImeCaretAnchor extends RenderProxyBox {
  _RenderImeCaretAnchor(this.bridge);

  ImeTextInputBridge? bridge;

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    bridge?.reportCaret(this);
  }
}
