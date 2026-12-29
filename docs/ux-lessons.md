# uTable / uTerm 体验优化经验 → uGit 原生重写对照

> 2026-11-16 · 只读研究，未改任何仓库。
> 资料：uTable `main`（680 提交）、uTerm `main`（1199 提交）、uAppKit `main`（97 提交）的 `git log` / 提交说明 / 源码注释 / `docs/`；
> uGit-native `native` 分支 HEAD `ee94405c62`（M0–M3 与 `native-autotest` 已合并；研究期间另一个 agent 还在提交，行号以此 HEAD 为准）。
> 核心文档：`uTable/docs/table-rendering-guide.md`（选型与硬约束）、`uTable/docs/swiftui-scroll-perf-playbook.md`（量法）、`uTerm/docs/scroll-perf-findings.md`（「与 uTable 结论不同之处」「探针纪律」两节必读）。
> 提交 hash 前缀：uTable 7 位、uTerm 8 位、uAppKit 7 位，均可 `git show` 复核。

---

## 1. 经验清单（按主题）

每条：**现象 / 根因 / 解法 / 出处**。

### A. SwiftUI 列表与滚动

**A1 每行多个 `Button` 让列表塌掉**
- 现象：权限网格、设计器列行、导出选表等滚动掉帧，1000 行档最坏停顿 561ms。
- 根因：每个 plain `Button` 自带 `_FocusRingView` + `KeyViewProxy`，同屏交互元件总数决定挂载、hitTest 与布局成本，和行数、每行元件数都成正比。阈值大约是每行 4~5 个；每行 1 个和全静态差不多。
- 解法：行用 `contentShape + onTapGesture`，手工补 AX（`isButton` + label + **默认动作**）；`UDTriCheckbox(interaction: .dense)` 就是这样做的。先数每行元件数再动手，每行只有 1 个时去掉它反而让 hitTest 变慢（44 → 80µs）。
- 出处：uTable `5b1524b` `a13d896` `a290f42` `6a26d0b`；`UDTriCheckbox.swift:7-16`；guide §T3-1、§二反例表；uTerm findings 一·5、二·6。

**A2 `LazyVStack` 不是白拿的，有四条判据**
- 现象：小规模列表换懒栈后 p95 2.39 → 7.08ms；行很贵时只换懒栈不做活行，帧 10 → 50ms；AI 消息流用懒栈两次卡死到秒级。
- 根因：懒栈回收行时省的是挂载，滚动时就得现建行。`scrollTo` 会触发 `measureEstimates` 全量测量，弹性容器多次提案还会级联放大。
- 解法：要同时满足四条：没有被 `withAnimation` 包着的 `scrollTo`；容器给的是固定或填充提案；行高稳定且估算便宜；量过它确实回收行（全程扫完后数 NSView）。不到 100 行基本没收益，下拉浮层定为 >20 项才用懒栈，uTerm 分组层定为 `lazyRowThreshold = 120`。行贵又被回收时要配「活行 / 展示态行」，消息流这类需要贴底跟随的列表用普通 `VStack` 加渲染窗口。
- 出处：uTable `753575d` `5e5d490`，guide §T3-2/3；uTerm findings 一·1、二·7/8/9/10。

**A3 行体里的循环比控件更贵**
- 现象：权限屏角色 rail 一行要查 50 万次表；侧栏每次击键 93ms，其中 SwiftData 属性读了 12 万次；⌘K 每次 body 做两遍 filter + dedupe + group。
- 根因：「每行显示什么」在 body 里现算；`@Model` 的计算属性里可能藏着 `JSONDecoder`。
- 解法：派生数据每次 body 只算一遍（或做记忆化），行只接收算好的值。
- 出处：uTable `524c276`，guide §T3-6；uTerm `67c2e5c3`（⌘K 2202 项 ↑↓ 10.7 → 2.4ms）、`41e30c18`，findings「通用读法」3/4。

**A4 行直接读 `@Model` / `@Observable`，iCloud 合并时整列表一起重算**
- 现象：iCloud 合并数据时，可见的每一行反复重算。
- 根因：SwiftData 合并时对每条记录都发变更，读过任何字段的行都会失效。
- 解法：建行时把要画的字段抄进一个值类型（`ServerRowInfo`），行按值判等并加 `.equatable()`。
- 出处：uTerm `876096e8` `cc43382f`。

**A5 交给 `NSViewRepresentable` 的大数组要装进引用类型**
- 现象：5000 行时 SwiftUI 每次更新光比较字段就要十几 ms。
- 根因：SwiftUI 用反射逐字段比较 representable 的值。
- 解法：装进 `final class`，SwiftUI 只比一个指针，真正的判断交给 Coordinator；`reloadData` 只在行 id 序列变了时调用，hover / 选中只重配可见行。
- 出处：guide §T2-1、§T2-4；HANDOFF-sidebar 9.6.2。

**A6 改了布局之后，自绘行高要重新校准**
- 现象：`noteHeightOfRows` 改不动已经建出来的行视图，分隔线错位；删掉悬停中的最后一行时 `view(atColumn:row:)` 抛异常，直接闪退。
- 解法：宽度变化时 `reloadData` 并接回选中行；按行号取视图一律先做越界检查。
- 出处：guide §T2-5；uTable `f219569`。

### B. AppKit 自绘大视图

**B1 字体会返回 nil**：`NSFont.monospacedSystemFont` 标了 nonnull，但满载时真的会回 nil，放进 attributes 就崩。统一走 `DrawFont`：失败退到 systemFont，结果存成 `static let`。出处：uTable `uTable/UI/Common/DrawFont.swift:3-16`，guide §T2-3。

**B2 自绘只有在图层缓存住时才划算**：设 `wantsLayer` + `.onSetNeedsDisplay`，内容 / 尺寸 / 外观 / hover 都没变就不置脏；整行失效要收窄到可见竖带。出处：guide §T1-1/3、§T2-7；uTable `4737d8a` `fdd2c9b`。

**B3 整表只用一个 tracking area，挂上窗口时主动装**：macOS 27.2 上 AppKit 迟迟不调 `updateTrackingAreas`（窗口可见且激活，1.5 秒内 0 次），只靠这个回调就没有悬停。出处：uTable `d42ae68`；guide §T2-6。

**B4 行视图的通知观察者要注销**：行视图不断被回收，订阅要上提到 Coordinator，并用闸门钉住「行侧观察者数恒为 0」。出处：guide §T2-8。

**B5 系统偏好会悄悄把滚动条改成传统样式**：接着普通鼠标时 AppKit 会往每个 `NSScrollView` 回写 `.legacy`。列宽取 `contentSize.width` 的表因此被扣掉 17pt，右对齐的内容压到滚动条下面。uTable 的做法是启动前往参数域写 `AppleShowScrollBars = WhenScrolling`，并在自绘表上覆写 `scrollerStyle`（getter 恒为 overlay，setter 也拦住）。出处：uTable `27d0254` `ad2d0db`。

### C. 颜色、强调色与 body 重算

**C1 `Color ==` 比的是实例身份**：每次现建的动态颜色永远不等于上一帧那个，SwiftUI「值没变就跳过子树」的快路径就失效了，body 每帧重跑。固定配色提成 `static let`；强调色按色预建 `AccentPalette` 并缓存实例。出处：uAppKit `08e117a`，`UDColor.swift:58-62, 143-200`。

**C2 AppKit 视图缓存的 `NSColor` 也要跟着强调色变**：观察 `AccentState`，强调色变了就让缓存失效并重画可见行。uTable 网格也踩过「强调色两处不一致、不重画」。出处：uTable `5fdcc9a` `8eff1e1`；uGit `827b499714` 已照做。

**C3 选中态不要把语义色染成 accent**：类型色、组色、状态点在选中时保留原色，只有文字或底色用强调色。出处：uAppKit `ec58ae2`；uTable `39418c2`；uTerm `e6b90222`。

### D. 动画与空载 CPU

**D1 `.repeatForever` 会让整窗每帧重绘**：uTerm 空载 31.9% CPU、WindowServer 61%，元凶是欢迎页一个 9pt 的呼吸点，而且当时窗口根本不在可见 Space 上。常驻动画改用 Core Animation（`UDMotion` / `UDBreathingDot`），配 Reduce Motion 守卫；再加全仓源码闸门，并断言闸门真的扫到了文件（第一版路径少退一层，一个文件没读也假绿）。出处：uTerm `a72371e4` `4cb4dba5`；uTable `9420615` `118723d`。

**D2 动画参数没变就别重启**：`updateNSView` 每次都重放动画，看起来像卡顿；`UDMotion` 用 `Equatable` 判断。出处：`UDMotion.swift:59-60`。

### E. 悬停、tooltip 与点击手势

**E1 滚动期间不要算 hover**：光标停着、内容在指针底下滚过去，每一行都是一次真的 enter / exit，「悬停才建的控件」会被反复拆建。修后光标压在列表上滚，帧 p50 17.3 → 3.0ms。解法是 `ScrollHoverGate` + `.hoverGated`（静默 150ms 后补发最后一次真值）。出处：uTable `9482ba3`；uTerm `18d48893`；`UAppKitBridge/ScrollHoverGate.swift`。

**E2 整表用一个悬停跟踪层**（`RowHoverTracker`），不给每行挂 `onHover`。省下的是 SwiftUI 每次布局要解的悬停区域数（N → 0）。出处：uTable `6196b34`；uTerm `cb899345`；`UAppKitBridge/RowHoverTracker.swift`。

**E3 `.help` 要走悬停门控**：`NSToolTipManager` 每个滚动 tick 都全量重算全窗 tooltip 区域。「每行数个 × 上千行」时必须门控；每行一个、几万行时测出来在噪声里。tooltip 要跟随指针、用浮层实底样式。出处：uTable `524c276` `8d6ba2d` `bceab1e` `0ba1c55`；uTerm findings 一·3。

**E4 单击加双击写在同一条手势链上，单击要等半秒**：`.onTapGesture(count: 2)` 叠 `.onTapGesture` 会让 SwiftUI 等满双击间隔才发单击（实测 395~630ms）。改成在容器层用 `NSEvent.clickCount` 旁观（`ClickSelectActivate`），第一下立即选中，第二下打开；并加手势链 lint。出处：uTerm `4dc1bbda` `66ab4ea6` `3138ce9a`。

**E5 点击被 AppKit 子视图截走**：SwiftUI 在 macOS 上不装手势识别器，命中测试一落到自绘 NSView，外层 `onTapGesture` 永不触发，于是焦点窗格没跟着变，⌘W 关错终端。改用 `onPointerDown`（NSEvent 旁观，不消费事件）。出处：uTerm `0a6f5a38` `85705db1`。

**E6 拖拽要有位移死区**：`.onDrag` 没有死区，点一下就闪出预览。uAppKit 加了 5pt 死区（`.dragSource`）；欢迎页卡片改成「80ms 按住 + ≥3pt 位移」两个条件同时满足才提起。出处：uTerm `7bddb1e5`；uTable `36f5195` `ab90576`。

### F. 窗口与标题栏

**F1 跨屏拖窗口时窗口和光标错位**：要做两处修正。一是启动前把 `NSScreenLayoutAdjustOnWindowMove` 注册为 false；二是把系统标题栏带从拖动区摘掉（`TitlebarDragRegion`，私有值 0x100）。原生标签栏可见时不摘。出处：uTable `bc3d734` `a49d28c`；uAppKit `0142cf6`。uGit 已接入。

**F2 不要开 `isMovableByWindowBackground`**：它在 macOS 26 上是兜底手势，会和列表拖选、分栏拖拽抢事件。出处：uGit `WindowChromeConfigurator.swift` 注释（来自 uTable / uTerm）。

**F3 双击标题栏缩放要覆盖标题文字**：标题文字和胶囊会被判为可命中，双击就失效。纯展示内容一律 `.allowsHitTesting(false)`，同时删掉因此失效的 `.help`。出处：uTerm `0d2958d5`。

**F4 自绘标题随窗口前后台变色**：key / main 窗口用主文字色，inactive 时变灰，不用强调色。出处：uTerm `a90728cf`。

**F5 原生标签栏出现时别换视图身份**：在 `@ViewBuilder` 两个分支之间切换，会把整棵 shell 拆掉重建（⌘N 473 → 214ms）。改成同一个 modifier，用空值表达「不生效」。uGit 的 `TitlebarDragRegion` 也是这么写的。出处：uTable `11aecbd` `0674708` `02863e5`。

**F6 SwiftUI 窗口位置的 autosave 键越积越多**：autosave 名里嵌着类型描述符的内存地址，每次启动都可能变，旧键永远不删。偏好域积到 2300 条后，首次击键卡 250ms。解法是首个窗口挂上 2s 后，用 `CFPreferencesSetMultiple` 一次批量删掉（逐个删是 O(n²)，2300 条要 155s）。出处：uTable `e2a66a9`。

**F7 窗口放大不要用同步动画**：`setFrame(display:animate: true)` 会阻塞主线程 168~312ms。改用 `NSAnimationContext` + animator，并兜底处理 App 不在前台时动画不播的情况。出处：uTable `b24d007`。

**F8 被盖住的 AppKit 视图会漏光标矩形**：后台屏用 `opacity(0)` 保活时，光标矩形和 tracking area 仍然生效（设置页上出现 I 形光标）。用 `appKitScreenHidden` 环境值把原生视图设为 hidden。出处：uTable `4673741`。

**F9 布局反馈环会卡死主线程**：在自己身上量 safeAreaInsets 再扣回，每轮误差只减半，窗口一改尺寸又从头来。改成从窗口读终值（frame − contentLayoutRect）。出处：uTerm `75b35203`、`1a0bd63d`。

### G. 键盘、焦点与命令面板

**G1 切标签 / 切页后键盘焦点要跟过去**：成为活动面板时取焦点；后台组挂载时不取；晚到的连接完成时不打断正在输入的框。出处：uTerm `09e4fb40`。

**G2 窗口成为 key 时，别让唯一的文本框自动拿焦点**：用 `disablesInitialAutoFocus()`，搜索框只在用户点按时才聚焦。出处：uTerm `48594223`；欢迎页 / Tweaks 也用了。

**G3 输入框要点两次才聚焦**：焦点退出监听要推迟到事件派发之后再判断，整个框都可点。用 `UDInputFocusDismissal` 实现点外面就退出编辑。出处：uAppKit `7c4232d`。

**G4 命令面板的三个坑**：
- 回车执行的永远是第一项：TextField 回车时先把同一字符串写回绑定，选中项被重置。同值写入要做成 no-op。出处：uTerm `0e04f8c1`。
- 鼠标悬停只高亮、不触发 `scrollTo`；只有键盘 ↑↓ 才滚，否则会和用户滚动方向打架。出处：uTable `83f8512`。
- 候选只派生一次。出处：uTerm `67c2e5c3`。

**G5 有焦点的自绘视图别吞菜单快捷键**：⌘ 组合先交给主菜单，菜单不要再还给视图。出处：uTerm `cd19f4ed`。

**G6 选中、聚焦用底色表达，不画焦点框**：去掉活动组的蓝框、搜索框的聚焦描边。出处：uTerm `952bc85a` `bc8fc336`；uTable `2fb679d`。

### H. 浮层、下拉、模态

**H1 下拉用独立子 `NSPanel`**：`.zIndex` 管不了父卡片的 `clipShape`，in-hierarchy overlay 会被裁掉或盖住。浮层统一走 `.anchoredPanel`。出处：uTable `9f6b44d`。

**H2 下拉要限高内滚、贴边推回、空间不够时向上展开**：数据驱动的下拉一长就伸出屏幕、底部点不到。出处：uTable `8806684`；uAppKit `8d36412` `3364bb5`。

**H3 关闭浮层后 0.25s 去抖**：避免「点触发器把它关掉的那一下」又立刻重开。出处：`UDDropdown.swift`。

**H4 自绘模态不描边，靠四周均匀投影**：窗口再矮也给卡片留边距，内容放进 ScrollView 才能缩。出处：uAppKit `6ee8384`，`UDModal.swift:3-56`。

**H5 提示条放在窗格顶部状态条里**：别盖住内容，也别压在标签条上。出处：uTerm `6bacac72` `193aefce`。

### I. 分栏与拖拽调宽

**I1 栏宽可拖动并持久化**：手柄的 DragGesture 必须用 `.global` 坐标系。手柄本身就在它调整的 HStack 里，用 local 时 translation 每帧读回约 0，三块面板一起闪。拖动中走本地 `@State`，`onEnded` 才写一次 `@AppStorage`。悬停 / 拖动时线加粗到 3px accent（只画在 overlay 里，布局仍按 1px）。出处：uTable `6834bec` `f9dd039`；uAppKit `a223bff`。

**I2 窄窗口时工具栏、页脚别把面板顶宽**：中央上下分栏按 pt 设最小高度，空态可以被压扁。出处：uTable `dbe5c01`；uTerm `5b226ce5` `f8b02e3f`。

### J. 加载态、空状态、错误与文案

**J1 「还没到」和「真的没有」要分开**：结构还在路上时侧栏画「无对象」，是在撒谎。按粒度记加载中，空列表加加载中时显示转圈和「正在载入…」；刷新图标转，但不禁用。出处：uTable `5697997`。

**J2 出错时别挂着上一次的结果**：执行失败要同时清掉 lastResult，结果条明确写「执行中 / 成功 / 失败 + 时间」。出处：uTable `ca77635`。

**J3 错误文案要可行动，还要保留原始码**：44 个错误码补了「原因 + 下一步」；需要对日志的场景（导出失败）补回原始码；不把 `String(describing:)` 的枚举原样、不透明 id 当文案。出处：uTable `d687a74` `6c90553` `855d6ef` `a95efce`。

**J4 只在能做点什么时才给按钮**：辅助程序正常时不显示「检查」，连不上时才给「重试」；不能用的操作置灰；副标题里不塞整段错误。出处：uTerm `e4361d0a` `df0b893d` `cac38cc8`。

**J5 回复截断、空响应、命令卡死都要如实报出来，停止按钮不能残留**。出处：uTerm `e6a8c639`。

### K. 长任务、主线程与取消

**K1 默认 MainActor 加上 NonisolatedNonsendingByDefault 之后，`nonisolated async` 会在调用方的 actor 上执行**：数据库握手和解码全在主线程。重活标 `@concurrent`；`NSSavePanel` 提到 await 之前，先问路径再干活。出处：uTable `7eaa7d1`。

**K2 系统查询会同步阻塞**：`ProcessInfo.hostName`、`Host.current()` 走 DNS，会卡主线程，iOS 首启甚至被看门狗杀掉；TCC 授权查询同步等 tccd 要 15–38ms。这类调用全部移出主线程，或换成不走网络的 API。出处：uTerm `7afc125f` `133405b2`。

**K3 取消要能真的传到底层**：驱动不认 Task 取消，就另开连接 KILL；宽限期过后关掉连接；COMMIT 之前查一次取消。出处：uTable `49c271c`。

**K4 取消之后如实告知**：已经提交的部分要写进审计，界面显示「已取消，其中 N 张表已完成（无法回滚）」。出处：uTable `c9f7f85`。

**K5 推流合并**：高频事件按 100ms 合并后再上屏，与源头速率解耦；进度源头钉在 4Hz，不再叠第二层节流。出处：uTable `524c276`（`StreamEventCoalescer`）；uTerm findings 二·14。

### L. 数据安全感

**L1 截断只能截展示，不能截数据**：编辑态只渲染前 1000 行时一按保存，剩下 19000 个字段就丢了。出处：guide §T3-7。

**L2 退出前最后一刻的改动也要写出**：攒批 300ms 的写入，在 ⌘Q 时要同步 flush（`applicationWillTerminate` 里先写）。出处：uTerm `5ae446d4`。

**L3 恢复时剪掉死引用，并且快照要先于释放冻结**：两个 `onDisappear` 的先后不保证，先 dispose 会存进空布局。出处：uTerm `0be27d7e`。

**L4 删除当前登录用户、拿自己跟自己比对这类自伤操作，直接拦下**。出处：uTable `047a479` `e5e2612`。

### M. 启动、恢复、多窗口与 Dock

**M1 窗口位置要随会话恢复**：SwiftUI 每个 WindowGroup 只自动存一份。超出屏幕的推回可见区；那块显示器没了就居中到主屏；多个窗口按上次的前后顺序叠放。出处：uTerm `88055a31` `9bbaca26`。

**M2 系统恢复的空值窗口**：第一次 `.task` 时值是 nil，值晚到时 `.task` 不会重跑，于是每崩溃一次多一个空窗口。出处：uTerm `376e56dc`。

**M3 从 Dock 叫回时**：用 `NSApp.orderedWindows`（`NSApp.windows` 不保证顺序），并处理 `applicationShouldHandleReopen` 的返回值。已收进 `UControlKit/Background/BackgroundWindowController`。出处：uTerm `a22e1244` `39735258` `9dc8a304`。

### N. 偏好、测试隔离与 iCloud

**N1 测试宿主和默认值不能盖掉用户设置**：测试宿主不启动偏好同步；默认值只落本机、不带时间戳。出处：uTerm `00ff31a6` `77cd3778` `b34b9242`。

**N2 键名统一收在一张表里，已有键的值永远不改**：改了就丢用户设置、断 iCloud 同步。用 `DefaultsKeyTests` 钉值，用 lint 拦生产代码里裸写的 `forKey: "…"`。出处：uTerm CLAUDE.md「偏好键名」。

**N3 测试用的内存库要关掉 CloudKit 镜像**：不关的话用例会挂约 100 秒，假数据还会灌进生产库。出处：uTerm `4b399047`；findings P2。

### O. 本地化与格式

**O1 String Catalog 的抽取不能靠 xcodebuild**：xcodebuild 不会合并 `.stringsdata`，`xcstringstool sync` 会删光空壳键。uTerm 自写了 `scripts/sync-strings.swift`，`make check-strings` 在发版前自检。出处：uTerm CLAUDE.md「文案目录」。

**O2 数字和时间统一走 UFormat**：字节按 1024 进制；端口不显示千分位；时间线固定 24 小时制。出处：uTerm `f06ea3e2`；uTable `23c8904` `3e177c1`。

### P. 可访问性与进程内自动化

**P1 `.isButton` 只是长得像按钮**：`onTapGesture` 不会挂 AXPress，要补 `.accessibilityAction`，并且必须配 `accessibilityElement(children: .combine)` 才按得动。出处：uTerm `646cdc04`；uTable `8d6ba2d`。

**P2 行为闸门走 `accessibilityPerformPress`**：合成的 `NSEvent` 驱动不了 SwiftUI 手势，连 `Button` 也点不动；`UDToggle` 返回 true 却不触发。AppKit 自绘表反过来可以钉住整条真实事件链。出处：guide §四；uTerm findings 三·16/17。

### Q. 后台模式、CLI 与 agent 接入（M5 用）

**Q1 只有装在「应用程序」文件夹里的那一份才对齐技能链接、注册服务**：worktree 的 Debug 构建会把技能链接抢走。出处：uTerm `0e983ada`。

**Q2 Debug 和 Release 用不同的 socket**；用户名过长时 socket 改放 Data/tmp，启动失败在设置页显示原因。出处：uTable `60b1970` `1567b05`；uTerm `91717da3`。

**Q3 技能文档要告诉 agent：App 没开时客户端会自己按需启动**，别让 agent 停手；失败时附上原因。出处：uTable `fa13a72`；uTerm `7433734a`。

**Q4 需要人交互的事交给 App 窗口**：后台交互会话（输密码）被撤回，改成开窗口让人在 App 里操作，agent 只等结果。出处：uTerm `54ed0ef5`。

**Q5 agent 消息流贴底要听布局、不听模型**：常驻锚点；区分「内容长高」和「用户上翻」；队列条带出现时补一次滚动。出处：uTable `f412d8c`；uTerm `d9f0a6c3`。已收进 `UDAgentTranscript` / `UDAgentPanel`。

### R. 量法与守卫（让结论站得住）

- 四把尺：心跳拍数、单帧 p50/p95/超预算比例、hitTest p50、主线程 busy；再加挂载 ms、NSView 计数。闸门写相对差和结构判据，不写死毫秒。出处：guide §二/§四。
- `ProbeWindow` 三档：`.offScreen` 给结构 / 像素判据，`.transparentOnScreen` 给计时判据（可加 `cursorAt:` 合成光标，把「光标压在列表上」这笔账量进来），`.visibleOnScreen` 只给 tooltip 和真光标。出处：uTable `bba891b` `9482ba3`；uTerm findings P12。
- 探针纪律：`@State` 配换 `rootView` 驱动不了 body；数据源不变 SwiftUI 就什么都不做；`scrollTo` 传 Optional 会静默不滚；要先自证「真的画出了行」。出处：uTerm findings P1–P12。
- 源码 lint：禁 `repeatForever(`，禁单击和双击写在同一条手势链上，禁裸写偏好键，禁写死强调色。每条都要断言扫到的文件数大于下限。出处：uTerm `4cb4dba5` `66ab4ea6`。

---

## 2. uGit 对照表

图例：「已做」「部分」（做了一部分）「违反」（违反或有缺陷）「未涉及」。优先级 P0 / P1 / P2，工作量 小 / 中 / 大，里程碑：现在顺手修 / M4 / M5 / M6 / M7。
uGit 路径都相对 `uGit-native/`。

### 2.1 已经做对的（保持，最好写进约定）

| 经验 | uGit 证据 |
|---|---|
| F1 跨屏拖窗两处修正 | `uGit/App/UGitApp.swift:17`（`disableScreenLayoutAdjustment`）、`:99`（`TitlebarDragRegion`）；`uGitTests/WindowDragRegionTests.swift`；`SourceGuardTests` 钉住「init 第一条语句」 |
| F2 不开整窗背景拖拽 | `uGit/UI/Shell/WindowChromeConfigurator.swift` |
| C1/C2 不在 body 里现建动态颜色、AppKit 视图跟随强调色 | CLAUDE.md「UDesignKit」条；`uGit/UI/Accent/AccentNSPalette.swift`；`uGitTests/SourceGuardTests.swift`（动态颜色只能建在 `static let`、禁写死系统色、禁 `AccentColor.<case>`，带「守卫读得到源码」自证） |
| P2 进程内 AX 驱动、R 探针窗口 | `uGitTests/Support/UIProbe.swift`（照 uTable `ProbeWindow` 的两档 + 挡真鼠标）、`uGitTests/UI/*`；`RepositoryLibraryRow` 已补整行按钮语义 + 默认动作 + 三个具名动作（`uGit/UI/Library/RepositoryLibraryList.swift:89-97`） |
| D1 不用 `repeatForever` | 全仓 0 处；CLAUDE.md:83 |
| K1 重活离开主线程 | `DiffLoader.load` `@concurrent`（`uGit/Core/Diff/DiffLoader.swift:30`）、`HistoryModel.swift:110`、`RepositoryModel.swift:192-216`、`WorkspaceScanner.swift:28`；GitKit 包没开 NonisolatedNonsending，`GitClient` 的 async 方法本来就跑在全局执行器上 |
| B2 diff 自绘只画脏区、CTLine 按行缓存 | `uGit/UI/Diff/DiffDocumentView.swift:6-13, 164-178` |
| A5 / E2 的一半：提交表是 NSTableView，整表一个跟踪区，滚动时清掉 hover | `uGit/UI/History/CommitTableView.swift:263-288` |
| J2 刷新时保留旧 diff，不闪 | `uGit/Core/Repository/ChangesModel.swift`（`update` 注释） |
| J3 错误按原因分类，并保留 git 原始输出 | `uGit/Core/Repository/RepositoryModel+Operations.swift:56-64`、`GitErrorPresentation.swift` |
| H1/H4 下拉和模态用 UD 组件 | `UDDropdown` / `UDConfirmModal` / `UDModal`，全仓没有 `.popover` / `Menu(` |
| K2 不在主线程上做 DNS | 全仓没有 `hostName` / `Host.current` |
| N1 测试隔离 | 测试宿主用内存 SwiftData 和内存凭据库（`UGitApp.swift:51-65`），各测试用私有 `UserDefaults(suiteName:)` |
| 危险操作二次确认，文案写清后果 | 强推 `RepositoryModel+Sync.swift:135-138`（`--force-with-lease` 说明到位）、丢弃 / 中止 / 删储藏 `RepositoryModel+Operations.swift:185,212-227,504,554` |
| 单击即响应：列表里没有双击手势链 | 全仓 `count: 2` 只在标题栏空白处（`TitleBar.swift:46`） |

### 2.2 需要改的

| # | 经验 | uGit 现状（证据） | 建议改法 | 优先级 | 工作量 | 里程碑 |
|---|---|---|---|---|---|---|
| U1 | L2 不丢输入 | 违反：提交说明草稿 `CommitDraft` 挂在 `RepositoryModel.changes` 上（`uGit/Core/Repository/ChangesModel.swift:76, 204-226`）。`WindowModel.open(path:)` 每次新建 `RepositoryModel`（`uGit/Core/Window/WindowModel.swift` 的 `open(path:)`），**切仓库、关窗、⌘Q 都会丢掉写了一半的标题、正文和共同作者**；`reset()` 也会清草稿（`ChangesModel.swift:189-195`） | 按仓库路径存草稿（窗口级 `[path: CommitDraft]`，再持久化到 `UserDefaults` 或 SwiftData，攒 300ms 写入）；`applicationWillTerminate` 和关窗时同步 flush（照 uTerm `5ae446d4`）；提交成功后才清 | **P0** | 小 | 现在顺手修；✅ 已完成 `e80cec7558`（`CommitDraftStore`，`CommitDraftStoreTests`） |
| U2 | G1 / A2 键盘导航 | 违反：更改列表 ↑↓ 只改 `selectedID`（`uGit/UI/Changes/ChangesView.swift:93-104`），**没有 `ScrollViewReader`，选中项移出可视区后不跟着滚**（全仓只有 `RepositorySwitcher` 用了 `scrollTo`） | 包一层 `ScrollViewReader`，**只在键盘移动时** `proxy.scrollTo(id)`（不包 `withAnimation`，满足 A2 第一条判据；鼠标点选不滚） | **P0** | 小 | 现在顺手修；✅ 已完成 `25c45b4562`（`keyboardScrollTarget`，`ChangesUITests.keyboardScrollFollows`） |
| U3 | G4 悬停不触发滚动 | 违反：⌘K 切换器 `.onHover { if $0 { highlighted = index } }` 加上 `.onChange(of: highlighted) { proxy.scrollTo }`（`uGit/UI/Shell/RepositorySwitcher.swift:44-54`）。滚轮滚动时，指针下的行变了就会触发 `scrollTo`，在边缘处会和用户方向打架，正是 uTable `83f8512` 修掉的形态 | 拆成两个状态：悬停只高亮；`onMove`（键盘）才 `scrollTo`。可以加一个 `scrollIntent` 标记 | P1 | 小 | 现在顺手修；✅ 已完成 `c8d2b09780`（`SwitcherHighlight`，`ShellBehaviorTests` + `SwitcherUITests`） |
| U4 | B3 跟踪区要主动安装 | 违反：`CommitTable` 只在 `updateTrackingAreas` 里装跟踪区（`uGit/UI/History/CommitTableView.swift:263-269`），`viewDidMoveToWindow`（`:249-253`）只挂强调色观察。uTable 在 macOS 27.2 上实测这个回调 1.5 秒内 0 次，于是**提交行悬停底色和 CI 图标悬停浮层可能整个不工作**（本机正是 27.2，需要实测确认） | `viewDidMoveToWindow` 里有窗口时主动调一次 `updateTrackingAreas()`；加一条「跟踪区数量 == 1」的单测（照 uTable `RowHoverTrackerTests`） | P1 | 小 | 现在顺手修；✅ 已完成 `1c37121c37`（`viewDidMoveToWindow` 主动装，`HistoryTableUITests` 钉 1 个） |
| U5 | A5 / A3 representable 更新成本 | 违反：`CommitTableView` 直接拿 `commits: [GitCommit]` 值字段（`CommitTableView.swift:12`）；`apply` 在数量不变时每次都 `commits.map(\.sha) != old.map(\.sha)`（`:98`），`syncSelection` 每次 `firstIndex` 线性扫（`:186`）。CI 图标悬停（写 `@State anchor/panelSHA`）、头像 / CI 到达（`decorationsVersion`）、选中变化都会触发 `updateNSView`。翻到 4 万条以后，每次都是 2×40k 的数组分配加一次线性扫 | 把提交数组装进 `final class` 盒子（或只传 `generation` + 引用）；比较改成 `generation` + 数量 + 末尾 sha（翻页时已经这样判断）；sha → 行号建字典，或只在 `selectedSHA` 变化时才同步选中。加一条 4 万行 + 每秒 20 次装饰更新的探针 | P1 | 小 | 现在顺手修；✅ 已完成 `1c37121c37`（`CommitList` 盒子 + sha 索引，`CommitTableCostTests`） |
| U6 | 状态保活 / F8 | 违反：切功能页用 `switch window.section`（`uGit/UI/Shell/MainWindowView.swift:44-50`），每次都把 `HistoryView` 整个拆掉重建：NSTableView 重建、滚动回到顶部；`syncSelection` 只 `selectRowIndexes`、不 `scrollRowToVisible`（`CommitTableView.swift:184-198`），**切回历史页时选中的提交可能在屏外**。更改页的滚动位置同样会丢 | 先做小改：第一次 `apply` 时对选中行 `scrollRowToVisible`，并按仓库记住 `documentVisibleRect.origin`。再考虑做法二：各页保活（opacity 0 加 `allowsHitTesting(false)`），这时必须照 uTable `4673741` 把 AppKit 视图设为 hidden，否则光标矩形会漏到上层（diff 区的 I 形光标） | P1 | 小（先做小改）/ 中（保活） | 小改现在做，保活放 M4（Graph 也要）；✅ 小改已完成 `1c37121c37`（新建表格时 `scrollRowToVisible`，未做按仓库记滚动位置）；保活仍归 M4 |
| U7 | A1 / E1 / E2 / E3 更改列表行太重 | 违反：`ChangeRow`（`uGit/UI/Changes/ChangesView.swift:191-245`）每行有：`UDTriCheckbox` 默认 `.button`（真 `Button`，`:207`）、`FileStatusBadge` 自带 `.onHover` 和 `.help`（`FileStatusBadge.swift:93-94`）、常驻的 `UDDropdown`（每行一个 `AnchoredPanelPresenter` 平台视图，`:232-236`）、`.help` ×2~3（`:211, 244`）、行级 `.onHover`（`:243`）、悬停才建的丢弃按钮（`:225-230`）。这正是 guide「每行 4~5 个交互元件」的形态。没有 `ScrollHoverGate` / `RowHoverTracker`，所以光标压在列表上滚时，悬停才建的控件会被反复拆建。M1 记的缺口「2 千文件规模未实测」还没补 | ① 勾选框改 `interaction: .dense`；② `UDDropdown` 只在悬停或选中的那一行挂（或者干脆改成 `.contextMenu` 右键，同时补上 U9）；③ 行内 `.help` 改成悬停门控，`FileStatusBadge` 在行里不再单独 `onHover`；④ 容器挂 `.scrollHoverGate()`，行改 `.hoverGated`；⑤ 先照 uTable 补一个 2000 / 20000 文件档的 `ChangesListCostTests`（挂载 / hitTest / NSView / 光标压在列表内滚动）再动手，按 A/B/C 判定 | P1 | 中 | 现在先补探针，改法放 M4 前；✅ 探针已完成 `6c1e76c0e0`（`ChangesListCostTests` 2000 / 20000 档，当前两档滚动比约 1.0）；行减负仍归 M4 |
| U8 | P1 / P2 AX 默认动作 | 部分：仓库行已在 `002faa4e31` 补好（`RepositoryLibraryList.swift:89-97`）；违反：还剩两处 `onTapGesture` 行没有 AX 默认动作：`ChangeRow`（`ChangesView.swift:242`）、⌘K `SwitcherRow`（`RepositorySwitcher.swift:44`）。VoiceOver 按不动，进程内界面测试也点不动（`UIProbe.swift` 顶部的驱动表写明了这一点） | 照仓库行的写法补 `.accessibilityElement(children: .combine)` + `.accessibilityAddTraits(.isButton)` + `.accessibilityAction { … }`，悬停才出现的操作补成具名动作（`accessibilityAction(named:)`）。加 `TapGestureRowAccessibilityTests`（照 uTerm `646cdc04`） | P1 | 小 | 现在顺手修（和 autotest 一起）；✅ 已完成 `25c45b4562`（`ChangeRow`）/ `c8d2b09780`（⌘K `SwitcherRow`） |
| U9 | 右键与键盘可达 | 违反：更改文件行、仓库行、提交行都没有右键菜单（全仓只有 `BranchesView.swift:63` 有 `.contextMenu`，diff 有 `menu(for:)`）；仓库行的操作只在悬停时出现；提交行不能「复制 SHA」 | 文件行、仓库行用 `.contextMenu` 复用现有 `menuItems`（分支页已经这么做，原生右键不违反「不用 SwiftUI `Menu`」）；`CommitTable` 覆写 `menu(for:)`，先给「复制 SHA / 复制标题」，M6 再补 checkout / revert / tag | P1 | 小 | 文件行和仓库行现在做；提交行完整菜单放 M6；✅ 文件行 / 仓库行右键 `25c45b4562`；提交行先给「复制 SHA / 复制标题」`1c37121c37`，其余归 M6 |
| U10 | L 数据安全感：丢弃可恢复 | 违反：丢弃已跟踪文件的改动不可恢复，文案直说「无法撤销」（`uGit/Core/Repository/RepositoryModel+Operations.swift:212-244`）；按行丢弃同样（`:185-186`）。GitHub Desktop 会先把被丢弃的内容备份到废纸篓 | 丢弃前把工作区文件复制一份到废纸篓（Desktop 的做法），或者先 `git stash create` 留一个对象再丢弃，状态栏给「已丢弃 · 撤销」入口（10 秒内可以 `stash apply <sha>`）；文案改成「可在废纸篓找回」 | P1 | 中 | M4（或 M6 做撤销体系时） |
| U11 | L2 退出时有操作在跑 | 违反：`UGitAppDelegate` 只有 `applicationWillTerminate` 关 askpass（`uGit/App/URLEventRouter.swift:14-20`），没有 `applicationShouldTerminate`。push / pull / rebase / commit hook 正在跑时 ⌘Q 不提示，进程组被直接带走，可能留下 `index.lock` 或做了一半的操作 | `applicationShouldTerminate`：任一窗口 `activity != nil` 时弹 `UDConfirmModal`（「推送仍在进行，退出会中断它」），确认后取消再退出；配合 U1 一起 flush 草稿 | P1 | 小 | 现在顺手修；✅ 已完成 `e80cec7558`（`QuitGuard`，`QuitGuardTests`） |
| U12 | 不误触提交 | 违反：提交标题框 `.onSubmit { commit() }`（`ChangesView.swift:345`）：在标题里按回车就提交。中文输入法上屏、想换行写正文的时候容易误触；⌘↩ 已经单独绑了提交（`:371`） | 标题框回车改成把焦点移到正文（Desktop / Fork 的习惯），提交只走 ⌘↩ 和按钮 | P1 | 小 | 现在顺手修；✅ 已完成 `25c45b4562`（`ChangesUITests.returnInSummaryMovesToBody`） |
| U13 | G1 切页后焦点 | 违反：更改列表的 `@FocusState` 只在点行时置 true（`ChangesView.swift:79-82`）；⌘1/⌘2 切页后焦点不在列表上，↑↓ / 空格没反应。历史页的 NSTableView 也不主动成为 first responder | 页面出现时把焦点给主列表（SwiftUI 用 `.defaultFocus` 或 onAppear 置 FocusState；历史页 `window.makeFirstResponder(table)`）；有文本框正在编辑时不抢 | P1 | 小 | 现在顺手修；✅ 已完成 `25c45b4562` / `1c37121c37`（历史表格有测试；更改列表 `@FocusState` 在非 key 测试窗口里不生效，需人工点验） |
| U14 | J1 「还没到」≠「真的没有」 | 违反：分支页 `repository.branches.isEmpty ? "还没有分支"`（`uGit/UI/Branches/BranchesView.swift:50`），储藏页 `stashes.isEmpty`（`uGit/UI/Stash/StashView.swift:53`），都没有「已加载」标志。首次刷新完成前（或直接带 `-UGitInitialSection branches` 启动）会闪一下假空态；读 refs 失败也会显示成空 | `RepositoryModel` 给 refs 加 `refsLoaded` / `refsError`；没加载完显示转圈，失败显示错误和「重试」（照历史页 `hasLoaded` 的写法，`uGit/UI/History/HistoryView.swift:46-50`） | P2 | 小 | 现在顺手修；✅ 已完成 `c8d2b09780`（`refsLoaded` / `refsError` + `RefsPlaceholder`） |
| U15 | I1 栏宽可调 | 违反：栏宽全部写死：更改 320（`ChangesView.swift:18`）、历史 340 + 300（`HistoryView.swift:14,17`）、分支 / 储藏 320。最小窗宽 900 时 diff 只剩约 200pt | 在 uAppKit 加可拖的 `UDPaneDivider`（照 uTable `WidthDragGrip`：`.global` 坐标、`onEnded` 才持久化、悬停加粗），各栏按页持久化 | P1 | 中 | M4（Graph / Worktree 页都要） |
| U16 | 多窗口恢复 | 违反：每个窗口在 `.task` 里都 `restoreLastRepository()`（`UGitApp.swift:100-118`，`WindowModel.swift:108`）：系统恢复两个窗口时**两个都打开「最近一次」的同一个仓库**，新 ⌘N 也一样；功能页、选中文件 / 提交都不恢复 | 窗口用 `@SceneStorage("repositoryPath")` / `("section")` 恢复各自的仓库和页；全新的 ⌘N 窗口打开欢迎页或直接弹 ⌘K；按仓库记住选中文件 / 提交（配合 U6） | P2 | 小 | 现在或 M4；✅ 已完成 `e80cec7558`（`@SceneStorage` + `WindowModel.Restoration`；按仓库记选中文件 / 提交未做） |
| U17 | F6 autosave 键越积越多 | 未涉及：用的是 SwiftUI `WindowGroup`（`UGitApp.swift:22`），会遇到同样的 `NSWindow Frame SwiftUI.…` 孤儿键累积（uTerm 很可能也一样） | 把 uTable 的 `WindowFrameAutosavePruner` 上收进 uAppKit（见 §4），三个 App 一起接 | P2 | 小 | M7 前 |
| U18 | B5 滚动条策略 | 未涉及：冲突：计划 §4.3-3 写「恢复系统默认行为」，但 `CommitTableView` 只在创建时设了一次 `.overlay`（`CommitTableView.swift:48`），系统偏好一变 AppKit 就会回写 `.legacy`；SwiftUI 部分走系统默认。各页在传统滚动条下的几何没有测过 | 先定方针：A 照 uTable 全应用钉成 overlay（启动前写 `AppleShowScrollBars = WhenScrolling` 参数域，不写用户偏好）；B 保留系统默认，那就要把 `.overlay` 那行删掉，并补一条「传统滚动条下列宽 / 右对齐内容不被压」的测试。**建议 A**，和兄弟 App 一致 | P2 | 小 | 现在定，M4 前落地；✅ 已完成 `1c37121c37`（方针 A：`OverlayScrollers` 参数域 + `OverlayScrollView`） |
| U19 | B1 字体 nil | 违反：`DiffPalette.font/gutterFont`（`uGit/UI/Diff/DiffPalette.swift:30-31`）、`CommitTableView` 的 `shaFont`（`:457`）直接 `NSFont.monospacedSystemFont` 存成 `static let`，没有兜底 | 改走 `DrawFont` 式的兜底（建议上收到 UDesignKit，见 §4） | P2 | 小 | 现在顺手修；✅ 已完成 `1c37121c37`（`DrawFont`，源码守卫拦直调；未上收 uAppKit） |
| U20 | F3 / F4 标题栏 | 违反：双击 `BranchLabel`（带 `.help("当前分支")`，`uGit/UI/Shell/TitleBar.swift:195`）不会缩放窗口，只有空白处才行（`:41-52`）；标题文字恒为 `UD.text`（`:63-65`），窗口退到后台也不变灰 | 纯展示内容 `.allowsHitTesting(false)`，删掉随之失效的 `.help`；加 `windowTitleForeground()`（建议上收） | P2 | 小 | 现在顺手修；✅ 已完成 `c8d2b09780`（`allowsHitTesting(false)` + `TitleBarStyle`；未上收 uAppKit） |
| U21 | C2 强调色一致 | 违反：`UDTriCheckbox` 的 `tint` 默认是 `UD.accentDefault`（固定蓝），uGit 没传（`ChangesView.swift:207`），切换强调色后勾选框还是蓝的；和 Q18「全部跟随」不一致 | 传 `tint: UD.accent`；把源码守卫扩到「UDTriCheckbox / UDCheckbox 没传 tint」，或者在 uAppKit 把默认值改成跟随 | P2 | 小 | 现在顺手修；✅ 已完成 `2b94f0d891`（全部传 `tint: UD.accent`，源码守卫） |
| U22 | J4 刷新指示别闪 | 违反：每次自动刷新（FSEvents 去抖 250ms）都在标题栏显示 `ProgressView`（`TitleBar.swift:23-25`），状态栏在「正在刷新… / 已刷新 HH:mm」之间来回切（`uGit/UI/Shell/WindowStatusBar.swift:46-51`）。构建或 `npm install` 期间会一直闪 | 后台刷新超过 ~400ms 才显示转圈，手动 ⌘R 立即显示；状态栏只在手动刷新或出错时更新文字 | P2 | 小 | 现在顺手修；✅ 已完成 `c8d2b09780`（`RefreshIndicator`） |
| U23 | J3 可行动文案 | 违反：部分分类缺下一步：「远端认证失败」「仓库被另一个 git 进程锁定（index.lock 已存在）」「不是 Git 仓库」（`uGit/Core/Environment/GitErrorPresentation.swift:30-38`）；状态栏的错误只显示一行，看不到详情（`WindowStatusBar.swift:46-47`） | 认证失败加「去设置 › 账号检查令牌」入口；`index.lock` 给「确认没有其他 git 在跑后删除锁文件」按钮（Desktop 有）；状态栏错误可点开详情 | P2 | 小 | M4 |
| U24 | 丢弃后的选中 | 违反：丢弃或暂存后，如果原文件从所有分区消失，选中就清空（`ChangesModel.update`）；连续处理多个文件时每次都要重新点 | 消失时选同分区的下一项（Desktop 的行为） | P2 | 小 | 现在顺手修；✅ 已完成 `25c45b4562`（`ChangesModel.neighbor`） |
| U25 | D / 动画范围 | 未涉及：根视图挂了 `.animation(.easeOut, value: isSwitcherPresented)`（`MainWindowView.swift:31`），切换器开关时整棵树里同帧发生的布局变化都会被带上动画 | 把动画收到 overlay 本身（`.transition` + 局部 `.animation`） | P2 | 小 | 现在顺手修；✅ 已完成 `c8d2b09780`（`modals.animation`，源码守卫） |
| U26 | O1 文案目录工具 | 违反：计划 D9 写了 `make check-strings`，Makefile 里还没有（`Makefile` 目标列表）；只有 `Localizable.xcstrings` | 把 uTerm 的 `scripts/sync-strings.swift`（含自测）上收到 uAppKit `Tools/`，uGit 接上 `sync-strings` / `check-strings`，放进发版前自检 | P1 | 小 | M4 前（发版前必须有） |
| U27 | N2 偏好键表 | 未涉及：键分散各处：`settingsTab`（`uGit/UI/Settings/SettingsRoot.swift:12`）、`BackgroundFetchSettings`、`CloneModel.parentDirectoryKey`、`CloneRemoteProtocol.defaultsKey` | 照 uTerm 建 `DefaultsKey` 表，加 `DefaultsKeyTests` 钉值、加 lint 拦裸写；现在键少，成本最低 | P2 | 小 | 现在顺手修；✅ 已完成 `2b94f0d891`（`DefaultsKey` + `DefaultsKeyTests` + 裸键守卫） |
| U28 | 设置页结构 | 未涉及：用 SwiftUI `TabView`（`SettingsRoot.swift:17-26`）加手搓分区，没用 `UDSettings*` 原语；M5 要嵌 `UControlSettingsSections`（uTerm 样式，Q8 已定三方统一） | M5 之前改成 `UDSettings*`（分组卡片、行、行内提示），页签结构照 uTerm（通用 / Git / 账号 / AI / 命令行与技能） | P2 | 中 | M5 |
| U29 | R 探针与 lint 基建 | 部分：已有 `UIProbe`（两档窗口、挡真鼠标）和 `DiffScrollCostTests`、`SourceGuardTests`（颜色 / 强调色 / init 顺序）。违反：缺：① `UIProbe` 没有 uTable / uTerm 的「合成光标钉在内容区」档（`.transparentOnScreen(cursorAt:)`），所以「光标压在列表上滚」这笔账（E1，曾是 17ms vs 3ms 的差别）量不到；② 列表类（更改、分支、提交表、⌘K）没有成本探针；③ 源码守卫还没覆盖 `repeatForever(`、单击加双击同链、`.popover` / `Menu(`、裸偏好键、`withAnimation { proxy.scrollTo }` | `UIProbe` 加 `cursorAt:` 档；补 `ChangesListCostTests` 等（挂载 / hitTest / NSView / 拍数）；`SourceGuardTests` 补上述规则 | P1 | 中 | M4 前 |
| U36 | R 闸门不写死毫秒 | 违反：`DiffScrollCostTests` 用绝对阈值（`uGitTests/DiffScrollCostTests.swift:16-17`：p50 8ms / p95 12ms）。uTable 实锤过「35.014 vs 35.0 判红一整轮」，机器忙时同一份代码能慢 2.7 倍；uTerm 也规定「判定只用结构判据与同轮相对比，绝对毫秒只打印」 | 改成结构判据（单帧画的行数与可见行数成比例、NSView 数不随行数涨）加同轮对照（10 万行 vs 1 千行的帧比 < 某倍数），绝对值只打印；或者至少在负载高时先等负载回落再复核（uTerm `make test-fast` 的串行复核） | P2 | 小 | 现在顺手修；✅ 已完成 `6c1e76c0e0`（单帧绘制行数 / 视图数 / 10 万 vs 1 万行同轮比值） |
| U30 | G2 初始焦点 | 未涉及：没验证：窗口成为 key 时，更改页的提交标题框（窗口里第一个文本框）是否被 AppKit 自动设为初始 first responder，导致 ↑↓ / 空格进了输入框 | 实测一次；如果会被抢，在根视图挂 `disablesInitialAutoFocus()`（建议上收） | P2 | 小 | 现在顺手修；✅ 已实测 `25c45b4562`：测试窗口里初始第一响应者不是文本框（`ChangesUITests.initialFocusIsNotTextField`），未加 `disablesInitialAutoFocus`；真实 key 窗口留人工点验 |
| U31 | K4 取消如实报告 | 未涉及：可取消的网络操作取消后只提示「已取消」（`RepositoryModel+Operations.swift:36-38`）；pull 取消时可能已经 fetch 完、停在合并中途 | 取消后按 `operationState` 和 ahead / behind 的变化给出实情（「已取消，远端对象已获取，未合并」）；刷新后横幅会显示进行中的状态 | P2 | 小 | M6 |
| U32 | E4 双击打开要保住单击即时 | 未涉及：目前没有「单击选中、双击打开」的列表；M4 / M6（分支双击检出、提交双击、Graph 行）很可能会加 | 加的时候用 `ClickSelectActivate` 的做法（`NSEvent.clickCount`），别写两个 `onTapGesture`；AppKit 表用 `doubleAction` | P1（预防） | 小 | M4 / M6 |
| U33 | A4 iCloud 合并重算 | 未涉及：M5 接入 `AgentProviders`（共享 iCloud 容器）后，provider 列表和会话列表会遇到 | 行抄值加 `.equatable()`；测试的内存库 `cloudKitDatabase: .none`；测试宿主不启动同步 | P1（预防） | 小 | M5 |
| U34 | Q1–Q5 后台与 CLI | 未涉及：M5 | 直接用 UControlKit（已经收进 reopen、技能对齐等）；照抄「只有装在 /Applications 的那一份才对齐链接」「Debug / Release 用不同 socket」「技能文档写明会按需启动」；不开沙盒时 socket 回退路径用 `CS_DARWIN_USER_TEMP_DIR`（计划 §6.3 已列） | P1 | 中 | M5 |
| U35 | G5 / 快捷键 | 未涉及：diff 视图没有键盘导航（↑↓ / 跳到下一个 hunk）、没有 ⌘F；`⌘P` 绑了推送（`UGitApp.swift:160-166`），和用户「⌘P = 打印 / 快速打开」的肌肉记忆可能冲突 | M6 补 diff 键盘（n / p 跳 hunk、⌘F 查找），自绘视图的 `performKeyEquivalent` 先让菜单试；推送快捷键对齐 Desktop（⌘P 推送，⌘⇧P 拉取，Desktop 也是这样，可以保留），在菜单里标出来 | P2 | 中 | M6 |

### 2.3 P0 清单

1. **U1 切仓库 / 关窗 / 退出会丢提交说明草稿**：用户最常写的东西没了，而且没有任何提示。按仓库路径持久化草稿，退出时 flush。
2. **U2 更改列表 ↑↓ 选中项移出视口后不滚动**：键盘处理文件时选中项会跑到屏外。用 `ScrollViewReader`，只在键盘移动时滚。

两条都是小改，建议现在就修；`native-autotest` 正在做 AX 驱动，可以顺手给这两条写行为闸门。紧随其后的 P1 小改：U3、U4、U5、U8、U11、U12、U13。

---

## 3. 建议加进 uGit `CLAUDE.md` 的约定（简短条目）

放在「约定」的 UDesignKit 条目后面，新开一段「交互与性能」：

- **列表行**：每行交互元件不超过 2 个；超过就用 `onTapGesture` 加手工 AX（`isButton` + label + `accessibilityAction`，配 `accessibilityElement(children: .combine)`）；勾选框用 `UDTriCheckbox(interaction: .dense)`。行内操作优先放右键 `.contextMenu`，不在每行常驻 `UDDropdown`。
- **悬停**：列表容器挂 `.scrollHoverGate()`，行用 `.hoverGated`，不在行里直接写 `.onHover`；行内 `.help` 只在悬停时挂。
- **点击**：不在同一条手势链上写单击加双击；需要双击打开就用 `NSEvent.clickCount`（容器层）或 AppKit 表的 `doubleAction`。
- **懒栈**：`LazyVStack` 要满足四条判据（没有带动画的 `scrollTo`、容器提案固定、行高稳定、量过确实回收行）；行很贵就配展示态行；需要贴底跟随的列表用 `VStack` 加渲染窗口。
- **大列表**（提交、Graph、diff、上千文件）：AppKit `NSTableView` 自绘行；交给 representable 的大数组装进 `final class`；`reloadData` 只在行 id 序列变了时调用；整表一个跟踪区，挂上窗口时主动装；自绘字体走带兜底的 `DrawFont`。
- **滚动跟随**：只有键盘移动选中时才 `scrollTo`，悬停只高亮；`scrollTo` 不包 `withAnimation`。
- **加载 / 空 / 错误三态**：「还没加载」和「真的没有」分开（模型带 `loaded` / `error`）；出错时清掉旧结果或明确标为过期；错误文案写清原因加下一步，并保留 git 原始输出。
- **不丢输入**：编辑中的草稿按仓库保存，`applicationWillTerminate` 和关窗时同步写出；有写操作在跑时 ⌘Q 先确认。
- **危险操作**：能备份的先备份（丢弃先进废纸篓或留 stash 对象），文案写清能不能撤销；取消后如实报告已经生效的部分。
- **焦点**：切页后焦点交给该页主列表，不抢正在编辑的文本框；窗口初次成为 key 时别让文本框自动拿焦点。
- **窗口**：标题栏纯展示内容 `.allowsHitTesting(false)`；不开 `isMovableByWindowBackground`；窗口恢复用 `@SceneStorage` 存「本窗口的仓库 / 页」。
- **偏好键**：全部收在 `DefaultsKey` 表里，已有键的值永不修改；测试只用私有 `UserDefaults(suiteName:)`。
- **先量后改**：动列表之前先补探针（`ProbeWindow` 的 `.transparentOnScreen(cursorAt:)`），闸门写结构判据和同轮相对差，不写死毫秒；源码守卫要断言扫到的文件数大于下限。

---

## 4. 值得上收到 uAppKit 的东西

按「已经被重复实现的次数 × uGit 马上要用」排序：

| # | 组件 | 现状（重复在哪） | 建议落点 | uGit 用途 |
|---|---|---|---|---|
| 1 | **悬停门控的 tooltip** `.help(whenHovering:)` | uTable `uTable/UI/UTable/UTableSharedUI.swift:35`、uTerm `uTerm/Shared/Views/HoverGatedHelp.swift:21`，两份；uTable 另有跟随指针的实底 `HoverTooltip.swift` | UDesignKit（顺带收 `HoverTooltip` 的跟随指针样式） | U7：更改列表、仓库列表行内的 `.help` |
| 2 | **探针夹具** `ProbeWindow` / `ProbeMetrics` / `VisionTextProbe` | uTable `uTableTests/Support/`、uTerm `uTermTests/Support/`（uTerm 文档写着「别再抄第二份」），uGit 刚写了第三份 `uGitTests/Support/UIProbe.swift`（还缺合成光标档）。三份已经开始分叉 | 新的测试支持产品（例如 `UProbeKit`，只给测试 target 链，类似 GitKitTestSupport） | U7、U29 |
| 3 | **单击即选中、双击打开** `ClickSelectActivate` | 只在 uTerm（`uTerm/Shared/Views/ClickSelectActivate.swift`）；uTable 列表遇到同类问题时会再写一份 | UAppKitBridge（和 `onPointerDown` 放一起） | U32：分支双击检出、Graph 行 |
| 4 | **窗口 autosave 孤儿键清理** `WindowFrameAutosavePruner` | 只在 uTable（`uTable/UI/UTable/WindowFrameAutosavePruner.swift`），但三个 App 都用 `WindowGroup`，uTerm 和 uGit 都会累积 | UAppKitBridge | U17 |
| 5 | **滚动条钉 overlay**（参数域 `AppleShowScrollBars` + `scrollerStyle` 恒 overlay 的 `NSScrollView` 子类） | uTable `App/BackgroundServiceLifecycle.swift:29-34` 与侧栏 `SidebarNativeScrollView` | UAppKitBridge | U18 |
| 6 | **带兜底的自绘字体** `DrawFont` | uTable `uTable/UI/Common/DrawFont.swift`；uGit 两处直接 `monospacedSystemFont` | UDesignKit（`UD.drawFont.mono/system`） | U19 |
| 7 | **AppKit 强调色缓存 + 观察** `AccentNSPalette` / `AccentChangeObserver` | uGit `uGit/UI/Accent/AccentNSPalette.swift`；uTable 数据网格也自己处理过强调色失效（`5fdcc9a` `8eff1e1`） | UDesignKit（`UD.accentNS*` + 观察器，和 SwiftUI 的 `AccentPalette` 同表） | Graph、diff、提交表 |
| 8 | **可拖动的栏间分隔线** `WidthDragGrip` | uTable 工作区（`f9dd039`、`6834bec`），uTerm 另有自己的分栏 | UDesignKit：`UDPaneDivider(resizable:)`，内置 `.global` 坐标、`onEnded` 持久化、悬停加粗 | U15 |
| 9 | **文案目录同步工具** `sync-strings.swift` + `make check-strings` | 只在 uTerm（含自测）；uTable、uGit 都没有 | uAppKit `Tools/xcode/`（同 `copy-cli-and-skills.sh` 的 vendor 规则） | U26 |
| 10 | `disablesInitialAutoFocus()` / `windowTitleForeground()` | uTerm `WelcomeToolbar.swift`、`WorkspaceChrome.swift:50` | UDesignKit | U30、U20 |
| 11 | `appKitScreenHidden` 环境值（保活屏隐藏 AppKit 视图） | uTable `SQLHighlightedTextEditor.swift:31` 等 | UDesignKit 环境键 | U6 做保活时 |
| 12 | **toast / 带撤销的横幅、空状态组件** | 计划 §5 已列为缺口；uTerm 各写各的 banner（`RemoteControlBanner`、`TrueColorOfferBanner`），uGit 用状态栏 notice 代替 | UDesignKit：`UDToast`（带动作按钮，如「撤销」）、`UDEmptyState`（图标 + 标题 + 主次操作，支持 loading 态） | U10 撤销、U14 三态 |
| 13 | **源码 lint 模板**（禁 `repeatForever`、手势链、裸偏好键，含「扫到文件数」自证） | uTerm `4cb4dba5` `66ab4ea6`、uGit 强调色守卫，各写各的 | uAppKit `Tools/` 或测试支持产品里的 `SourceScan` 小工具 | U29 |
| 14 | uTable 自己留着的那份 `ScrollHoverGate` | `uTable/UI/Common/ScrollHoverGate.swift` 和 uAppKit 版重复 | uTable 侧清理，改用 uAppKit 版（和 uGit 无关，顺带记一笔） | — |

已经上收、uGit 直接用的：`ScrollHoverGate` / `RowHoverTracker` / `TitlebarDragRegion` / `WindowMoveBehavior` / `.dragSource`（5pt 死区）/ `UDDropdown` 等浮层 / `UDMotion` / `UFormat` / `BackgroundWindowController`（Dock reopen）/ `UDAgentTranscript` 贴底跟随。
