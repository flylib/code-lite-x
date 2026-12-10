<claude-mem-context>
# Memory Context

# [code-lite-x] recent context, 9/8/2026 5:09pm GMT+8

No previous sessions found.
</claude-mem-context>

# CodeLiteX (Code Editor + Git Management IDE)

CodeLiteX 是一款高性能的原生跨平台代码编辑器，内置 Git 管理，并提供全局搜索与交互终端；LSP 与文件大纲（outline）在 Flutter 侧实现（`apps/code_lite_ui/lib/core/lsp/`）。
工作空间根目录 `/Volumes/space/projects/code-lite-x/` 下包含 Rust Core 原生能力层与 Flutter 桌面端交互层：

| 模块 / 目录 | 角色 | 技术栈 | 交付产物 | 架构定位 |
| :--- | :--- | :--- | :--- | :--- |
| `crates/` | Rust Core 核心引擎 | Rust 2021 (portable-pty, vt100) | `libcodelite.dylib`, `code-lite-app` | PTY 终端(正逐模块迁到 Dart:Git、文件树、全局搜索、LSP、编辑器内核已迁完;无本地数据库) |
| `apps/code_lite_ui/` | 桌面端图形界面 | Flutter 3.47+ (Dart 3.13) + FFI;macOS 12+ | macOS / Linux / Windows 桌面 GUI | IntelliJ Darcula 风格编辑器、Git 操作台、全局搜索模态框、交互终端 |
| `scripts/` | 构建与原生打包 | Bash + cargo + flutter CLI + install_name_tool | `CodeLiteX.app` / `dist/release/macos/` | 自动化独立发布构建、动态库嵌入与 rpath/代码签名修复 |

> [!NOTE]
> - **Rust 负责哪些事**:见 `docs/rust-core.md`(清单 + 状态)。新增交给 Rust 的事项要先记进去,实现后更新状态。
> - **严格的 FFI 隔离**：Flutter UI 与 Rust Core 之间**仅通过 C-ABI FFI 动态链接库通信**。UI 层严禁直接引入 Rust 原生源码，统一通过 `ApiClient` → `CodeLiteBindings` 访问底层能力。

---

## 核心开发与工作准则

1. **代码搜索与架构梳理规范**：优先使用 **CodeGraph MCP 工具** 与 **Ripgrep (grep_search)**，避免漫无目的的盲目扫描与读文件循环。
   - `codegraph_explore` / `codegraph_search`：快速获取符号逐字源码与架构上下文（调用时附带 `projectPath: "/Volumes/space/projects/code-lite-x"`）；
   - `codegraph_callers` / `codegraph_callees`：追踪上下游调用链路；
   - `codegraph_impact`：精准评估修改符号时的影响面（Blast Radius）；
   - 检索接口 URL、文本配置、i18n、样式或未建立索引的脚本统一使用 **Grep**。
2. **Rust 版本**：仓库根的 `rust-toolchain.toml` 固定编译器版本（当前 1.99.0），升级时改那里，再跑一遍下面的离线测试和打包。
3. **Rust Cargo 离线构建与测试铁律**：
   - 依赖已在本地 Cargo vendor / cache 完备锁定，所有 cargo 命令**必须显式增加 `--offline` 标志**并指定 PATH：
     ```bash
     export PATH="$HOME/.cargo/bin:$PATH" && cargo <cmd> --offline
     ```
   - 严禁擅自引入未经本地离线验证的重型外部 crate，保证工作区在断网环境下 100% 可编译、可运行、可测试。
4. **UI 视觉与防御性布局规范**：
   - 遵循 IntelliJ IDEA Darcula 工业级暗色主题规范（`IntelliJTheme`）；
   - 在任何嵌套 `Row` 或面板标题区域，文本标签**必须使用 `Expanded`/`Flexible` 包裹并设置 `overflow: TextOverflow.ellipsis`**，避免因屏幕缩放或视口收窄触发 RenderFlex 溢出；
   - 图标按钮优先使用轻量 `InkWell` 或 ShrinkWrap 约束，严禁出现默认 48px 强制触控区域挤占紧凑桌面布局。
5. **界面文字一律两种语言**：用户看得见的字（文字、按钮、菜单、tooltip、对话框、提示、显示给用户的错误信息）都写成 `tr('中文', 'English')`（`lib/core/l10n/l10n.dart`），不许只写一种语言、也不许中英混在一句里。英文用 IntelliJ 英文版的说法，中文用 JetBrains 官方中文语言包的说法；专有名词（Git、GitHub、Maven、make、HEAD）两边一样。`tr` 不是常量，含它的 widget 不能 `const`；会被拿来当 key 的名字（折叠状态、分组）要用固定的 key，只在显示时翻译。测试默认按中文界面跑（`test/flutter_test_config.dart`）。
6. **配置与敏感信息红线**：
   严禁将以下信息提交至 Git：
   - 第三方服务 API Key / Token
   - 私钥、证书与生产环境凭证
   - 旧版本遗留的本地数据库 `.codelite/*.db*` 及构建产物 `target/`, `dist/`

---

## 已确认的产品决策（改界面 / 交互前先看）

开发中拿不准、经用户确认过的做法。总原则：**交互和布局一律参考 IntelliJ IDEA（新 UI）**；和这里冲突时以这里为准；有新的确认就追加一条，别让同一个问题再问一遍。

**编辑器**
- 未被引用的变量 / 字段 / 导入：只把文字变灰。不加黄色下划线，悬停也不弹提示。
- 找不到定义的引用（未解析的变量 / 方法）：文字标红，不用红色波浪下划线。警告仍是波浪线。
- 编辑区最右边的错误条要窄：8px（原 12px 被嫌宽）。点错误条上的标记跳到那个问题（光标到出错的行和列并滚到可见），悬停显示手形光标和错误信息；点空白处滚到文件对应位置；重叠时错误优先于警告（同 IntelliJ）。
- 文件在别处被改了（别的编辑器、格式化工具、脚本、git）：已打开的标签自动跟上。没保存修改的直接换成磁盘内容（可 ⌘Z 撤回）；有没保存修改的不覆盖任何一边，编辑区上方出提示条让用户选「载入磁盘版本 / 保留我的修改」，选之前不自动保存。靠项目目录的文件监视 + 切回窗口 / 切换项目时再对一遍 + 每次保存前先看一眼磁盘（`EditorSessionManager.syncWithDisk`）。
- 中文 / 日文输入法：编辑区接上系统输入法时，可打印字符一律交给输入法（先组字再上屏，经 `ImeTextInputBridge.updateEditingValue` 写回文档），编辑器不自己插；组字时退格 / 回车 / 方向键也归输入法。候选窗跟着光标（`reportCaret`）。没有输入法连接时（测试）才直接插字。
- **代码区右键菜单**（照 IntelliJ 编辑区的右键菜单，一项项补）：右键点在选区外先把光标挪过去，点在选区里保留选区；目前有剪切 / 复制 / 粘贴、**复制/粘贴特殊 ▸ 复制引用**。
- **复制引用**（IntelliJ 的 Copy Reference，⌥⇧⌘C / 其它平台 Ctrl+Alt+Shift+C，action id `CopyReference`，Keymap 里归「编辑」）：Java 里光标在声明上复制 `com.foo.Bar`（嵌套类 `com.foo.Outer.Inner`）、`com.foo.Bar#baz(com.foo.Dto, int)`（参数是擦除泛型后的全限定名，去掉注解 / final，数组和 `...` 保留，按 import / java.lang / 同包推断）、`com.foo.Bar#count`；光标在调用处先问语言服务器跳到定义（2 秒超时）再按定义算；都没有（非 Java、局部变量、没语言服务器）复制 `相对路径:行号`。复制后右下角提示复制了什么（`core/lsp/java_reference.dart`、`features/editor/copy_reference.dart`）。
- **转到声明或用法**（IntelliJ 的 Go to Declaration or Usages，⌘B / ⌘+单击，其它平台 Ctrl+B / Ctrl+单击，action id `GotoDeclaration`，归「导航」）：先问语言服务器（`textDocument/definition`，3 秒超时，能跨文件、认重载和作用域）；没有语言服务器时依次用当前文件大纲里同名的方法 / 字段 / 类、当前文件里像声明的那一处（`Type name =`、`var/let/const/val name`、参数，优先光标前最近的）、大写开头的名字找同名源文件里的类声明；都没有就右下角提示「找不到声明」。光标已经在声明上时改调 `textDocument/references`（`includeDeclaration: false`）查找用法：只有一处直接跳（先 `recordJump`，⌘[ 能回来），多处弹「显示用法」列表（代码按语言着色、文件名 + 行号、↑↓ / 回车 / 打字过滤 / Esc）；没有语言服务器时仍提示「已经在声明处」。也可直接按 **⌥⌘F7**（其它平台 Ctrl+Alt+F7，action id `ShowUsages`）弹同一用法列表（`usages_popup.dart`）。按住 ⌘（其它平台 Ctrl）滑过标识符 150ms 后预探测可跳时给该词画下划线并显示手形光标（同一 `(版本, 行, 词)` 缓存结果，松开 ⌘ / 移出 / 失焦立即清除）。跳走前记下位置：**⌘[ 后退、⌘] 前进**（也认 ⌥⌘← / ⌥⌘→，其它平台 Ctrl+Alt+← / →，action id `Back` / `Forward`；编辑区里这两组键不当方向键用，交给后退 / 前进，⌘← / ⌘→ 仍是到行首 / 行尾），每个项目记 50 个（`goto_declaration.dart`、`EditorSessionManager.recordJump`）。
- **悬停文档 / 快速文档**（IntelliJ 的 Quick Documentation，鼠标悬停约 500ms 或键盘 F1 / 其它平台 Ctrl+Q，action id `QuickJavaDoc`，归「导航」）：通过 `textDocument/hover`（2 秒超时）在词下方弹出浮层（`popupBg`、细边框、圆角 6、阴影），Markdown 渲染且代码块复用编辑器配色着色；同一位置有非 Unnecessary 诊断时合并显示在文档上方，并附「更多操作…（⌥↩）」链接。鼠标移入浮层不关、移出关，Esc / 打字 / 滚动 / 失焦关闭；服务端未就绪且无诊断时不弹（`lsp_overlay.dart`）。
- **快速修复 / 意图操作**（IntelliJ 的 Show Context Actions，各平台 Alt+Enter，action id `ShowIntentionActions`，归「编辑」）：在光标或选区处请求 `textDocument/codeAction`（带上覆盖此处的全部诊断，含 Unnecessary 以便移除未用符号），在光标下方弹列表（快速修复在前带黄色灯泡，重构/源码操作在后带蓝色扳手，↑↓ 选、回车执行、Esc 关、直接打字按名字过滤）。执行时按需先 `codeAction/resolve`，再经 `WorkspaceEditApplier` 落地 `edit` 或调 `workspace/executeCommand`（jdtls 的 `java.apply.workspaceEdit` 直接在客户端落地）；等待期间文档版本变了则整体丢弃并提示（`code_actions_popup.dart`、`workspace_edit.dart`）。
- **重命名符号**（IntelliJ 的 Rename，⇧F6，action id `RenameElement`，编辑器有焦点时重命名光标处符号，文件树有焦点时仍改文件名）：先 `textDocument/prepareRename`（`-32601` 跳过，退回光标处标识符），弹出 `RenameSymbolDialog`（样式同文件树重命名，全选旧名），回车发 `textDocument/rename` 并经 `WorkspaceEditApplier` 落地（含 jdtls 改类名带的 `RenameFile` 与打开标签跟随）；完成后右下角提示「已重命名 N 处，涉及 M 个文件」；无语言服务器时提示「需要语言服务器」，不做纯文本替换（`rename_symbol_dialog.dart`）。
- **重新格式化代码**（IntelliJ 的 Reformat Code，macOS ⌥⌘L / 其它平台 Ctrl+Alt+L，action id `ReformatCode`，归「编辑」）：有选区发 `textDocument/rangeFormatting`，否则发 `textDocument/formatting`，返回的 TextEdit 整批一步撤销；等待期间文档版本变了则整体丢弃并提示；无语言服务器时提示且不动文本。
- **代码补全**（IntelliJ 的 Basic Completion，action id `CodeCompletion`，归「编辑」）：输入服务端声明的 `triggerCharacters`（如 `.`、`::`、`->`、`@`）立即触发，输入 ASCII 标识符 120ms 防抖自动触发；手动触发默认 `⌃Space`（macOS 系统常把 `⌃Space` 绑给切换输入法，因此 macOS 另配备用默认键 `⌥⎋`，两者均可在 Keymap 中修改；其它平台 `Ctrl+Space`）。列表本地按前缀 / 驼峰分段即时过滤与高亮，`isIncomplete` 时防抖重拉；选中停顿 150ms 或 `F1` 调 `completionItem/resolve` 展示侧栏 Markdown 文档。`Enter` 插入、`Tab` 覆盖光标右侧同词剩余部分，携带 `additionalTextEdits`（自动导包）时与主插入合并为同一步撤销；支持 LSP snippet 占位符（`$1`/`${1:default}`/`${1|a,b|}`/`$0`）与 `Tab`/`⇧Tab` 跳转；中文 / 日文 IME 组字期间不弹、不抢回车与方向键；无语言服务器时不弹纯文本词补全（`completion_popup.dart`、`completion_snippet.dart`）。
- **转到行:列**（IntelliJ 的 Go to Line:Column，⌘L，其它平台 Ctrl+G，action id `GotoLine`，归「导航」，只在编辑器有焦点时生效）：弹「转到行:列」框，`[行] [:列]:` 输入框里填着当前「行:列」（从 1 起）并全选；认 `256`（行首）、`256:3`、`:3`（当前行）、`256,3`；行超过末尾到最后一行、列超过行尾到行尾；写错（字母、0）输入框标红、不关。回车 / 确定跳过去（收起的段展开，那一行滚到上三分之一），换了行就记一次位置，⌘[ 能回来；Esc / 取消不动；关框后焦点回编辑器（`go_to_line_dialog.dart`）。
- 每个项目都恢复上次的状态：打开的标签、光标、滚动位置。从文件树打开的标签存的是绝对路径，也要恢复。
- Markdown 有 Editor / Editor+Preview / Preview 三种模式。能接开源库就接开源库（现用 `flutter_markdown_plus` + `markdown`）；两栏同步滚动不能卡。
- HTML 文件：编辑器右上角列出本机装了的浏览器，点哪个就用哪个打开。打开方式同 IntelliJ：经内置服务器按 `http://localhost:63342/<项目名>/<相对路径>` 打开，不用 file://。**每个项目一个服务器**，第一次用时启动，项目关闭时随之关闭（`ProjectContext.browserUrlFor`、`core/platform/web_server_native.dart`）；63342 被占了（别的项目或 IntelliJ）就往后找空端口；只听本机、只认 Host 为 localhost 的请求。

**界面语言**
- 设置 ▸ **语言和地区**（导航第一项）选「中文 / English」，换了**立刻生效**（整个界面连同开着的对话框按新语言重画，不用重启），记在设置文件的 `language`；没选过时跟系统语言（中文系统用中文，其余英文）。macOS 系统菜单里 Quit / Hide / Services 等系统自带项由系统按系统语言显示，不归这个设置管。
- 中文界面里所有术语都用中文（提交、推送、拉取、回滚、储藏、拣选、变基、问题、按键映射……，照 JetBrains 中文语言包），英文界面全英文；以前中英混排的地方（Problems 面板标签、「Opening」等）都按这条改了：Problems 面板标签中文是「全部 / 错误 / 通知」，英文是 All / Errors / Notify；「Opening」中文叫「打开的项目」。

**整体外观（分支 `feat/islands-ui`）**
- 完整复刻 IntelliJ 新 UI 的「Islands Dark」：标题栏、活动条、状态栏和岛之间的缝是窗口底色 `#24282C`；编辑区、侧边工具窗、底部工具窗是一块块 8px 圆角的岛 `#181A1C`，岛之间留 5px 缝（缝就是拖动调整大小的地方）。颜色是从用户给的 IntelliJ 截图逐像素取的，见 `IntelliJTheme` / `IntelliJMetrics`、`core/theme/island.dart`。
- 标题栏：左边红绿灯、项目、分支，左侧带项目颜色的光晕；右边 Current File ▾、运行、调试、⋮，再隔开是搜索和设置。没有搜索框、没有文件路径、没有撤销 / 重做按钮（⌘Z 照常）。
- 悬停提示（所有 Tooltip：blame、按钮……）是深底白字：`popupBg` 底、细边框、圆角 6、阴影、`textHigh` 字，统一在 `IntelliJTheme.darkTheme` 的 `tooltipTheme` 里，单个 Tooltip 不要自己配颜色。
- 编辑器标签是圆角块，选中的是蓝灰底 `#25334E`，没有下划线；× 只在选中或悬停时出现。活动条选中的按钮是实心灰色圆角块。代码区默认配色 Islands Dark（Markdown 标题是粉色 `#C77DBB`）。

**工具窗与布局**
- 工具窗标题栏只放 ⋮（移动到 / 隐藏）和 —；不要单独的「拆分」按钮。
- 侧边工具窗可以放在左侧或右侧，每侧分上 / 下两块。
- 右侧栏始终显示，顶上是通知，下面是停靠在右侧的工具窗按钮；展开时面板在编辑区和右侧栏之间。
- 右侧面板和编辑区之间的分隔线要细，参考左侧，不要夹一条宽带。
- 构建工具窗参考 IntelliJ 的 Maven 窗口：模块树 → Lifecycle / Plugins / Dependencies → 任务，双击运行。新的构建工具通过插件清单（`buildTools`）扩展。
- **make 工具窗**（同 IntelliJ 的 make 插件，默认停在右侧下半块）：项目里有 Makefile（`Makefile` / `makefile` / `GNUmakefile` / `*.mk`，子目录里的也算）才出现按钮；树是 Makefile → 目标，双击 / 选中后 ▶ / 回车在新终端标签里跑 `make <目标>`（子目录的加 `-C`，非默认文件名加 `-f`）；工具栏：运行、重新加载、全部展开 / 折叠、按名字排序、显示 `.PHONY` 等特殊目标（默认隐藏）、设置。Makefile 编辑区的目标行在行号栏有绿色 ▶，点了运行。make 的路径在 设置 ▸ Build Tools ▸ Make（空 = PATH 里的 make，可浏览、检测版本）。文件树里 Makefile 用 M 图标。目标是 Dart 自己读的（`core/build_tools/makefile.dart`），不跑 make。
- 插件市场暂时不做。

**文件树**
- 文件图标：同一种文件在文件树、编辑器标签、Go to File 里是同一个图标（`fileTypeIconWidget`）。Markdown 是画出来的 Markdown 标志（圆角框里 M + ↓，`MarkdownIcon`），Makefile 是 M（`MakefileIcon`），其余是按语言选的 Material 图标。
- 别处新建 / 删除文件时文件树自动刷新（文件监视在 Rust，`target/`、`node_modules/`、`.git` 等构建产物和临时文件的事件不触发刷新）。
- 快速搜索（IntelliJ 的 speed search）：**只在文件树有焦点时生效**（点一下文件树）。直接打字在已展开的节点里找，选中跳到第一个匹配（从当前选中往下找，到底回到顶上），匹配字符高亮，顶上浮一个搜索框（没匹配时红字）；↑↓ 在匹配间跳，回车打开文件 / 展开目录，Backspace 删字，Esc 或失去焦点退出。匹配不分大小写，先找连续出现，否则分段匹配、每段从词首开始（`admser` → admin-service，`stmgc` → SeaTunnelMigrationGroupController）。不搜时 ↑↓ 移动选中，→ 展开 / ← 收起或回到上一级，回车打开。
- **总是选择打开的文件**（IntelliJ 的 Always Select Opened File）：项目工具窗标题栏「全部折叠」左边的瞄准镜按钮是**开关**：点亮（灰底圆角块、图标变亮）后文件树跟着编辑器当前的文件走——换标签、打开文件、⌘B 跳走时都展开它所在的各级目录（没扫描过的先读出来）、选中它、不在视口里就滚到中间，只展开那一路，别的目录不动；再点一下熄灭，树不再跟。点亮时立刻定位一次，工具窗重新打开、切换项目时也定位。项目外的文件不管。开关记在设置文件的 `projectView.alwaysSelectOpenedFile`，重启还在（`_selectOpenedFile`、`SettingsStore.alwaysSelectOpenedFile`）。
- **右键菜单**（照 IntelliJ 项目视图的右键菜单，一项项补）：右键一行（触控板双指轻点、macOS 上 Control+单击也算）先选中它，在点的地方弹菜单。目前有 **Rename...**（⇧F6，action id `RenameElement`，Keymap 里归「重构」）：弹「Rename」框 `Rename file 'X' to:`，文件选中扩展名前的部分、目录选中整个名字；回车确定、Esc 取消；名字带 `/`、为空或目标已存在就在框里标红说原因、不关框（不覆盖，只改大小写可以）。改名前先保存没保存的修改；打开着的标签（目录改名时是它下面的）跟到新路径，内容、光标、撤销历史都留着，语言服务器按新路径重开；展开着的目录保持展开。只改文件名，**不改代码里对它的引用**。项目根和单独打开的文件不能在这里改名（菜单项灰掉）（`WorkspaceStore.renamePath`、`EditorSessionManager.retargetPaths`、`rename_dialog.dart`）。

**Go to File**
- ⇧⌘O（其它平台 Ctrl+Shift+N，可在 Keymap 里改）弹出 IntelliJ 式的按文件名查找：文件清单常驻 Rust，打字实时模糊匹配；没有 `/` 只匹配文件名，有 `/` 匹配路径；`Foo.java:120:5` 打开后跳到那一行那一列；没输入时列出打开着的标签；↑↓ 选，回车打开，Esc 关。不收 `.git`、`node_modules`、`target`、`build`、`.dart_tool`、`.gradle`、`.idea`、`out` 下的文件（`.github` 这类点目录照收，同 IntelliJ）。

**Find in Files**
- ⇧⌘F（Ctrl+Shift+F）在文件中查找、⇧⌘R（Ctrl+Shift+R）在文件中替换，同 IntelliJ 的弹窗：顶上标题 +「N 处匹配，共 M 个文件」（到上限 1000 显示「1000+」）+ 文件掩码（勾上才生效；单个 `*.java` 交给搜索，多个用逗号分开、`!` 开头排除，结果出来再筛；下拉里有常用掩码）+ 切换替换；输入框 + 清除 + Cc / W / .*；范围「在项目中 / 目录」（目录默认当前文件所在目录，可输入或浏览）；结果**每行一处**（同一行几处合成一行、全部标黄），代码按语言着色，右边「文件名 行号」；下面是选中那处的文件名和目录，再下面是**预览**（滚到匹配那行、那行高亮）。**边打字边搜：停下 300 ms 就搜**，不用按回车；切 Cc / W / .* / 掩码 / 范围立刻重搜。↑↓ 选、单击选中（看预览）、双击或回车打开（跳到那一行那一列），Esc 关。编辑器里选中了一行之内的文字就带进输入框，否则是上次搜的（选项也记着）（`global_search_modal.dart`，`ApiClient.searchWorkspace` 的 `directory` 选项）。

**Recent Files**
- ⌘E（其它平台 Ctrl+E，action id `RecentFiles`，Keymap 里归「导航」）弹出 IntelliJ 式的「最近的文件」：左栏是工具窗（提交、项目、make、终端、问题、结构、Git、Maven、打开的项目、拉取请求，有快捷键的显示快捷键，点了 / 回车打开那个工具窗，已开着就保持开着），右栏是最近打开过的文件（新的在前，**标签关了的也在**，已删除的不列），底部是选中文件所在目录（`~/` 开头）。打开时选中第二个（第一个是当前文件，⌘E 回车 = 回到上一个文件）。同名文件后面灰字标相对目录，项目外的文件标位置。弹出来后再按 ⌘E（或点右上角）切换「仅显示已编辑」（标题变「最近编辑的文件」）；直接打字是快速搜索（同文件树的匹配规则），Esc 先清搜索再关；↑↓ 选、←→ 换栏、回车打开；选中 / 悬停的行右边有「在右侧拆分中打开」。最近文件和编辑过的文件每个项目各记 50 个，存在会话里（`sessions.json` 的 `recent` / `edited`），别处改了磁盘内容不算编辑（`EditorSessionManager.recentFiles` / `editedFiles`、`recent_files_dialog.dart`）。
- **Switcher**（⌃⇥，⌃⇧⇥ 反向，各平台都是 Ctrl，action id `Switcher`，Keymap 里归「导航」）：和 Recent Files 同一个弹窗（标题「切换器」），左栏工具窗前面是助记键（0 提交、1 项目、3 make、4 终端、6 问题、7 结构、9 Git、M Maven、O 打开的项目、P 拉取请求），右栏是**打开着的**文件，按最近用过的排（当前的在最前）。按住 Ctrl：Tab 往下选、⇧Tab 往上（到头绕回），**松开 Ctrl 打开选中的**；按住 Ctrl 再按助记键打开那个工具窗；方向键 / 回车 / Esc 照常。一开始选中第二个（⌃⇧⇥ 时选最后一个），所以 ⌃⇥ 按一下就松开 = 回到上一个文件。编辑区和终端里的 ⌃⇥ 不再当 Tab，交给 Switcher（`showSwitcherDialog`）。

**Search Everywhere**
- **连按两下 Shift**（中间不按别的键、间隔 400 ms 内；按着 Shift 打大写字母不算；action id `SearchEverywhere`，Keymap 里可以再加组合键）弹出「随处搜索」：标签 全部 / 类 / 文件 / 符号 / 操作（Tab / ⇧Tab 换标签），输入框，结果列表（「全部」按组列出，每组最多 6 条）。文件走 Rust 文件索引（支持 `Foo.java:12`）；类和符号走语言服务器的 `workspace/symbol`，类另外按文件名找源文件（没有语言服务器也能找）；操作是快捷键表里的操作，中英文都能搜，回车执行。**粘贴「复制引用」的结果**（`com.foo.Bar#baz(com.foo.Dto)`，前面的包可以只给后半段）：按包路径找到 `Bar.java`，在里面按参数类型挑出那个重载，**方法排第一行**、类排第二行，回车直接跳到方法（`search_everywhere_dialog.dart`、`search_everywhere_sources.dart`、`double_shift.dart`）。

**项目**
- 一个进程同时打开多个项目，都留在内存里，切换只是换显示哪一个。「Opening Projects」列表里点 × 才真正关闭，关闭时有未保存的修改要问。
- 标题栏的项目下拉：直接打字就开始搜索、过滤项目（IntelliJ 的做法）。
- **单独打开一个文件**：File → Open 的系统面板目录和文件都能选（`pickProject`；新建 / 克隆的「位置」仍只选目录）。选了文件就像项目一样出现在 Opening 里（名字 + 路径，可归组、重启恢复、最近打开里也有），标题栏项目名是文件名，打开即显示这个文件。工作目录是它所在的目录（终端从这里开、Git 分支照常），但**不把那个目录当工程**：文件树只有这个文件，不监视 / 不索引目录（Go to File 只有打开的标签），不探测 Maven / Makefile，不起语言服务器（着色、结构视图走 Rust 语法树），全局搜索 / 替换只在这个文件里；会话（光标等）按文件自己的路径记（`ApiClient.openSingleFile`、`WorkspaceStore.openSingleFile`）。
- 打开项目面板标题叫「Opening」。**项目组**（同 IntelliJ 的 Project Group）：标题栏的 ＋ 只用来新建项目组（打开项目走标题栏项目下拉 / File 菜单）；把项目拖到组上归进去，拖到组外移出（右键菜单也能移）；组**记住成员**，项目关掉后在组里显示成灰色，点一下重新打开；组的右键菜单有全部打开 / 全部关闭 / 重命名 / 删除（删组不关项目）。
- **语言服务器省内存**（jdtls 一个项目五六百 MB）：① Java 服务端启动时自动补 `-XX:+UseParallelGC -XX:GCTimeRatio=4 -XX:AdaptiveSizePolicyWeight=90 -Dsun.zip.disableMemoryMapping=true`（同 VS Code 的 Java 插件；对已装插件和 Homebrew 的 `jdtls` 都生效，`LspService.withJvmMemoryFlags`）；② 项目在后台超过 15 分钟，停掉它的语言服务器（状态栏「已暂停」），切回来 / 打开文件 / 有请求时再起，按当前内容重放；③ **同一项目组里的 Java 项目共用一个 jdtls**（多工作区目录，按组 id 共用，缓存一个组一份，改名不重建索引；移进 / 移出组时该项目换到对应的进程）。

**Git**
- Commit 工具窗的 **Rollback**：勾选了文件就回滚勾选的那些（勾上「Changes」就是全部），一个都没勾才回滚选中（高亮）的行；Unversioned 的新文件不算。确认框里列出这次要回滚的文件（`_rollbackTargets`）。
- merge / rebase 有冲突时，标题栏出现两个按钮：一个弹出冲突文件列表，一个 × 中止这次合并。
- Git 工具窗（Log）的 **Branch 筛选默认是 HEAD**（只看当前分支的历史，左边分支树的「HEAD (Current Branch)」高亮）；点 × 清掉就看所有分支，下次打开 Git 窗口时如果没选分支又回到 HEAD；选了别的分支就保持（`GitLogStore.defaultToHead`）。
- Git 工具窗（Log）筛选栏：左边是搜索框和 Branch / User / Date / Paths 筛选；刷新、Cherry-Pick、显示详情、跳转这几个工具按钮靠右，紧挨着最右边的 **Pull / Push**（只有图标，大小、线宽和其它工具按钮一致：箭头 + 托盘，Pull 向下、Push 向上；默认和左边工具按钮一样灰，按下时 Pull 蓝 `#4A86F7`、Push 绿 `#3DD68C` 并衬同色深底；**正在 Pull / Push 时那个按钮的图标换成同色转圈**，结束才恢复，期间两个都点不了，标题栏分支菜单发起的也一样，看 `BranchStore.busy`）。Push 先弹「Push Commits」确认框：`分支 → 远程 : 分支`（第一次推的标 New，推后设为上游）+ 这次要推的提交列表，确认才推；没有要推的就不能点 Push。Pull（Update）时本地有没提交的改动先弹框列出来，选「Stash 后更新」（先 stash，拉完自动恢复；恢复有冲突就留在 stash 里并提示）/「直接更新」/ 取消。标题栏分支菜单的 Update / Push 也走同样的确认（`git.outgoing`、`git.local_changes`、`git.update` 的 `stash`）。
- Git Blame 注释（编辑器行号栏、Merge 窗口）：作者名最多显示 6 个字符，多的用 `...` 省略（按字符算）；鼠标停上去弹小窗，第一行完整作者名，第二行 提交号 · 日期 · 提交说明（`blameShortName`、`blameTooltip`）。
- 解决冲突用三栏 Merge 窗口（标题叫「Merge」，不叫「Open File」），中间的结果栏可以直接编辑。右键左 / 右两栏的行号 ▸ Annotate with Git Blame：在文字和行号之间显示每行的「日期 作者」（今天的显示「今天」/ Today），悬停看提交号和提交说明，再右键 Close Annotations 关掉；两栏各开各的。注释取自那一侧来自的提交（合并：HEAD / MERGE_HEAD；变基两侧对调：REBASE_HEAD / HEAD；cherry-pick / revert 同理），`git.merge_blame`。

**快捷键**
- 快捷键可配置，默认键位同 IntelliJ（macOS「Mac OS X 10.5+」；其它平台「Default」），存储格式和 action id 也用 IntelliJ 的（`meta 1`、`ActivateProjectToolWindow`），所以能直接「从 IntelliJ 导入」：读最新 `IntelliJIdea*` 配置目录的 `options/mac/keymap.xml`（当前配置名）+ `keymaps/*.xml`（用户改的）+ 安装包 `lib/app.jar` 里的自带配置，沿 parent 链解析；macOS 键位继承 `$default` 时 Ctrl 换成 ⌘（IntelliJ 自己也这么换）。设置 ▸ Keymap 可加（按下组合键录入，冲突的从原操作移走）、删、恢复默认。设置文件只存改过的（`keymap.overrides`）。
- 第一批是打开 / 收起工具窗：⌘1 项目、⌘0 Commit、⌘6 Problems、⌘7 结构、⌘9 Git、⌥F12 终端、⇧⌘F12 隐藏 / 恢复所有工具窗；PR、Opening Projects、Maven 默认无快捷键。再按一次同一个键收起（同 IntelliJ）。活动条按钮的提示跟着显示当前快捷键（`core/keymap/`、`features/settings/keymap_page.dart`）。
- **编辑**分类：复制行 / 选中内容（IntelliJ 的 `EditorDuplicate`，默认 ⌘D，其它平台 Ctrl+D）——没选中时把当前行复制到下一行、光标跟到新行同一列；选中时在选区后接一份并选中它；算一步撤销。编辑区自己按快捷键表匹配（只在编辑器有焦点时生效，`EditorViewWidget.keymap`）。
- **当前文件中查找**（同 IntelliJ 的 Find，归在「编辑」分类）：⌘F 在编辑区顶部弹出查找条（选中了一行之内的文字就带进去）：输入框、清空、Cc 区分大小写、W 整词、.* 正则、`当前/总数`（没有匹配时红字 0 results，正则写错输入框变红）、↑ ↓、关闭；边输边选中光标处往后的第一个匹配并滚过去，所有匹配绿色底（`#32593D`），当前那个加蓝框；回车 / ⌘G 下一个、⇧回车 / ⇧⌘G 上一个（到头绕回，其它平台 F3 / ⇧F3）；Esc 关掉、焦点回编辑器、选区留在当前匹配，关了以后 ⌘G 还能接着找。action id `Find` / `FindNext` / `FindPrevious`（`features/editor/find_bar.dart`）。替换（⌘R）还没做。
- **上移 / 下移行**（IntelliJ 的 Move Statement Up / Down，⇧⌘↑ / ⇧⌘↓，其它平台 Ctrl+Shift+↑ / ↓，action id `MoveStatementUp` / `MoveStatementDown`，归「编辑」）：光标所在行（有选区时是选区跨过的那几行，选区停在下一行行首时那一行不算）整行和上 / 下一行对调，光标和选区跟着走，算一步撤销；已在第一 / 最后一行时不动。目前按**行**移动，不像 IntelliJ 那样把整个语句 / 方法块一起挪（`CodeEditorController.moveLines`）。
- ⌘X 没选中时（同 IntelliJ）：删掉当前行并把这一行（带换行）放进剪贴板，下面的行上来、光标留在同一列；接着 ⌘V 时这一行作为整行插到光标所在行的上面（可以 ⌘X / ⌘V 挪行）。选中了还是只剪选中的。
- 代码折叠（同 IntelliJ）：⌘- 折叠光标所在的段、⌘= 展开、⇧⌘- 全部折叠、⇧⌘= 全部展开（其它平台 Ctrl）；action id `CollapseRegion` / `ExpandRegion` / `CollapseAllRegions` / `ExpandAllRegions`。

**通知与错误日志**
- 提示和错误不再用底部整条的 SnackBar：一律在窗口**右下角弹卡片**（同 IntelliJ 的通知气泡；右活动条左边、状态栏上面，宽 380，`popupBg` 底、细边框、圆角、阴影）。卡片是「标题（加粗）+ 原因」（按第一个冒号拆，`splitNotice`），左边红色 / 蓝色图标，右上 ×；错误停 10 秒、普通提示 4 秒，鼠标停在上面不收；最多同时 3 张。
- 错误和普通提示（已推送、已提交……）**各记最近 10 条**，在底部的 **Problems** 工具窗里看（同 IntelliJ 的 Problems，⌘6 / 其它平台 Alt+6，action id `ActivateProblemsViewToolWindow`）。按钮在**右活动条最下面（右下角）**。标题栏 Problems + **「全部 / Errors / Notify」**三个标签（带条数，默认「全部」，记住上次选的）和 —；「全部」是两类按时间排在一起，新的在前。左边竖排工具按钮（复制全部、清空，都只管当前标签）；每条是图标（错误红、提示蓝）、标题、原因、时间、复制；空的时候居中灰字。有没看过的**错误**时 Problems 按钮和右活动条顶上的铃铛亮红点（提示不亮），点铃铛也是打开 Problems。全应用一份，不分项目（`features/notifications/notifications.dart`：`NotificationCenter`、`ProblemsFilter`、`showNotice`、`ProblemsPanel`）。

**窗口**
- macOS 左上角是真的关闭 / 最小化 / 缩放按钮（系统红绿灯），不要弹窗。

**待确认（先按猜测做了，用户还没明确表态）**
- 代码折叠：展开着的段的箭头只在鼠标移到行号栏时出现（IntelliJ 新 UI 默认），收起的一直显示；打开文件时不自动折叠 import（IntelliJ 默认会折叠）。收起的行尾显示「...」块和结尾的括号，按下就展开。
- 底部工具窗现在横跨左右两条活动条之间的整个宽度，左侧的项目面板也因此停在终端上方，不再是从上到底的整列（照 IntelliJ 截图做的）。用户如果想要左侧整列，就做成选项。
- 构建工具窗（Maven）的默认位置：最初用户选的是「左侧竖条」，后来参考 IntelliJ 截图改成了默认在右侧。已经存过布局的用户按存的来。

---

## 常用命令速查

### 全栈一键命令（根目录 `/Volumes/space/projects/code-lite-x/`）
```bash
# 1. 执行 Rust 全工作区离线单元测试与集成测试 (必须 0 failed)
export PATH="$HOME/.cargo/bin:$PATH" && cargo test --offline --workspace

# 2. 编译 Rust Core C-ABI 动态链接库 (Debug 用于开发与 FFI 联调)
export PATH="$HOME/.cargo/bin:$PATH" && cargo build --offline -p code-lite-ffi

# 3. 运行 Flutter 客户端全套自动化测试 (必须 0 failed)
cd apps/code_lite_ui && /Users/dev/development/flutter/bin/flutter test

# 4. 一键打包 macOS 原生独立分发产物 (自动构建 Release 动态库与 Daemon 并收集至 dist/)
bash scripts/build_macos_release.sh
```

### Rust Core 独立子模块调试（`crates/`）
```bash
# 针对特定 crate 运行测试
cargo test --offline -p code-lite-core       # 仅守护进程使用的文本缓冲(App 编辑器已是纯 Dart)
cargo test --offline -p code-lite-fs         # 工作区扫描/搜索(仅守护进程使用,App 已改用 Dart 实现)
cargo test --offline -p code-lite-terminal   # PTY 交互终端会话
cargo test --offline -p code-lite-ffi        # C-ABI 导出(终端)

# 编译独立后台守护进程
cargo build --release --offline -p code-lite-app
```

### Flutter 桌面客户端（`apps/code_lite_ui/`）
```bash
# 本地热重载运行桌面版 (需宿主完整安装 Xcode / Desktop 支持)
/Users/dev/development/flutter/bin/flutter run -d macos

# 静态代码分析与机械性修复
/Users/dev/development/flutter/bin/flutter analyze
```

---

## 前端架构规范 (`apps/code_lite_ui/`)

### 目录分层结构
* `lib/core/ffi/`：底层动态链接库封装（`codelite_bindings.dart`），负责指针内存安全编解码（`_toCString` / `_fromCString`）；
* `lib/core/fs/`：纯 Dart 工作区文件树扫描与全局搜索/替换（`workspace_fs.dart`），在后台 Isolate 中执行；
* `lib/core/git/`：纯 Dart Git 引擎（`git_service.dart`），通过 `Process.run` 调用系统 `git` 命令行；Git 不再经过 Rust FFI；
* `lib/core/github/`：GitHub Pull Request 服务（`github_service.dart`），经本机 `gh` 命令行（`gh pr` / `gh api`）读写 PR、评审与评论，应用不保存 token；
* `lib/core/plugins/`：插件框架（声明式 `plugin.json` + 独立进程）。`plugin_manifest.dart` 定义清单格式（语言、着色规则、语言服务器、构建工具 `buildTools`、安装步骤；`bundled: true` 为随 IDE 自带、默认启用、只能停用不能卸载），`builtin_catalog.dart` 是随 IDE 打包的插件目录（以后由插件市场提供同格式索引），`plugin_host_io.dart` 负责下载解压 / 运行安装命令 / 展开变量（装到 `~/.codelitex/plugins/<id>`，走系统代理），`plugin_manager.dart` 管理安装状态、新语言提示，并把语言服务器启动方式交给 LSP；
* `lib/core/state/`：应用状态。**一个进程可同时打开多个项目**：`project_manager.dart`（`ProjectManager`）管打开列表 / 当前项目 / 关闭，列表存 `~/.codelitex/open_projects.json`，启动只加载当前项目，其余首次切到时才加载；`project_context.dart`（`ProjectContext`）是**每个项目一份**的状态包（自己的 `ApiClient`——含独立的 Rust 终端上下文、语言服务器、Git——以及编辑会话、工作区、终端、Git 日志、分支、PR、构建工具窗）。切换项目只是换显示哪一份，其它项目留在内存里照常运行，关闭才释放。窗口布局、设置、插件、编辑器外观是全局共享的。新写的异步 store 要混入 `DisposeSafeNotifier`（`dispose_safe.dart`），因为项目随时可能被关闭；
* `lib/core/lsp/`：Dart 实现的 LSP 客户端与文件大纲（outline；没有语言服务器时先用 Rust 语法树的大纲 `rustOutline`，再退回正则大纲）。服务端进程可以被项目组共用（`LspService.shareKeyFor` / `_shared`），后台久了挂起（`setActive`、`idleTimeout`）；Rust 侧不再有 LSP / 代码图谱；
* `lib/core/build_tools/`：构建工具的模块树与命令拼装（`build_model.dart`）。插件清单的 `buildTools.model` 按名字选 IDE 内置读取器（目前 `maven`：`maven_reader.dart` 读 pom.xml 的 `<modules>`，`xml_lite.dart` 是不依赖外部包的极简 XML 解析）；
* `lib/core/client/`：高层业务客户端（`api_client.dart`），封装异步 Future/Stream，并在 FFI 动态库未加载时无缝回退至离线 Mock 逻辑；
* `lib/core/theme/`：全局主题与样式（`intellij_theme.dart`），锁定 JetBrains Darcula 经典配比；
* `lib/features/editor/`：代码编辑器区域（纯 Dart：文本、撤销/重做历史、语法高亮、文件读写）；
* `lib/features/editor/syntax/`：语法引擎（Java / Dart / JS / TS / Python / Go / Rust 另有 Rust 里的语法树着色，见 `docs/rust-core.md` 第 6 项；`DocumentHighlighter(treeSitter: true)`，没跟上的行用下面的逐行分词）。`languages.dart` 是各语言的声明式定义（关键字、注释、字符串、注解……），`LanguageRegistry` 按扩展名 / 文件名 / `#!` 识别语言；`tokenizer.dart` 逐行分词并携带跨行状态；`DocumentHighlighter` 只重算改动行。新增语言＝加一份 `LanguageSpec`；
* `lib/features/tree/`：左侧工作区文件树（`project_explorer.dart`）；
* `lib/features/bottom_tools/`：底部工具箱（`bottom_tools_widget.dart`），整合真实 Git 分支控制台与交互终端；
* `lib/features/pull_requests/`：左侧 Pull Requests 工具窗（列表/筛选/详情）、PR 并排差异标签（行内评审评论、右键菜单）与 Timeline 标签；
* `lib/features/build_tools/`：左侧构建工具窗（Maven 等）。项目根有插件声明的标记文件（pom.xml）时活动条才出现按钮；模块树 → Lifecycle → 任务，双击在新终端标签里运行（有 mvnw 用 `./mvnw`，子模块带 `-f`）；
* `lib/features/tool_window/`：侧边工具窗的位置与标题栏。`LayoutStore` 里每个 `SideTool`（项目 / Commit / PR / 结构 / Opening Projects / 构建）可以放在左侧或右侧（`ToolSide`），每侧再分上 / 下两块（`ToolSlot`），上下都开着时拆分显示（`side_split_view.dart`）；标题栏 ⋮ ▸ 移动到 ▸ 四个位置。右活动条（`RightStripeWidget`）始终显示，顶上是通知，下面是停靠在右侧的工具窗；构建工具窗（Maven）默认在右侧（同 IntelliJ）。底部工具窗横跨两条活动条之间的整个宽度，左右工具窗停在它上面。位置存在设置文件的 `layout` 里；
* `lib/features/make/`：make 工具窗（`MakeStore` 每个项目一份，`MakePanel`）；Makefile 解析与命令行在 `lib/core/build_tools/makefile.dart`；
* `lib/features/projects/`：左侧「Opening」工具窗（打开的项目列表，点击切换，× 真正关闭；项目组 `ProjectGroup` 存在 `open_projects.json` 的 `groups` 里，拖拽归组）；
* `lib/features/search/`：全局搜索模态框（`global_search_modal.dart`，支持 `Cmd+Shift+F` 快速唤起）。

### 状态流转与交互规范
1. **统一门面**：界面所有数据请求统一经由 `ApiClient` 发起，严禁在 Widget 内直接执行 raw `DynamicLibrary` 指针操作；
2. **防溢出与自适应**：在多列布局（如 Git 控制面板）中，固定侧边栏宽度并对中央可伸缩区域采用 `Expanded`，标题与路径行始终配置 `overflow: TextOverflow.ellipsis`。

---

## Rust Core 后端架构规范 (`crates/`)

### Crates 职责划分

```
crates/
 ├── code-lite-core      # 文本缓冲(仅守护进程使用;App 的编辑器内核已迁到 Dart)
 ├── code-lite-fs        # 全局搜索、文件索引、文件监视、行级差分(经 FFI 给 App 用)
 ├── code-lite-syntax    # 语法树(tree-sitter):编辑器的语法着色,每个打开的文档一份
 ├── code-lite-terminal  # PTY 交互终端会话管理
 ├── code-lite-ffi       # C-ABI 动态链接导出层(终端)
 └── code-lite-app       # 原生轻量化独立后台守护进程 (Daemon)
```

### 关键架构机制
1. **内存管理规范 (`code-lite-ffi`)**：
   - 跨语言字符串严格遵循「Rust 分配、Rust 释放」原则；
   - 导出 `codelite_string_alloc` 与 `codelite_buffer_free`，禁止跨 FFI 边界由 Dart 侧释放 Rust 裸指针。

---

## 验证与发布规范

1. **提交前自动化验证**：
   - Rust 校验：运行 `cargo test --offline --workspace`，必须 **0 failed**；
   - Flutter 校验：运行 `flutter test`，必须 **0 failed**；
   - **不要在本文档写死测试数量。** 数量随功能增长而变,写死必然过期(曾写 66/19,实际已到 99/35),一律以本次运行的实际结果为准。
2. **发布打包验收**：
   - 运行 `bash scripts/build_macos_release.sh`；
   - 检查 `dist/release/macos/` 下包含优化后的 `libcodelite.dylib` 与 `code-lite-app`，并在具备完整 Xcode 环境的主机上验证独立应用 `CodeLiteX.app` 的正常拉起。
3. **功能点自动 Git 提交准则**：
   - 每一个功能点 / 演进子阶段（例如 Phase 8.1, Phase 8.2 等）改完并通过全部测试（Rust + Flutter 全绿）后，必须**自动执行 Git 提交**；
   - 提交信息遵循 Conventional Commits 规范（如 `feat(phase-8.1): lsp process supervisor & incremental did_change`），清晰记录里程碑。
4. **CodeGraph 知识图谱自动同步准则**：
   - 每次代码改动与验证完成后，必须立即同步 CodeGraph 代码索引：
     ```bash
     /Users/dev/.nvm/versions/node/v24.15.0/bin/codegraph sync /Volumes/space/projects/code-lite-x
     ```
   - 并在 MCP 中确认图谱状态（`codegraph_status`），确保后续代码理解、符号跳转与调用链始终处于最新、最准确的 AST 状态。
