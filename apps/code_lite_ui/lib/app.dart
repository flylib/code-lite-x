import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core/client/api_client.dart';
import 'core/state/layout_store.dart';
import 'core/state/project_context.dart';
import 'core/state/project_manager.dart';
import 'core/state/scopes.dart';
import 'core/plugins/plugin_manager.dart';
import 'core/state/settings_store.dart';
import 'core/keymap/keymap.dart';
import 'core/lsp/lsp.dart';
import 'core/platform/workspace_io.dart' as io;
import 'core/state/workspace_store.dart';
import 'core/theme/app_icons.dart';
import 'core/theme/intellij_theme.dart';
import 'core/theme/island.dart';
import 'features/make/make_panel.dart';
import 'features/make/make_store.dart';
import 'features/activity_stripe/activity_stripe_widget.dart';
import 'features/bottom_tools/bottom_tools_widget.dart';
import 'features/build_tools/build_tools_panel.dart';
import 'features/build_tools/build_tools_store.dart';
import 'features/commit/commit_panel.dart';
import 'features/commit/diff_tab.dart';
import 'features/editor/code_actions_popup.dart';
import 'features/editor/code_editor_controller.dart' show CodeEditorController, EditorPosition;
import 'features/editor/completion_popup.dart' show EditorCompletionProvider;
import 'features/editor/editor_appearance.dart';
import 'features/editor/disk_conflict_banner.dart';
import 'features/editor/editor_session_manager.dart';
import 'features/editor/editor_view_widget.dart';
import 'features/editor/lsp_overlay.dart' show EditorDiagnostic, diagnosticsCoveringRange;
import 'features/editor/open_in_browser.dart';
import 'features/editor/rename_symbol_dialog.dart';
import 'features/editor/usages_popup.dart';
import 'features/editor/workspace_edit.dart';
import 'features/git/branch_actions.dart';
import 'features/git/branch_store.dart';
import 'features/git/git_log_store.dart';
import 'features/plugins/plugin_banner.dart';
import 'features/projects/open_projects_panel.dart';
import 'features/project_explorer/project_explorer_widget.dart';
import 'features/pull_requests/pr_diff_tab.dart';
import 'features/pull_requests/pr_panel.dart';
import 'features/pull_requests/pr_store.dart';
import 'features/pull_requests/pr_timeline_tab.dart';
import 'features/project_explorer/structure_widget.dart';
import 'features/search/global_search_modal.dart';
import 'features/search/goto_file_dialog.dart';
import 'features/search/recent_files_dialog.dart';
import 'features/search/double_shift.dart';
import 'features/search/search_everywhere_dialog.dart';
import 'features/search/search_everywhere_sources.dart';
import 'features/editor/copy_reference.dart';
import 'features/editor/goto_declaration.dart';
import 'features/settings/settings_dialog.dart';
import 'features/status_bar/status_bar_widget.dart';
import 'features/terminal/terminal_store.dart';
import 'features/title_bar/branch_menu.dart';
import 'features/title_bar/operation_buttons.dart';
import 'core/l10n/l10n.dart';
import 'features/notifications/notifications.dart';
import 'features/title_bar/project_dialogs.dart';
import 'features/title_bar/project_menu.dart';
import 'features/title_bar/title_bar_widget.dart';
import 'features/tool_window/side_split_view.dart';
import 'features/tool_window/tool_window_actions.dart';

/// 应用根:建 store,挂 scope,之后不再持有可变 UI 状态。
///
/// 此前这里用 `_sessionManager.addListener(() => setState(...))`,
/// 每次按键重建整棵树(项目树、底部日志、右侧面板全都重建)。
/// 现在各区域各自订阅需要的 store,按键只重建编辑区。
class CodeLiteApp extends StatefulWidget {
  const CodeLiteApp({super.key});

  @override
  State<CodeLiteApp> createState() => _CodeLiteAppState();
}

class _CodeLiteAppState extends State<CodeLiteApp> {
  // 全局共享的:窗口布局、设置、插件、编辑器外观。每个打开的项目自己的状态在 ProjectContext 里。
  final LayoutStore _layout = LayoutStore();
  final EditorAppearance _appearance = EditorAppearance();
  /// 快捷键(默认键位同 IntelliJ,可在设置里改、可从 IntelliJ 导入),随设置文件保存。
  final KeymapStore _keymap = KeymapStore();
  late final SettingsStore _settings = SettingsStore(appearance: _appearance, layout: _layout, keymap: _keymap);
  late final PluginManager _plugins = PluginManager();
  /// 提示和错误:右下角弹卡片,错误另记最近 10 条(底部 Problems 工具窗)。所有项目共用一份。
  final NotificationCenter _notices = NotificationCenter();
  /// HTML 在浏览器里按 http://localhost:63342/<项目名>/<路径> 打开(同 IntelliJ):
  /// 地址由文件所在项目自己的服务器给出,那个服务器随项目关闭而关闭。
  late final BrowserService _browsers = BrowserService(
    urlFor: (root, file) async => _projects.find(root)?.context?.browserUrlFor(file),
  );

  /// 打开的项目:一个进程、多个项目同时留在内存里;切换只是换显示哪一份。
  late final ProjectManager _projects = ProjectManager(layout: _layout, plugins: _plugins, settings: _settings);

  @override
  void initState() {
    super.initState();
    // 自动保存:应用失去焦点(切到终端 / 浏览器)时立刻把改动写盘,外部工具看到的就是最新内容。
    _lifecycle = AppLifecycleListener(
      onInactive: _onLeaveForeground,
      onHide: _onLeaveForeground,
      onDetach: _onLeaveForeground,
      // 切回来时和磁盘对一遍(IntelliJ 的「激活窗口时同步文件」):在别处改过的文件,已打开的标签跟上
      onResume: () => _projects.active.sessions.syncWithDisk(),
    );
    L10n.language.addListener(_onLanguageChanged);
    _bootstrap();
  }

  /// 换了界面语言:所有元素(包括 const 的和开着的对话框)按新语言重画一遍,状态都留着。
  void _onLanguageChanged() {
    if (!mounted) return;
    void rebuild(Element e) {
      e.markNeedsBuild();
      e.visitChildren(rebuild);
    }

    (context as Element).visitChildren(rebuild);
  }

  late final AppLifecycleListener _lifecycle;

  /// 离开前台(切走 / 隐藏 / 退出):所有项目的改动写盘,同时记下标签、光标和滚动位置,下次打开项目时恢复。
  void _onLeaveForeground() => _projects.saveAll();

  Future<void> _bootstrap() async {
    // 先接入已装插件(着色规则、语言服务器启动方式),再恢复上次打开的项目
    _plugins.load();
    await _settings.load();
    await _projects.restore();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    L10n.language.removeListener(_onLanguageChanged);
    _projects.dispose(); // 先于设置 / 插件:各项目的状态要从它们那里摘掉自己
    _settings.dispose();
    _plugins.dispose();
    _layout.dispose();
    _appearance.dispose();
    _keymap.dispose();
    _notices.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 通知放在 MaterialApp 上面:对话框里发的提示也找得到
    return NotificationScope(
      center: _notices,
      child: MaterialApp(
      title: 'CodeLiteX',
      debugShowCheckedModeBanner: false,
      theme: IntelliJTheme.darkTheme,
      home: ListenableBuilder(
        listenable: _projects,
        builder: (context, _) {
          final project = _projects.active;
          // 换项目时整棵工作台重建:各面板的内部状态(文件树的滚动位置等)不会串到别的项目里
          return KeyedSubtree(
            key: ObjectKey(project),
            child: LayoutScope(
              notifier: _layout,
              child: WorkspaceScope(
                notifier: project.workspace,
                child: SessionScope(
                  notifier: project.sessions,
                  child: _Workbench(project: project, manager: _projects, settings: _settings, plugins: _plugins, browsers: _browsers),
                ),
              ),
            ),
          );
        },
      ),
      ),
    );
  }
}

class _Workbench extends StatelessWidget {
  const _Workbench({
    required this.project,
    required this.manager,
    required this.settings,
    required this.plugins,
    required this.browsers,
  });

  /// 正在显示的项目的全部状态。
  final ProjectContext project;
  final ProjectManager manager;
  final SettingsStore settings;
  final PluginManager plugins;
  final BrowserService browsers;

  ApiClient get client => project.client;
  TerminalStore get terminals => project.terminals;
  GitLogStore get gitLog => project.gitLog;
  BranchStore get branches => project.branches;
  BranchActions get branchActions => project.branchActions;
  PullRequestsStore get prs => project.prs;
  BuildToolsStore get buildTools => project.build;
  MakeStore get make => project.make;

  @override
  Widget build(BuildContext context) {
    final workspace = context.workspaceRead;
    final layout = context.layoutRead;
    final sessions = context.sessionRead;
    final notices = NotificationScope.maybeOf(context);

    return _AppMenuBar(
      settings: settings,
      plugins: plugins,
      manager: manager,
      branches: branches,
      branchActions: branchActions,
      // 快捷键改了(设置里改、从 IntelliJ 导入)立刻生效
      child: ListenableBuilder(
      listenable: settings.keymap ?? layout,
      builder: (context, child) => CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        // macOS 由系统菜单的 ⌘, 处理;其它平台没有菜单栏,用 IntelliJ 的 Ctrl+Alt+S。
        if (defaultTargetPlatform != TargetPlatform.macOS) ...{
          const SingleActivator(LogicalKeyboardKey.keyS, control: true, alt: true): () => showSettingsDialog(context, settings, plugins: plugins),
          const SingleActivator(LogicalKeyboardKey.comma, control: true): () => showSettingsDialog(context, settings, plugins: plugins),
        },
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true, shift: true): () => _openSearch(context),
        const SingleActivator(LogicalKeyboardKey.keyF, control: true, shift: true): () => _openSearch(context),
        const SingleActivator(LogicalKeyboardKey.keyR, meta: true, shift: true): () => _openSearch(context, replace: true),
        const SingleActivator(LogicalKeyboardKey.keyR, control: true, shift: true): () => _openSearch(context, replace: true),
        ..._keymapBindings(context, layout),
      },
      child: child!,
      ),
      child: DoubleShiftDetector(
        onDoubleShift: () => _searchEverywhere(context, layout),
        child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: IntelliJTheme.frameBg,
          // 提示和错误弹在右下角(右活动条左边、状态栏上面),盖在工作区上
          body: Stack(
            children: [
          Column(
            children: [
              // 标题栏订阅 workspace(当前文件、项目)和项目列表;分支那一块自己订阅 BranchStore。
              ListenableBuilder(
                listenable: Listenable.merge([workspace, manager]),
                builder: (context, _) => TitleBarWidget(
                  accent: workspace.rootPath == null ? null : projectColor(workspace.projectName),
                  onSearch: () => _openSearch(context),
                  onSettings: () => showSettingsDialog(context, settings, plugins: plugins),
                  projectChip: ProjectChip(
                    projectPath: workspace.rootPath,
                    openProjects: [for (final p in manager.projects) p.path],
                    recent: manager.recent,
                    home: io.homeDirectory(),
                    onSwitch: (path) => _openProject(context, manager, path),
                    onNewProject: () => _newProject(context, manager),
                    onOpen: () => _openFolder(context, manager),
                    onClone: () => _cloneRepository(context, manager),
                  ),
                  branchChip: BranchChip(store: branches, actions: branchActions),
                  operationButtons: OperationButtons(store: branches, actions: branchActions),
                ),
              ),

              Expanded(
                child: Row(
                  children: [
                    // 左活动条:订阅 layout,以及构建工具(检测到 Maven 等才出现它的按钮)。
                    ListenableBuilder(
                      listenable: Listenable.merge([layout, buildTools, make, settings.keymap]),
                      builder: (context, _) => ActivityStripeWidget(
                        buildToolTitle: buildTools.hasProjects ? buildTools.title : null,
                        showMake: make.hasMakefiles,
                        leftTool: layout.leftTool,
                        isLeftOpen: layout.isLeftOpen,
                        visibleTools: layout.visibleTools,
                        slotOf: layout.slotOf,
                        sideOf: layout.sideOf,
                        bottomTab: layout.bottomTab,
                        isBottomOpen: layout.isBottomOpen,
                        onSelectTool: layout.selectTool,
                        onSelectBottomTab: layout.selectBottomTab,
                        keymap: settings.keymap,
                      ),
                    ),

                    // 两条活动条之间:一块块圆角的「岛」(IntelliJ 的 Islands 布局),岛之间的缝可以拖动调整大小。
                    // 上面是 左工具窗 | 编辑区 | 右工具窗,下面是横跨整个宽度的底部工具窗。
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(top: 2, right: 2),
                        child: Column(
                          children: [
                            Expanded(
                              child: Row(
                                children: [
                                  // 侧边工具窗:layout 决定显示哪个(上下两块各一个时拆分显示),workspace 提供数据。
                                  _sideDock(ToolSide.left, layout, workspace, sessions),
                                  Expanded(child: Island(child: _EditorRegion(client: client, workspaceEdit: manager.active.workspaceEdit, gitLog: gitLog, prs: prs, make: make, plugins: plugins, browsers: browsers, keymap: settings.keymap))),
                                  _sideDock(ToolSide.right, layout, workspace, sessions),
                                ],
                              ),
                            ),
                            ListenableBuilder(
                              listenable: layout,
                              builder: (context, _) {
                                if (!layout.isBottomOpen) return const SizedBox.shrink();
                                return Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    _BottomResizeHandle(layout: layout),
                                    Island(
                                      child: BottomToolsWidget(
                                        activeTab: layout.bottomTab,
                                        onSelectTab: layout.selectBottomTab,
                                        client: client,
                                        terminals: terminals,
                                        gitLog: gitLog,
                                        repoName: workspace.projectName,
                                        height: layout.bottomHeight,
                                        // 点的时候才取当前项目的(切换项目后不会用到旧项目的)
                                        onPull: (ctx) => branchActions.update(ctx),
                                        onPush: (ctx) => branchActions.push(ctx),
                                        branches: branches,
                                        notices: notices,
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    ),

                    // 右活动条:始终显示(顶上是通知),停靠在右侧的工具窗按钮在下面。
                    ListenableBuilder(
                      listenable: Listenable.merge([layout, buildTools, make, settings.keymap, if (notices != null) notices]),
                      builder: (context, _) => RightStripeWidget(
                        buildToolTitle: buildTools.hasProjects ? buildTools.title : null,
                        showMake: make.hasMakefiles,
                        visibleTools: layout.visibleTools,
                        sideOf: layout.sideOf,
                        slotOf: layout.slotOf,
                        onSelectTool: layout.selectTool,
                        keymap: settings.keymap,
                        // 铃铛:有没看过的错误亮红点,点了打开底部的 Problems
                        hasNotification: notices?.unread ?? false,
                        notificationsOpen: layout.isBottomOpen && layout.bottomTab == BottomToolTab.problems,
                        onNotifications: () => layout.selectBottomTab(BottomToolTab.problems),
                        problemsOpen: layout.isBottomOpen && layout.bottomTab == BottomToolTab.problems,
                        onProblems: notices == null ? null : () => layout.selectBottomTab(BottomToolTab.problems),
                      ),
                    ),
                  ],
                ),
              ),

              // 状态栏:文件与诊断来自 workspace,行列号在内部订阅 controller。
              ListenableBuilder(
                listenable: workspace,
                builder: (context, _) => StatusBarWidget(
                  activeFile: workspace.activeFile,
                  diagnostics: workspace.diagnostics,
                  controller: sessions.activeTab?.controller,
                  client: client,
                ),
              ),
            ],
          ),
              if (notices != null)
                Positioned(
                  right: IntelliJMetrics.activityStripe + 8,
                  bottom: IntelliJMetrics.statusBar + 8,
                  child: NotificationOverlay(center: notices),
                ),
            ],
          ),
        ),
      ),
      ),
      ), // DoubleShiftDetector
    );
  }

  /// [side] 一侧的工具窗区域:上下两块各开一个时拆分显示;没有开着的就不占地方。
  /// layout 决定显示哪个,workspace 提供数据。
  Widget _sideDock(ToolSide side, LayoutStore layout, WorkspaceStore workspace, EditorSessionManager sessions) {
    return ListenableBuilder(
      listenable: layout,
      builder: (context, _) {
        final top = layout.visibleTool(side, ToolSlot.top);
        final bottom = layout.visibleTool(side, ToolSlot.bottom);
        if (top == null && bottom == null) return const SizedBox.shrink();
        Widget panelFor(SideTool tool) => ToolWindowScope(
              key: ValueKey(tool),
              tool: tool,
              layout: layout,
              child: Island(
                child: ListenableBuilder(
                listenable: Listenable.merge([workspace, settings]),
                builder: (context, _) => switch (tool) {
                          SideTool.project => ProjectExplorerWidget(
                              treeData: workspace.tree,
                              activeFilePath: workspace.activeFile,
                              onSelectFile: workspace.openFile,
                              onLoadChildren: client.listDirectory,
                              // 单独打开的文件:改了名就对不上 Opening 里记的路径,先不让改
                              onRename: workspace.isSingleFile ? null : workspace.renamePath,
                              keymap: settings.keymap,
                              alwaysSelectOpened: settings.alwaysSelectOpenedFile,
                              onAlwaysSelectOpenedChanged: settings.setAlwaysSelectOpenedFile,
                            ),
                          SideTool.commit => CommitPanel(
                              key: ValueKey(workspace.rootPath),
                              client: client,
                              onOpenDiff: workspace.openDiff,
                              onOpenFile: workspace.openFile,
                              onCommitted: gitLog.refresh,
                              onFilesReverted: sessions.reloadFromDisk,
                            ),
                          SideTool.pullRequests => PullRequestsPanel(
                              store: prs,
                              onOpenDiff: (number, path) {
                                prs.session(number).showFile(path);
                                workspace.openSpecial('$prDiffTabPrefix$number');
                              },
                              onOpenTimeline: (number) => workspace.openSpecial('$prTimelineTabPrefix$number'),
                            ),
                          SideTool.structure => StructureWidget(
                              activeFile: workspace.activeFile,
                              outline: workspace.outline,
                              onSelectSymbol: (sym) => workspace.selectSymbol(sym['name'] as String?),
                            ),
                          SideTool.openProjects => OpenProjectsPanel(
                              manager: manager,
                              home: io.homeDirectory(),
                              onSwitch: (p) => manager.activate(p),
                              onClose: (p) => _closeProject(context, manager, p),
                              onCloseOthers: (p) => _closeOtherProjects(context, manager, p),
                              onOpenPath: (path) => _openProject(context, manager, path),
                              onCloseGroup: (g) => _closeGroup(context, manager, g),
                            ),
                          SideTool.build => BuildToolsPanel(store: buildTools, onOpenFile: workspace.openFile),
                          SideTool.make => MakePanel(
                              store: make,
                              onOpenFileAt: (path, line) => openFileAt(workspace, sessions, path, line),
                              onOpenSettings: () => showSettingsDialog(context, settings, plugins: plugins, openBuildTools: true),
                            ),
                },
              ),
              ),
            );
        final panel = top != null && bottom != null
            ? SideSplitView(layout: layout, side: side, top: panelFor(top), bottom: panelFor(bottom))
            : panelFor(top ?? bottom!);
        final handle = _SideResizeHandle(layout: layout, side: side);
        final sized = SizedBox(width: layout.widthOf(side), child: panel);
        return Row(children: side == ToolSide.left ? [sized, handle] : [handle, sized]);
      },
    );
  }

  /// 可配置的快捷键 → 操作(打开 / 收起工具窗,同 IntelliJ 的 Activate…ToolWindow、Hide All Windows)。
  Map<ShortcutActivator, VoidCallback> _keymapBindings(BuildContext context, LayoutStore layout) {
    final keymap = settings.keymap;
    if (keymap == null) return const {};
    final actions = _keymapActions(context, layout);
    return {
      for (final e in actions.entries)
        for (final k in keymap.shortcutsOf(e.key)) k.activator: e.value,
    };
  }

  /// 能用快捷键(和 Search Everywhere 的「操作」)执行的操作:action id → 做什么。
  Map<String, VoidCallback> _keymapActions(BuildContext context, LayoutStore layout) {
    void side(SideTool tool) {
      if (tool == SideTool.build && !buildTools.hasProjects) return; // 项目里没有构建工具时没有这个窗
      if (tool == SideTool.make && !make.hasMakefiles) return;
      layout.selectTool(tool);
    }

    final actions = <String, VoidCallback>{
      for (final tool in SideTool.values) keymapIdOf(tool): () => side(tool),
      KeymapIds.terminal: () => layout.selectBottomTab(BottomToolTab.terminal),
      KeymapIds.git: () => layout.selectBottomTab(BottomToolTab.git),
      KeymapIds.problems: () => layout.selectBottomTab(BottomToolTab.problems),
      KeymapIds.hideAll: layout.toggleHideAll,
      KeymapIds.gotoFile: () => _gotoFile(context),
      KeymapIds.recentFiles: () => _recentFiles(context, layout),
      KeymapIds.switcher: () => _switcher(context, layout),
      KeymapIds.collapseRegion: () => context.sessionRead.activeTab?.controller.collapseRegionAtCaret(),
      KeymapIds.expandRegion: () => context.sessionRead.activeTab?.controller.expandRegionAtCaret(),
      KeymapIds.collapseAll: () => context.sessionRead.activeTab?.controller.collapseAllRegions(),
      KeymapIds.expandAll: () => context.sessionRead.activeTab?.controller.expandAllFolds(),
      KeymapIds.searchEverywhere: () => _searchEverywhere(context, layout),
      KeymapIds.gotoDeclaration: () {
        final sessions = context.sessionRead;
        final tab = sessions.activeTab;
        if (tab != null) gotoDeclaration(context, client, context.workspaceRead, sessions, tab.filePath, tab.controller);
      },
      KeymapIds.showUsages: () {
        final sessions = context.sessionRead;
        final tab = sessions.activeTab;
        if (tab != null) showUsagesAtCaret(context, client, context.workspaceRead, sessions, tab.filePath, tab.controller);
      },
      KeymapIds.back: () => _goBackOrForward(context, back: true),
      KeymapIds.forward: () => _goBackOrForward(context, back: false),
      KeymapIds.copyReference: () {
        final sessions = context.sessionRead;
        final tab = sessions.activeTab;
        if (tab != null) copyReferenceToClipboard(context, client, context.workspaceRead, sessions, tab.filePath, tab.controller);
      },
    };
    return actions;
  }

  /// ⌘[ / ⌘](IntelliJ 的 Back / Forward):回到 ⌘B 跳走之前的位置 / 再跳回去。
  Future<void> _goBackOrForward(BuildContext context, {required bool back}) async {
    final sessions = context.sessionRead;
    final target = back ? sessions.takeBack() : sessions.takeForward();
    if (target == null) return;
    await openFileAt(context.workspaceRead, sessions, target.$1, target.$2.line, target.$2.col);
  }

  /// Search Everywhere(连按两下 Shift,同 IntelliJ):类、文件、符号、操作一起找;
  /// 粘贴「复制引用」得到的 `com.foo.Bar#baz(com.foo.Dto)` 直接定位到那个方法。
  Future<void> _searchEverywhere(BuildContext context, LayoutStore layout) async {
    if (_searchEverywhereOpen) return;
    final workspace = context.workspaceRead;
    final sessions = context.sessionRead;
    final root = workspace.rootPath;
    if (root == null) return;
    final actions = _keymapActions(context, layout)..remove(KeymapIds.searchEverywhere);
    final tabPaths = _openTabPaths(root, sessions);
    _searchEverywhereOpen = true;
    final SearchHit? hit;
    try {
      hit = await showSearchEverywhere(
        context,
        sources: buildSearchSources(
          root: root,
          fileQuery: (q, limit) => client.fileIndexQuery(q, limit: limit),
          workspaceSymbols: client.lspWorkspaceSymbols,
          actions: actions,
          keymap: settings.keymap,
          readText: (abs) async {
            final open = tabPaths[abs];
            if (open != null) return sessions.tabs[open]?.controller.text;
            final r = await client.fetchFile(abs);
            return r['status'] == 'ok' ? r['content'] as String? : null;
          },
        ),
      );
    } finally {
      _searchEverywhereOpen = false;
    }
    if (hit == null || !context.mounted) return;
    final actionId = hit.actionId;
    if (actionId != null) {
      actions[actionId]?.call();
      return;
    }
    final path = hit.path;
    if (path == null) return;
    await openFileAt(workspace, sessions, tabPaths[path] ?? path, hit.line ?? 0, hit.col ?? 0);
  }

  /// Go to File(⇧⌘O):在 Rust 常驻的文件清单上按文件名模糊查找;没输入时列出打开着的标签。
  Future<void> _gotoFile(BuildContext context) async {
    final workspace = context.workspaceRead;
    final sessions = context.sessionRead;
    final root = workspace.rootPath;
    if (root == null) return;
    String rel(String p) => p.startsWith('$root/') ? p.substring(root.length + 1) : p;
    final active = sessions.activePath;
    // 打开着的标签:显示相对路径,选中时用标签原来的路径(不会多开一个同样的标签)
    final tabs = {
      if (active != null && !sessions.isSpecialTab(active)) rel(active): active,
      for (final p in sessions.openPaths.reversed)
        if (!sessions.isSpecialTab(p)) rel(p): p,
    };
    final recent = tabs.keys.toList();
    final target = await showGotoFileDialog(
      context,
      query: (q, limit) => client.fileIndexQuery(q, limit: limit),
      refresh: client.fileIndexRefresh,
      recent: recent,
    );
    if (target == null || !context.mounted) return;
    // 已经开着就用那个标签的路径;否则和文件树一样用绝对路径
    final path = tabs[target.path] ?? (target.path.startsWith('/') ? target.path : '$root/${target.path}');
    await openFileAt(workspace, sessions, path, (target.line ?? 1) - 1, (target.column ?? 1) - 1);
  }

  /// Recent Files / Switcher 里的一个文件([abs] 是绝对路径)。[names]:列表里所有文件的名字,同名的要标目录。
  RecentFileItem _fileItem(String root, String abs, Map<String, int> names) {
    final home = io.homeDirectory();
    final name = abs.substring(abs.lastIndexOf('/') + 1);
    final dir = abs.substring(0, abs.lastIndexOf('/'));
    final inProject = abs.startsWith('$root/');
    return RecentFileItem(
      path: abs,
      name: name,
      // 项目外的文件标出位置;同名的标出所在目录(同 IntelliJ)
      detail: !inProject ? abbreviatePath(dir, home) : ((names[name] ?? 0) > 1 && dir != root ? dir.substring(root.length + 1) : null),
      directory: abbreviatePath(dir, home),
    );
  }

  List<RecentFileItem> _fileItems(String root, List<String> absPaths) {
    final names = <String, int>{};
    for (final abs in absPaths) {
      final name = abs.substring(abs.lastIndexOf('/') + 1);
      names[name] = (names[name] ?? 0) + 1;
    }
    return [for (final abs in absPaths) _fileItem(root, abs, names)];
  }

  /// Recent Files / Switcher 左栏的工具窗:有快捷键的带快捷键(Recent Files 显示),助记键同 IntelliJ 的 Switcher。
  List<RecentToolItem> _toolItems() {
    final keymap = settings.keymap;
    RecentToolItem tool(String id, String label, Widget Function(Color, double) icon, String mnemonic) =>
        RecentToolItem(id: id, label: label, icon: icon, shortcut: keymap?.labelOf(id), mnemonic: mnemonic);
    return [
      tool(KeymapIds.commit, tr('提交', 'Commit'), (c, s) => Icon(Icons.task_alt, color: c, size: s), '0'),
      tool(KeymapIds.project, tr('项目', 'Project'), (c, s) => Icon(Icons.folder_outlined, color: c, size: s), '1'),
      if (make.hasMakefiles) tool(KeymapIds.make, 'make', (c, s) => MakefileIcon(color: c, size: s), '3'),
      tool(KeymapIds.terminal, tr('终端', 'Terminal'), (c, s) => Icon(Icons.terminal_outlined, color: c, size: s), '4'),
      tool(KeymapIds.problems, tr('问题', 'Problems'), (c, s) => Icon(Icons.error_outline, color: c, size: s), '6'),
      tool(KeymapIds.structure, tr('结构', 'Structure'), (c, s) => Icon(Icons.account_tree_outlined, color: c, size: s), '7'),
      tool(KeymapIds.git, 'Git', (c, s) => GitBranchIcon(color: c, size: s), '9'),
      if (buildTools.hasProjects) tool(KeymapIds.build, buildTools.title, (c, s) => BuildToolIcon(color: c, size: s), 'M'),
      tool(KeymapIds.openProjects, tr('打开的项目', 'Opening Projects'), (c, s) => Icon(Icons.layers_outlined, color: c, size: s), 'O'),
      tool(KeymapIds.pullRequests, tr('拉取请求', 'Pull Requests'), (c, s) => PullRequestIcon(color: c, size: s), 'P'),
    ];
  }

  /// 打开着的文件标签:绝对路径 → 标签自己的路径(可能是相对的)。
  Map<String, String> _openTabPaths(String root, EditorSessionManager sessions) => {
        for (final p in sessions.openPaths)
          if (!sessions.isSpecialTab(p)) absoluteFilePath(root, p): p,
      };

  /// 在 Recent Files / Switcher 里选了文件或工具窗之后:打开它。
  Future<void> _applyFileChoice(BuildContext context, LayoutStore layout, RecentFilesChoice choice, Map<String, String> tabPaths) async {
    final tool = choice.tool;
    if (tool != null) {
      // 打开(已经开着就保持开着),不像按快捷键那样再按一次收起
      switch (tool) {
        case KeymapIds.terminal:
          layout.showBottomTab(BottomToolTab.terminal);
        case KeymapIds.git:
          layout.showBottomTab(BottomToolTab.git);
        case KeymapIds.problems:
          layout.showBottomTab(BottomToolTab.problems);
        default:
          for (final t in SideTool.values) {
            if (keymapIdOf(t) == tool) layout.showTool(t);
          }
      }
      return;
    }
    final workspace = context.workspaceRead;
    final sessions = context.sessionRead;
    final abs = choice.file!;
    final path = tabPaths[abs] ?? abs;
    final previous = sessions.activePath;
    await workspace.openFile(path);
    if (!choice.split) return;
    // 在右侧拆分中打开:左边留着原来的文件,右边是这个
    if (previous != null && previous != path) sessions.selectTab(previous);
    final direction = sessions.splitDirection == SplitDirection.none ? SplitDirection.horizontal : sessions.splitDirection;
    sessions.splitPane(direction, path);
  }

  /// Recent Files(⌘E,同 IntelliJ):左边是工具窗,右边是最近打开过的文件(标签关了的也在,新的在前)。
  /// 选文件就打开它(也可以在右侧拆分中打开),选工具窗就打开那个工具窗。
  Future<void> _recentFiles(BuildContext context, LayoutStore layout) async {
    final sessions = context.sessionRead;
    final root = context.workspaceRead.rootPath;
    if (root == null) return;

    // 同一个文件有时记的是相对路径、有时是绝对路径:按绝对路径合并,打开着的用标签自己的路径
    final tabPaths = _openTabPaths(root, sessions);
    final exists = <String, bool>{};
    Future<List<String>> resolve(List<String> paths) async {
      final out = <String>[];
      for (final p in paths) {
        final abs = absoluteFilePath(root, p);
        if (out.contains(abs)) continue;
        // 关掉的标签可能已经删了 / 改了名
        if (!(exists[abs] ??= tabPaths.containsKey(abs) || await io.fileExists(abs))) continue;
        out.add(abs);
      }
      return out;
    }

    final recent = await resolve(sessions.recentFiles);
    final edited = await resolve(sessions.editedFiles);
    if (!context.mounted) return;
    final items = {for (final i in _fileItems(root, {...recent, ...edited}.toList())) i.path: i};

    final keymap = settings.keymap;
    final active = sessions.activePath;
    final choice = await showRecentFilesDialog(
      context,
      files: [for (final abs in recent) items[abs]!],
      editedFiles: [for (final abs in edited) items[abs]!],
      tools: _toolItems(),
      currentFile: active == null ? null : absoluteFilePath(root, active),
      toggleKeys: [for (final k in keymap?.shortcutsOf(KeymapIds.recentFiles) ?? const <KeyStroke>[]) k.activator],
      toggleLabel: keymap?.labelOf(KeymapIds.recentFiles),
    );
    if (choice == null || !context.mounted) return;
    await _applyFileChoice(context, layout, choice, tabPaths);
  }

  /// Switcher(⌃⇥,同 IntelliJ):打开着的文件按最近用过的排(当前的在最前),按住 Ctrl 按 Tab 往下选,松开 Ctrl 打开。
  Future<void> _switcher(BuildContext context, LayoutStore layout) async {
    final sessions = context.sessionRead;
    final root = context.workspaceRead.rootPath;
    if (root == null) return;
    final tabPaths = _openTabPaths(root, sessions);
    final ordered = <String>[];
    for (final p in [...sessions.recentFiles, ...sessions.openPaths]) {
      final abs = absoluteFilePath(root, p);
      if (tabPaths.containsKey(abs) && !ordered.contains(abs)) ordered.add(abs);
    }
    final active = sessions.activePath;
    final choice = await showSwitcherDialog(
      context,
      files: _fileItems(root, ordered),
      tools: _toolItems(),
      currentFile: active == null ? null : absoluteFilePath(root, active),
      reverse: HardwareKeyboard.instance.isShiftPressed,
    );
    if (choice == null || !context.mounted) return;
    await _applyFileChoice(context, layout, choice, tabPaths);
  }

  /// Find in Files(⇧⌘F)/ Replace in Files(⇧⌘R),同 IntelliJ:边打字边搜,底部预览。
  /// 编辑器里选中了一行之内的文字就带进去;「目录」范围默认是当前文件所在的目录。
  void _openSearch(BuildContext context, {bool replace = false}) {
    final workspace = context.workspaceRead;
    final sessions = context.sessionRead;
    final root = workspace.rootPath ?? '';
    String rel(String p) => p.startsWith('$root/') ? p.substring(root.length + 1) : p;
    final tab = sessions.activeTab;
    String? selected;
    if (tab != null && tab.controller.hasSelection) {
      final sel = tab.controller.selectedText;
      if (sel.isNotEmpty && !sel.contains('\n')) selected = sel;
    }
    final active = sessions.activePath;
    final currentDir = active == null || sessions.isSpecialTab(active) || !rel(absoluteFilePath(root, active)).contains('/')
        ? null
        : rel(absoluteFilePath(root, active)).substring(0, rel(absoluteFilePath(root, active)).lastIndexOf('/'));
    final tabPaths = root.isEmpty ? const <String, String>{} : _openTabPaths(root, sessions);
    GlobalSearchModal.show(
      context,
      search: client.searchWorkspace,
      replace: client.replaceWorkspace,
      replaceMode: replace,
      initialQuery: selected,
      currentDirectory: currentDir,
      colorScheme: sessions.appearance.colorScheme,
      pickDirectory: () async {
        final dir = await io.pickDirectory();
        if (dir == null) return null;
        return dir == root ? '' : rel(dir);
      },
      readFile: (path) async {
        final open = tabPaths[absoluteFilePath(root, path)];
        if (open != null) return sessions.tabs[open]?.controller.text;
        final r = await client.fetchFile(path);
        return r['status'] == 'ok' ? r['content'] as String? : null;
      },
      onNavigate: (path, line, col) {
        final abs = absoluteFilePath(root, path);
        openFileAt(workspace, sessions, tabPaths[abs] ?? abs, line, col);
      },
    );
  }


}

/// 编辑区。只订阅会话层 —— 换标签、分屏会重建这里,
/// 但项目树、底部日志、右侧面板不动。
class _EditorRegion extends StatelessWidget {
  const _EditorRegion({required this.client, required this.workspaceEdit, required this.gitLog, required this.prs, required this.make, required this.plugins, required this.browsers, this.keymap});

  final ApiClient client;
  final WorkspaceEditApplier workspaceEdit;

  /// 编辑区里的快捷键(复制行等)按它算。
  final KeymapStore? keymap;
  final MakeStore make;
  final GitLogStore gitLog;
  final PullRequestsStore prs;
  final PluginManager plugins;
  final BrowserService browsers;

  /// PR 差异里「打开本地文件」:[repoPath] 相对仓库根,换算成相对项目的路径(项目可能是仓库的子目录)。
  Future<void> _openPrLocal(BuildContext context, String repoPath, int line) async {
    final workspace = context.workspaceRead;
    final sessions = context.sessionRead;
    final info = await client.gitCall('git.repo_info');
    final prefix = info['status'] == 'ok' ? info['prefix'] as String? ?? '' : '';
    final top = info['toplevel'] as String?;
    final path = prefix.isEmpty
        ? repoPath
        : repoPath.startsWith(prefix)
            ? repoPath.substring(prefix.length)
            : (top == null ? repoPath : '$top/$repoPath');
    await _openSourceAt(workspace, sessions, path, line);
  }

  Widget? _specialTab(BuildContext context, String id, WorkspaceStore workspace, EditorSessionManager sessions) {
    if (sessions.isDiffTab(id)) {
      return DiffTab(
        key: ValueKey(id),
        client: client,
        repoPath: id.substring(diffTabPrefix.length),
        findOpenController: (path) => sessions.tabs[path]?.controller,
        onOpenSource: (path, line) => _openSourceAt(workspace, sessions, path, line),
      );
    }
    final number = prNumberOfTab(id);
    if (number == null) return null;
    if (id.startsWith(prDiffTabPrefix)) {
      return PrDiffTab(
        key: ValueKey(id),
        session: prs.session(number),
        onOpenLocal: (path, line) => _openPrLocal(context, path, line),
      );
    }
    return PrTimelineTab(key: ValueKey(id), session: prs.session(number));
  }

  String? _specialTitle(String id) {
    if (!id.startsWith(prTimelineTabPrefix)) return null;
    final number = prNumberOfTab(id);
    if (number == null) return null;
    final title = prs.session(number).detail?.title ?? prs.summaryOf(number)?.title;
    return title == null ? null : '$title #$number';
  }

  /// 差异视图的「跳到源文件」:打开文件,光标放到 [line] 并滚动到可见处。
  Future<void> _openSourceAt(WorkspaceStore workspace, EditorSessionManager sessions, String path, int line) =>
      openFileAt(workspace, sessions, path, line);

  /// Blame 菜单的 Show in File History:打开底部 Git 窗口,按该文件筛选并选中这个提交。
  Future<void> _showInHistory(BuildContext context, String hash, String path) async {
    final layout = context.layoutRead;
    if (!layout.isBottomOpen || layout.bottomTab != BottomToolTab.git) {
      layout.selectBottomTab(BottomToolTab.git);
    }
    gitLog.ensureLoaded();
    gitLog.setPaths([path]);
    // setPaths 会异步重载,等新列表出来再定位(最多等 10 秒)。
    for (var i = 0; i < 200 && gitLog.loading; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await gitLog.reveal(hash);
  }

  @override
  Widget build(BuildContext context) {
    final sessions = context.sessionRead;
    final workspace = context.workspaceRead;

    // 插件变化(装好 / 卸载)要重新着色、显示 / 收起提示条:一并订阅(很少触发)。
    return ListenableBuilder(
      listenable: Listenable.merge([sessions, plugins]),
      builder: (context, _) {
        final active = sessions.activeTab;

        return EditorViewWidget(
          projectName: workspace.projectName,
          keymap: keymap,
          appearance: sessions.appearance,
          onShowInHistory: (hash, path) => _showInHistory(context, hash, path),
          onCopyReference: (path, controller) => copyReferenceToClipboard(context, client, workspace, sessions, path, controller),
          onGotoDeclaration: (path, controller) => gotoDeclaration(context, client, workspace, sessions, path, controller),
          onShowUsages: (path, controller) => showUsagesAtCaret(context, client, workspace, sessions, path, controller),
          onHover: (path, controller, line, col) async {
            await sessions.flushLspSync(path);
            return client.lspHover(path, controller.text, line, col);
          },
          onCheckDeclaration: (path, controller, line, col) =>
              canJumpToDeclaration(client, workspace, sessions, path, controller.text, line, col),
          onShowCodeActions: (path, controller, diagnostics, anchorGlobal, {line, col}) => showIntentionActions(
            context,
            client: client,
            sessions: sessions,
            workspaceEdit: workspaceEdit,
            path: path,
            controller: controller,
            diagnostics: diagnostics,
            anchorGlobal: anchorGlobal,
            line: line,
            col: col,
          ),
          onRenameSymbol: (path, controller) => renameSymbolInEditor(
            context,
            client: client,
            sessions: sessions,
            workspaceEdit: workspaceEdit,
            path: path,
            controller: controller,
          ),
          onReformatCode: (path, controller) => reformatCodeInEditor(
            context,
            client: client,
            sessions: sessions,
            path: path,
            controller: controller,
          ),
          completionProvider: EditorCompletionProvider(
            hasServer: client.hasReadyLspServerFor,
            triggerCharacters: client.lspCompletionTriggerCharacters,
            request: (path, controller, line, col, {required triggerKind, triggerCharacter}) async {
              await sessions.flushLspSync(path);
              return client.lspCompletion(
                path,
                controller.text,
                line,
                col,
                triggerKind: triggerKind,
                triggerCharacter: triggerCharacter,
              );
            },
            resolve: (path, item, {timeout}) => client.lspResolveCompletionItem(path, item, timeout: timeout),
          ),
          onBeforeJump: sessions.recordJump,
          specialTabBuilder: (id) => _specialTab(context, id, workspace, sessions),
          specialTabTitle: _specialTitle,
          bannerBuilder: (path) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DiskConflictBanner(sessions: sessions, path: path),
              PluginBanner(plugins: plugins, filePath: path),
            ],
          ),
          onOpenFile: workspace.openFile,
          // Makefile 行号栏的 ▶:运行那个目标(同 IntelliJ)
          onRunMakeTarget: (path, target) => make.runTarget(absoluteFilePath(client.rootPath, path), target),
          paneActionsBuilder: (path) => isHtmlFile(path) && !sessions.isSpecialTab(path)
              ? OpenInBrowserBar(
                  service: browsers,
                  file: absoluteFilePath(client.rootPath, path),
                  // 用来找是哪个打开的项目(单独打开的文件在列表里记的是文件路径)
                  projectRoot: workspace.singleFile ?? workspace.rootPath,
                  // 浏览器读的是磁盘:没落盘的改动先存下来
                  beforeOpen: () => workspace.saveFile(path),
                )
              : null,
          openTabs: sessions.openPaths,
          activeFile: sessions.activePath ?? '',
          // 有 controller 时编辑器直接读它;这里不传全文,免得每次按键都拼一次。
          codeContent: '',
          activeSymbol: workspace.activeSymbol,
          diagnostics: active?.diagnostics ?? const [],
          controller: active?.controller,
          verticalScroll: active?.verticalScroll,
          horizontalScroll: active?.horizontalScroll,
          onSelectTab: workspace.openFile,
          onCloseTab: (path) => _closeTab(context, path),
          onSave: workspace.save,
          isTabDirty: workspace.isDirty,
          apiClient: client,
          splitDirection: sessions.splitDirection,
          secondaryTab: sessions.secondaryTab,
          onSplitChange: (dir) => sessions.splitPane(dir),
          onCloseSplit: sessions.closeSplit,
          onReorderTabs: workspace.reorderTabs,
          onCloseActiveTab: () => _closeTab(context, sessions.activePath ?? ''),
          onSelectSecondaryTab: sessions.selectSecondaryTab,
          onRevertFile: workspace.openFile,
        );
      },
    );
  }

  Future<void> _closeTab(BuildContext context, String path) async {
    if (path.isEmpty) return;
    final workspace = context.workspaceRead;

    // 自动保存:关之前先把还没落盘的改动写掉;只有写不了(文件打开失败等)才询问。
    if (workspace.isDirty(path) && workspace.sessions.autosave) await workspace.saveFile(path);
    if (!context.mounted) return;
    if (!workspace.isDirty(path)) {
      workspace.closeTab(path);
      return;
    }

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: IntelliJTheme.panelBg,
        title: Text(tr('保存改动？', 'Save Changes?'), style: const TextStyle(color: IntelliJTheme.textHigh, fontSize: 14)),
        content: Text(
          tr('${path.split('/').last} 有未保存的改动。', '${path.split('/').last} has unsaved changes.'),
          style: const TextStyle(color: IntelliJTheme.textPrimary, fontSize: 12),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              workspace.closeTab(path, force: true);
            },
            child: Text(tr('不保存', "Don't Save"), style: const TextStyle(color: IntelliJTheme.gitRed)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(tr('取消', 'Cancel'), style: const TextStyle(color: IntelliJTheme.textMuted)),
          ),
          ElevatedButton(
            onPressed: () async {
              Navigator.of(ctx).pop();
              await workspace.saveFile(path);
              workspace.closeTab(path, force: true);
            },
            child: Text(tr('保存', 'Save')),
          ),
        ],
      ),
    );
  }
}

/// 原生菜单栏(macOS)。只订阅 workspace 的最近项目 / 是否有项目,
/// 工作台子树作为 `child` 传入,菜单变化时不会重建它。
class _AppMenuBar extends StatelessWidget {
  const _AppMenuBar({
    required this.child,
    required this.settings,
    required this.plugins,
    required this.manager,
    required this.branches,
    required this.branchActions,
  });

  final Widget child;
  final SettingsStore settings;
  final PluginManager plugins;
  final ProjectManager manager;
  final BranchStore branches;
  final BranchActions branchActions;

  @override
  Widget build(BuildContext context) {
    // PlatformProvidedMenuItem 在非 macOS 平台会直接抛异常,web / 测试环境不能建。
    if (defaultTargetPlatform != TargetPlatform.macOS) return child;
    final workspace = context.workspaceRead;
    return ListenableBuilder(
      listenable: Listenable.merge([workspace, manager, branches]),
      child: child,
      builder: (context, child) => PlatformMenuBar(
        menus: <PlatformMenuItem>[
          PlatformMenu(
            label: 'CodeLiteX',
            menus: <PlatformMenuItem>[
              const PlatformMenuItemGroup(members: <PlatformMenuItem>[
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.about),
              ]),
              PlatformMenuItemGroup(members: <PlatformMenuItem>[
                PlatformMenuItem(
                  label: tr('设置…', 'Settings…'),
                  shortcut: const SingleActivator(LogicalKeyboardKey.comma, meta: true),
                  onSelected: () => showSettingsDialog(context, settings, plugins: plugins),
                ),
                PlatformMenuItem(
                  label: tr('插件…', 'Plugins…'),
                  onSelected: () => showSettingsDialog(context, settings, plugins: plugins, openPlugins: true),
                ),
              ]),
              const PlatformMenuItemGroup(members: <PlatformMenuItem>[
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.servicesSubmenu),
              ]),
              const PlatformMenuItemGroup(members: <PlatformMenuItem>[
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hide),
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hideOtherApplications),
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.showAllApplications),
              ]),
              const PlatformMenuItemGroup(members: <PlatformMenuItem>[
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.quit),
              ]),
            ],
          ),
          _fileMenu(context, workspace),
          _gitMenu(context),
          PlatformMenu(
            label: tr('窗口', 'Window'),
            menus: const <PlatformMenuItem>[
              PlatformProvidedMenuItem(
                  type: PlatformProvidedMenuItemType.minimizeWindow),
              PlatformProvidedMenuItem(
                  type: PlatformProvidedMenuItemType.zoomWindow),
              PlatformProvidedMenuItem(
                  type: PlatformProvidedMenuItemType.toggleFullScreen),
            ],
          ),
        ],
        child: child!,
      ),
    );
  }

  /// Git 菜单:标题栏分支弹窗里那几个操作,带上同样的快捷键。不是 Git 仓库时置灰。
  PlatformMenu _gitMenu(BuildContext context) {
    final enabled = branches.isRepo && branches.busy == null;
    VoidCallback? when(void Function() run) => enabled ? run : null;
    return PlatformMenu(
      label: 'Git',
      menus: <PlatformMenuItem>[
        PlatformMenuItemGroup(members: <PlatformMenuItem>[
          PlatformMenuItem(
            label: tr('更新项目…', 'Update Project…'),
            shortcut: const SingleActivator(LogicalKeyboardKey.keyT, meta: true),
            onSelected: when(() => branchActions.update(context)),
          ),
          PlatformMenuItem(
            label: tr('提交…', 'Commit…'),
            shortcut: const SingleActivator(LogicalKeyboardKey.keyK, meta: true),
            onSelected: when(branchActions.showCommitWindow),
          ),
          PlatformMenuItem(
            label: tr('推送…', 'Push…'),
            shortcut: const SingleActivator(LogicalKeyboardKey.keyP, meta: true, shift: true),
            onSelected: when(() => branchActions.push(context)),
          ),
        ]),
        PlatformMenuItemGroup(members: <PlatformMenuItem>[
          PlatformMenuItem(
            label: tr('新建分支…', 'New Branch…'),
            shortcut: const SingleActivator(LogicalKeyboardKey.keyN, meta: true, alt: true),
            onSelected: when(() => branchActions.newBranch(context)),
          ),
          PlatformMenuItem(
            label: tr('签出标签或修订…', 'Checkout Tag or Revision…'),
            onSelected: when(() => branchActions.checkoutRevision(context)),
          ),
        ]),
      ],
    );
  }

  PlatformMenu _fileMenu(BuildContext context, WorkspaceStore workspace) {
    final recent = manager.recent;
    return PlatformMenu(
      label: tr('文件', 'File'),
      menus: <PlatformMenuItem>[
        PlatformMenuItemGroup(members: <PlatformMenuItem>[
          PlatformMenu(
            label: tr('新建', 'New'),
            menus: <PlatformMenuItem>[
              PlatformMenuItem(
                label: tr('文件…', 'File…'),
                shortcut:
                    const SingleActivator(LogicalKeyboardKey.keyN, meta: true),
                onSelected: workspace.hasProject
                    ? () => _newFile(context, workspace)
                    : null,
              ),
            ],
          ),
          PlatformMenuItem(
            label: tr('打开…', 'Open…'),
            shortcut:
                const SingleActivator(LogicalKeyboardKey.keyO, meta: true),
            onSelected: () => _openFolder(context, manager),
          ),
          PlatformMenu(
            label: tr('最近的项目', 'Recent Projects'),
            menus: <PlatformMenuItem>[
              PlatformMenuItemGroup(members: <PlatformMenuItem>[
                if (recent.isEmpty)
                  PlatformMenuItem(label: tr('没有最近的项目', 'No Recent Projects'))
                else
                  for (final path in recent)
                    PlatformMenuItem(
                      label: _recentLabel(path),
                      onSelected: () => _openProject(context, manager, path),
                    ),
              ]),
              if (recent.isNotEmpty)
                PlatformMenuItemGroup(members: <PlatformMenuItem>[
                  PlatformMenuItem(
                      label: tr('清除最近的项目', 'Clear Recent Projects'),
                      onSelected: manager.clearRecent),
                ]),
            ],
          ),
          PlatformMenuItem(
            label: tr('关闭项目', 'Close Project'),
            onSelected: manager.activeProject != null
                ? () => _closeProject(context, manager, manager.activeProject!)
                : null,
          ),
        ]),
        PlatformMenuItemGroup(members: <PlatformMenuItem>[
          // ⌘S 已由编辑器自己处理,这里不再绑定快捷键以免触发两次。
          PlatformMenuItem(
              label: tr('保存', 'Save'),
              onSelected: workspace.hasProject ? workspace.save : null),
        ]),
      ],
    );
  }

  /// "name — ~/path":同名目录靠路径区分,与 IntelliJ 的 Recent Projects 一致。
  static String _recentLabel(String path) {
    final name = path.split('/').where((s) => s.isNotEmpty).lastOrNull ?? path;
    return '$name — $path';
  }

  Future<void> _newFile(BuildContext context, WorkspaceStore workspace) async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('新建文件', 'New File')),
        content: SizedBox(
          width: 380,
          child: TextField(
            controller: controller,
            autofocus: true,
            decoration: InputDecoration(
                hintText: tr('path/to/file.rs(相对项目根目录)', 'path/to/file.rs (relative to the project root)')),
            onSubmitted: (v) => Navigator.pop(ctx, v),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: Text(tr('取消', 'Cancel'))),
          TextButton(
              onPressed: () => Navigator.pop(ctx, controller.text),
              child: Text(tr('创建', 'Create'))),
        ],
      ),
    );
    controller.dispose();
    if (name == null || !context.mounted) return;
    final err = await workspace.createFile(name);
    if (err != null && context.mounted) showNotice(context, tr('创建失败: $err', 'Could not create file: $err'), error: true);
  }
}

/// 编辑区与底部工具窗之间的分隔条,上下拖动调整底部高度(与 IntelliJ 一致)。
class _BottomResizeHandle extends StatelessWidget {
  const _BottomResizeHandle({required this.layout});

  final LayoutStore layout;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeRow,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: (d) {
          // 编辑区至少留 160px。
          final max = MediaQuery.sizeOf(context).height - 160 - IntelliJMetrics.titleBar;
          layout.resizeBottom(layout.bottomHeight - d.delta.dy, maxHeight: max);
        },
        child: const SizedBox(height: IntelliJMetrics.islandGap, width: double.infinity),
      ),
    );
  }
}

/// 侧边工具窗与编辑区之间的缝(岛与岛之间),左右拖动调整工具窗宽度。
/// 平时就是一条窗口底色的缝;悬停 / 拖动时中间亮一条蓝线。右侧的工具窗在编辑区右边,拖动方向相反。
class _SideResizeHandle extends StatefulWidget {
  const _SideResizeHandle({required this.layout, required this.side});

  final LayoutStore layout;
  final ToolSide side;

  @override
  State<_SideResizeHandle> createState() => _SideResizeHandleState();
}

class _SideResizeHandleState extends State<_SideResizeHandle> {
  bool _hot = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final active = _hot || _dragging;
    final left = widget.side == ToolSide.left;
    final layout = widget.layout;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _hot = true),
      onExit: (_) => setState(() => _hot = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (_) => setState(() => _dragging = true),
        onHorizontalDragEnd: (_) => setState(() => _dragging = false),
        onHorizontalDragCancel: () => setState(() => _dragging = false),
        onHorizontalDragUpdate: (d) {
          // 编辑区至少留 300px(再扣掉左右两条活动条;另一侧开着的话也扣掉它的宽度)。
          final other = left ? ToolSide.right : ToolSide.left;
          const stripes = IntelliJMetrics.activityStripe * 2;
          final otherWidth = layout.isSideOpen(other) ? layout.widthOf(other) + IntelliJMetrics.islandGap : 0;
          final max = MediaQuery.sizeOf(context).width - 300 - stripes - otherWidth;
          layout.resizeSide(widget.side, layout.widthOf(widget.side) + (left ? d.delta.dx : -d.delta.dx), maxWidth: max);
        },
        child: Container(
          width: IntelliJMetrics.islandGap,
          alignment: Alignment.center,
          child: active ? Container(width: 2, color: IntelliJTheme.accentBlue) : null,
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 项目的打开 / 切换 / 关闭 / 新建 / 克隆:标题栏的项目弹窗、Opening Projects 面板和 File 菜单共用。
// 打开新项目不再关掉当前的 —— 它们都留在内存里,切换只是换显示哪一个;要关用 _closeProject。
// ---------------------------------------------------------------------------

/// 关闭项目会丢掉它没保存的标签,有脏标签时先问:保存 / 不保存 / 取消。
Future<bool> _confirmClose(BuildContext context, OpenProject entry) async {
  final ctx = entry.context;
  if (ctx == null) return true; // 还没加载过:没有改动
  if (ctx.sessions.autosave) await ctx.sessions.saveAll();
  if (!ctx.hasDirtyTabs) return true;
  if (!context.mounted) return false;
  final choice = await showDialog<String>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(tr('关闭 ${entry.name}', 'Close ${entry.name}')),
      content: Text(tr('这个项目有未保存的修改。', 'This project has unsaved changes.')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, 'cancel'), child: Text(tr('取消', 'Cancel'))),
        TextButton(onPressed: () => Navigator.pop(dialog, 'discard'), child: Text(tr('不保存', "Don't Save"))),
        TextButton(onPressed: () => Navigator.pop(dialog, 'save'), child: Text(tr('保存并关闭', 'Save and Close'))),
      ],
    ),
  );
  if (choice == 'save') await ctx.sessions.saveAll();
  return choice == 'save' || choice == 'discard';
}

Future<void> _closeProject(BuildContext context, ProjectManager manager, OpenProject entry) async {
  if (!await _confirmClose(context, entry)) return;
  await manager.close(entry);
}

Future<void> _closeOtherProjects(BuildContext context, ProjectManager manager, OpenProject keep) async {
  for (final e in manager.projects) {
    if (identical(e, keep)) continue;
    if (!context.mounted || !await _confirmClose(context, e)) return; // 取消就停在这里,已经关掉的不管
    await manager.close(e);
  }
}

/// 关掉项目组里打开着的项目(逐个问未保存的改动,取消就停下)。组和成员都留着。
Future<void> _closeGroup(BuildContext context, ProjectManager manager, ProjectGroup group) async {
  for (final path in [...group.members]) {
    final e = manager.find(path);
    if (e == null) continue;
    if (!context.mounted || !await _confirmClose(context, e)) return;
    await manager.close(e);
  }
}

Future<void> _openFolder(BuildContext context, ProjectManager manager) async {
  final path = await io.pickProject(); // 目录或单个文件
  if (path == null || !context.mounted) return;
  await _openProject(context, manager, path);
}

/// 打开 [path] 并切过去;已经打开的只是切换。
Future<void> _openProject(BuildContext context, ProjectManager manager, String path) async {
  final ok = await manager.open(path);
  if (!ok && context.mounted) {
    showNotice(context, tr('无法打开项目: $path', 'Cannot open project: $path'), error: true);
  }
}

/// 新建 / 克隆默认放在当前项目的上一级;没有项目就放用户主目录。
String _defaultProjectLocation(ProjectManager manager) {
  final root = manager.active.path;
  if (root != null) {
    final i = root.lastIndexOf('/');
    if (i > 0) return root.substring(0, i);
  }
  return io.homeDirectory() ?? '';
}

Future<void> _newProject(BuildContext context, ProjectManager manager) async {
  final path = await showNewProjectDialog(context, initialLocation: _defaultProjectLocation(manager), home: io.homeDirectory());
  if (path == null || !context.mounted) return;
  await _openProject(context, manager, path);
}

Future<void> _cloneRepository(BuildContext context, ProjectManager manager) async {
  final path = await showCloneDialog(context, initialLocation: _defaultProjectLocation(manager), home: io.homeDirectory());
  if (path == null || !context.mounted) return;
  await _openProject(context, manager, path);
}

/// 打开文件,光标放到第 [line] 行(0 起)第 [column] 列,并滚到看得见的地方(上方留三分之一屏)。
/// 差异视图跳源文件、Go to File 的 `Foo.java:120` 共用。
/// Search Everywhere 开着时不再开第二个(连按 Shift 又按了一遍)。
bool _searchEverywhereOpen = false;

/// 复制引用(IntelliJ 的 ⌥⇧⌘C):Java 声明处是 `com.foo.Bar#baz(com.foo.Dto)`,调用处先跳到定义再算,
/// 其它情况是 `相对路径:行号`。复制到剪贴板,右下角提示复制了什么。
Future<void> copyReferenceToClipboard(
  BuildContext context,
  ApiClient client,
  WorkspaceStore workspace,
  EditorSessionManager sessions,
  String path,
  CodeEditorController controller,
) async {
  final root = workspace.rootPath;
  if (root == null) return;
  final text = controller.text;
  final pos = controller.cursorPosition;
  final ref = await computeCopyReference(
    root: root,
    path: path,
    text: text,
    line: pos.line,
    col: pos.col,
    definition: () => client.lspDefinition(path, text, pos.line, pos.col).timeout(const Duration(seconds: 2), onTimeout: () => null),
    readText: (target) async {
      final abs = absoluteFilePath(root, target);
      for (final MapEntry(key: p, value: tab) in sessions.tabs.entries) {
        if (absoluteFilePath(root, p) == abs) return tab.controller.text;
      }
      final r = await client.fetchFile(target);
      return r['status'] == 'ok' ? r['content'] as String? : null;
    },
  );
  await Clipboard.setData(ClipboardData(text: ref));
  if (context.mounted) showNotice(context, tr('已复制引用: $ref', 'Reference copied: $ref'));
}

/// 解析 [path] 第 [line]:[col] 上的标识符对应的声明位置(LSP 优先,降级到大纲 / 当前文件 / 同名源文件)。
Future<(DeclarationTarget?, ({String name, int start, int end})?)> _resolveDeclaration(
  ApiClient client,
  WorkspaceStore workspace,
  EditorSessionManager sessions,
  String path,
  String text,
  int line,
  int col,
) async {
  final root = workspace.rootPath;
  if (root == null) return (null, null);
  final id = identifierAt(text, line, col);
  if (id == null) return (null, null);

  String? tabFor(String p) {
    final abs = absoluteFilePath(root, p);
    for (final t in sessions.openPaths) {
      if (!sessions.isSpecialTab(t) && absoluteFilePath(root, t) == abs) return t;
    }
    return null;
  }

  const codeExtensions = {'java', 'kt', 'groovy', 'scala', 'dart', 'ts', 'tsx', 'js', 'swift', 'cs', 'go', 'rs', 'py'};
  final target = await findDeclaration(
    path: path,
    text: text,
    line: line,
    col: col,
    definition: () => client.lspDefinition(path, text, line, col).timeout(const Duration(seconds: 3), onTimeout: () => null),
    outline: () => client.documentSymbols(path, text),
    filesNamed: (name) {
      final r = client.fileIndexQuery(name, limit: 100);
      if (r['status'] != 'ok') return const [];
      return [
        for (final h in (r['results'] as List? ?? const []))
          if (h['path'] case final String p)
            if (p.split('/').last.split('.').first == name && codeExtensions.contains(p.split('.').last.toLowerCase())) p,
      ];
    },
    readText: (p) async {
      final open = tabFor(p);
      if (open != null) return sessions.tabs[open]?.controller.text;
      final r = await client.fetchFile(p);
      return r['status'] == 'ok' ? r['content'] as String? : null;
    },
  );
  return (target, id);
}

int _codeActionSerial = 0;

/// ⌥⏎ 快速修复 / 意图操作(IntelliJ 的 ShowIntentionActions):
/// 请求 `textDocument/codeAction`,弹窗供用户选(快速修复在前,支持打字过滤),
/// 按需 `codeAction/resolve` 再落地 `edit` 与 `command`。等待期间文档版本变了则整体丢弃。
Future<void> showIntentionActions(
  BuildContext context, {
  required ApiClient client,
  required EditorSessionManager sessions,
  required WorkspaceEditApplier workspaceEdit,
  required String path,
  required CodeEditorController controller,
  required List<EditorDiagnostic> diagnostics,
  required Offset anchorGlobal,
  int? line,
  int? col,
}) async {
  final serial = ++_codeActionSerial;
  final startVersion = controller.version;
  await sessions.flushLspSync(path);
  if (!context.mounted || serial != _codeActionSerial || controller.isDisposed) return;

  final LspRange range;
  if (line != null && col != null) {
    final p = LspPosition(line, col);
    range = LspRange(p, p);
  } else if (controller.hasSelection) {
    final sel = controller.selection;
    range = LspRange(LspPosition(sel.start.line, sel.start.col), LspPosition(sel.end.line, sel.end.col));
  } else {
    final p = LspPosition(controller.cursorPosition.line, controller.cursorPosition.col);
    range = LspRange(p, p);
  }

  final covering = diagnosticsCoveringRange(
    diagnostics,
    range.start.line,
    range.start.character,
    range.end.line,
    range.end.character,
  );
  final actions = await client.lspCodeActions(
    path,
    controller.text,
    range,
    [for (final d in covering) d.toLspJson()],
  );
  if (!context.mounted || serial != _codeActionSerial || controller.isDisposed) return;
  if (controller.version != startVersion) {
    showNotice(context, tr('文档已变更，已取消操作', 'Document changed; action cancelled'));
    return;
  }
  if (actions.isEmpty) {
    showNotice(context, tr('此处没有可用的快速修复', 'No context actions available here'));
    return;
  }

  final chosen = await showCodeActionsPopup(
    context,
    actions: actions,
    anchorGlobal: anchorGlobal,
    lineHeight: sessions.appearance.lineHeight,
  );
  if (chosen == null || !context.mounted || controller.isDisposed) return;
  if (controller.version != startVersion) {
    showNotice(context, tr('文档已变更，已取消应用操作', 'Document changed; action cancelled'));
    return;
  }

  var resolved = chosen;
  if (chosen.needsResolve) {
    final r = await client.lspResolveCodeAction(path, chosen);
    if (!context.mounted || controller.isDisposed) return;
    if (controller.version != startVersion) {
      showNotice(context, tr('文档已变更，已取消应用操作', 'Document changed; action cancelled'));
      return;
    }
    if (r != null) resolved = r;
  }

  if (resolved.edit != null) {
    final res = await workspaceEdit.applyJson(resolved.edit!);
    if (!context.mounted) return;
    if (!res.applied) {
      showNotice(context, res.failureReason ?? tr('应用快速修复失败', 'Failed to apply quick fix'));
      return;
    }
  }
  if (resolved.command != null) {
    final cmd = resolved.command!;
    final res = await client.lspExecuteCommand(cmd.command, cmd.arguments, path: path);
    if (!context.mounted) return;
    if (res != null && !res.applied) {
      showNotice(context, res.failureReason ?? tr('执行操作失败', 'Failed to execute action'));
    }
  }
}

/// ⇧F6 重命名光标处的符号(IntelliJ 的 RenameElement,编辑器有焦点时):
/// 无语言服务器直接提示「需要语言服务器」,不做纯文本替换;
/// 先 `prepareRename`(-32601 时退回光标处标识符),弹框确认后 `textDocument/rename` 经 `WorkspaceEditApplier` 落地。
Future<void> renameSymbolInEditor(
  BuildContext context, {
  required ApiClient client,
  required EditorSessionManager sessions,
  required WorkspaceEditApplier workspaceEdit,
  required String path,
  required CodeEditorController controller,
}) async {
  if (!client.hasReadyLspServerFor(path)) {
    showNotice(context, tr('重命名符号需要语言服务器', 'Renaming symbols requires a language server'));
    return;
  }
  final startVersion = controller.version;
  await sessions.flushLspSync(path);
  if (!context.mounted || controller.isDisposed) return;

  final pos = controller.cursorPosition;
  final prep = await client.lspPrepareRename(path, controller.text, pos.line, pos.col);
  if (!context.mounted || controller.isDisposed) return;
  if (controller.version != startVersion) {
    showNotice(context, tr('文档已变更，已取消重命名', 'Document changed; rename cancelled'));
    return;
  }
  if (!prep.canRename) {
    showNotice(context, prep.errorMessage ?? tr('此处符号无法重命名', 'Cannot rename this element'));
    return;
  }

  String? initialName = prep.placeholder;
  if ((initialName == null || initialName.isEmpty) && prep.range != null) {
    final r = prep.range!;
    final lines = controller.lines;
    if (r.start.line == r.end.line && r.start.line >= 0 && r.start.line < lines.length) {
      final lineStr = lines[r.start.line];
      final a = r.start.character.clamp(0, lineStr.length);
      final b = r.end.character.clamp(a, lineStr.length);
      if (b > a) initialName = lineStr.substring(a, b);
    }
  }
  initialName ??= identifierAt(controller.text, pos.line, pos.col)?.name;
  if (initialName == null || initialName.isEmpty) {
    showNotice(context, tr('此处符号无法重命名', 'Cannot rename this element'));
    return;
  }

  LspApplyEditResult? appliedResult;
  final renamed = await showRenameSymbolDialog(
    context,
    currentName: initialName,
    onRename: (newName) async {
      if (controller.isDisposed || controller.version != startVersion) {
        return tr('文档已变更，已取消重命名', 'Document changed; rename cancelled');
      }
      final res = await client.lspRename(path, controller.text, pos.line, pos.col, newName);
      if (res.unsupported) {
        return tr('当前语言服务器不支持重命名', 'Current language server does not support rename');
      }
      if (res.errorMessage != null) return res.errorMessage;
      if (res.edit == null) return tr('未生成任何重命名修改', 'No rename edits returned');
      final applied = await workspaceEdit.applyJson(res.edit!);
      if (!applied.applied) {
        return applied.failureReason ?? tr('应用重命名失败', 'Failed to apply rename');
      }
      appliedResult = applied;
      return null;
    },
  );
  if (renamed == null || appliedResult == null || !context.mounted) return;
  final n = appliedResult!.editedCount;
  final m = appliedResult!.editedFiles;
  showNotice(context, tr('已重命名 $n 处，涉及 $m 个文件', 'Renamed $n occurrences in $m files'));
}

/// ⌥⌘L / Ctrl+Alt+L 重新格式化代码(IntelliJ 的 ReformatCode):
/// 有选区走 `rangeFormatting`,否则走 `formatting`;返回的 TextEdit 整批一步撤销;
/// 等待期间文档版本变了则整体丢弃并提示;无语言服务器时提示且不动文本。
Future<void> reformatCodeInEditor(
  BuildContext context, {
  required ApiClient client,
  required EditorSessionManager sessions,
  required String path,
  required CodeEditorController controller,
  int tabSize = 4,
  bool insertSpaces = true,
}) async {
  if (!client.hasReadyLspServerFor(path)) {
    showNotice(context, tr('格式化代码需要语言服务器', 'Reformatting code requires a language server'));
    return;
  }
  final startVersion = controller.version;
  await sessions.flushLspSync(path);
  if (!context.mounted || controller.isDisposed) return;

  final List<LspTextEdit>? edits;
  if (controller.hasSelection) {
    final sel = controller.selection;
    final range = LspRange(LspPosition(sel.start.line, sel.start.col), LspPosition(sel.end.line, sel.end.col));
    edits = await client.lspRangeFormatting(path, controller.text, range, tabSize: tabSize, insertSpaces: insertSpaces);
  } else {
    edits = await client.lspFormatting(path, controller.text, tabSize: tabSize, insertSpaces: insertSpaces);
  }
  if (!context.mounted || controller.isDisposed) return;
  if (controller.version != startVersion) {
    showNotice(context, tr('文档已变更，已取消格式化', 'Document changed; formatting cancelled'));
    return;
  }
  if (edits == null) {
    showNotice(context, tr('当前语言服务器不支持格式化', 'Current language server does not support formatting'));
    return;
  }
  if (edits.isEmpty) return;
  try {
    controller.applyBatchEdits(edits);
  } on FormatException {
    showNotice(context, tr('格式化返回的编辑范围无效', 'Formatter returned invalid edit ranges'));
  }
}

/// ⌘+悬停预探测:[path] 第 [line]:[col] 上的标识符是否可以跳到声明。
Future<bool> canJumpToDeclaration(
  ApiClient client,
  WorkspaceStore workspace,
  EditorSessionManager sessions,
  String path,
  String text,
  int line,
  int col,
) async {
  final root = workspace.rootPath;
  if (root == null) return false;
  await sessions.flushLspSync(path);
  final (target, id) = await _resolveDeclaration(client, workspace, sessions, path, text, line, col);
  if (target == null || id == null) return false;
  final same = absoluteFilePath(root, target.path) == absoluteFilePath(root, path);
  if (same && target.line == line && target.col <= id.end && id.start <= target.col + id.name.length) {
    // 光标已在声明处:有语言服务器时 ⌘+单击可弹用法列表(同 IntelliJ)
    return client.hasReadyLspServerFor(path);
  }
  return true;
}

/// 显示用法(IntelliJ 的 ShowUsages,⌥⌘F7 / Ctrl+Alt+F7,以及 ⌘B 落在声明处时):
/// 调 `textDocument/references(includeDeclaration: false)`,只有一处直接跳,多处弹列表;
/// 跳走前记下位置,⌘[ 能回来。
Future<void> showUsagesAtCaret(
  BuildContext context,
  ApiClient client,
  WorkspaceStore workspace,
  EditorSessionManager sessions,
  String path,
  CodeEditorController controller, {
  String? fallbackNoticeWhenNoServer,
}) async {
  final root = workspace.rootPath;
  if (root == null) return;
  final text = controller.text;
  final pos = controller.cursorPosition;
  final id = identifierAt(text, pos.line, pos.col);
  if (id == null) return;

  await sessions.flushLspSync(path);
  if (!context.mounted || controller.isDisposed) return;

  final refs = await client.lspReferences(path, controller.text, pos.line, pos.col, includeDeclaration: false);
  if (!context.mounted) return;
  if (refs == null) {
    showNotice(context, fallbackNoticeWhenNoServer ?? tr('查找用法需要语言服务器', 'Show Usages requires a language server'));
    return;
  }
  if (refs.isEmpty) {
    showNotice(context, tr('找不到 ${id.name} 的用法', 'No usages found for ${id.name}'));
    return;
  }

  String? tabFor(String p) {
    final abs = absoluteFilePath(root, p);
    for (final t in sessions.openPaths) {
      if (!sessions.isSpecialTab(t) && absoluteFilePath(root, t) == abs) return t;
    }
    return null;
  }

  Future<void> jumpTo(String targetPath, int line, int col) async {
    sessions.recordJump();
    final open = tabFor(targetPath) ?? absoluteFilePath(root, targetPath);
    await openFileAt(workspace, sessions, open, line, col);
  }

  if (refs.length == 1) {
    final only = refs.single;
    await jumpTo(only.path, only.line, only.col);
    return;
  }

  // 为每处引用取所在行代码(同一文件只读一次;已打开的标签直接读缓冲区)
  final linesCache = <String, List<String>>{};
  Future<List<String>> linesOf(String rel) async {
    final cached = linesCache[rel];
    if (cached != null) return cached;
    final open = tabFor(rel);
    if (open != null) {
      final tab = sessions.tabs[open];
      if (tab != null) return linesCache[rel] = tab.controller.lines;
    }
    final res = await client.fetchFile(rel);
    final content = res['status'] == 'ok' ? (res['content'] as String? ?? '') : '';
    return linesCache[rel] = content.split('\n');
  }

  final entries = <UsageEntry>[];
  for (final loc in refs) {
    final ls = await linesOf(loc.path);
    final snippet = loc.line >= 0 && loc.line < ls.length ? ls[loc.line] : '';
    entries.add(UsageEntry(path: loc.path, line: loc.line, col: loc.col, lineText: snippet));
  }
  if (!context.mounted) return;

  final picked = await showUsagesPopup(
    context,
    symbolName: id.name,
    usages: entries,
    scheme: sessions.appearance.colorScheme,
  );
  if (picked == null || !context.mounted) return;
  await jumpTo(picked.path, picked.line, picked.col);
}

/// 转到声明(IntelliJ 的 ⌘B / ⌘+单击):先问语言服务器,没有就按大纲、当前文件里的声明、同名源文件找
/// (见 [findDeclaration])。光标已在声明处时转而查找用法;跳走前记下位置,⌘[ 回来。找不到在右下角说一声。
Future<void> gotoDeclaration(
  BuildContext context,
  ApiClient client,
  WorkspaceStore workspace,
  EditorSessionManager sessions,
  String path,
  CodeEditorController controller,
) async {
  final root = workspace.rootPath;
  if (root == null) return;
  final text = controller.text;
  final pos = controller.cursorPosition;
  final (target, id) = await _resolveDeclaration(client, workspace, sessions, path, text, pos.line, pos.col);
  if (id == null) return;
  if (!context.mounted) return;
  if (target == null) {
    showNotice(context, tr('找不到声明: ${id.name}', 'Cannot find declaration: ${id.name}'));
    return;
  }
  final same = absoluteFilePath(root, target.path) == absoluteFilePath(root, path);
  if (same && target.line == pos.line && target.col <= id.end && id.start <= target.col + id.name.length) {
    await showUsagesAtCaret(
      context,
      client,
      workspace,
      sessions,
      path,
      controller,
      fallbackNoticeWhenNoServer: tr('已经在声明处: ${id.name}', 'Already at the declaration: ${id.name}'),
    );
    return;
  }
  String? tabFor(String p) {
    final abs = absoluteFilePath(root, p);
    for (final t in sessions.openPaths) {
      if (!sessions.isSpecialTab(t) && absoluteFilePath(root, t) == abs) return t;
    }
    return null;
  }

  sessions.recordJump();
  final open = same ? path : (tabFor(target.path) ?? absoluteFilePath(root, target.path));
  await openFileAt(workspace, sessions, open, target.line, target.col);
}

Future<void> openFileAt(WorkspaceStore workspace, EditorSessionManager sessions, String path, int line, [int column = 0]) async {
  await workspace.openFile(path);
  final tab = sessions.tabs[path];
  if (tab == null) return;
  tab.controller.setCursor(EditorPosition(line, column));
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final scroll = tab.verticalScroll;
    if (!scroll.hasClients) return;
    final row = tab.controller.folds.rowOfLine(line); // 上面收起的段不占地方
    final target = (row * sessions.appearance.lineHeight - scroll.position.viewportDimension / 3).clamp(0.0, scroll.position.maxScrollExtent);
    scroll.jumpTo(target);
  });
}
