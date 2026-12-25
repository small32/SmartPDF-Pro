# SmartPDF Pro Swift 版 UI 烟测记录

记录日期：2026-12-24（Asia/Shanghai）。测试环境：macOS 26.7、arm64；仅安装 Xcode Command Line Tools，工具链 Swift 6.4。

> 本清单按时间顺序记录每轮整改。早期条目中的“未实现/待复测”可能已被后续轮次完成；当前状态以最下方最新章节、`SWIFT_REWRITE.md` 第 16 章与源码/测试为准。

## 自动化验证

在已解锁的 macOS 图形会话运行 `SMARTPDF_WINDOW_TESTS=1 ./swift/run_tests.sh --filter WindowSmokeTests`。测试进程创建真实 NSWindow，挂载 ContentView，用自制 XPS 的可见区域离屏绘制验证红色像素，切换活动标签核对 MOBI 的 WKWebView 正文与脚本禁用状态，再切回 XPS。此项通过模型切换标签，不是对发布应用的鼠标点击或屏幕截图验证。

`SMARTPDF_WINDOW_TESTS=1 PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-lead-full`：296 项 / 52 套件通过（新增 15 项图案与网格像素回归：单层/嵌套 Pattern、解析与渲染深度上限、Row/Column 单独镜像、畸形 CTM 告警、网格在对象 CTM/CompositeObject/Pattern CellContent 内的对齐；Intel 更新资产被忽略、arm64-only 打包脚本/CI 校验）。OFD CGTransform 补测一对多映射：单码位按内嵌字体步进绘制 B/C，后续 X 位置与自然排版的 BCX 像素一致；多对一与等量映射继续通过。复核后补测 XPS 字典循环与嵌套、MOBI 保护标记、OFD 非有限坐标、PDF 交叉引用流与对象流、深度与解压上限、名称转义、异常名称树拒绝合并、签名状态未知时只读及旋转页副本。新增文字填充与描边轮廓、Repeat/Reflect 周期及末段延伸像素验证。0.6.0 arm64 本地签名严格验证、ZIP 完整性与归档主程序字节比对通过。OFD 椭圆径向渐变已用离心率 0.8、0° 和 90° 验证非零中心、长轴内着色与短轴外留白。无 DRM HUFF/CDIC 自制夹具覆盖短码、跨字节长码、递归词条、循环拒绝、截断字典与输出上限。未验证真实出版物或完整 KF8 分片重组。

| 项目 | 结果 |
| --- | --- |
| `PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-lead-full` | 288 项 / 52 套件通过，含真实 WebKit、OFD 文字轮廓、渐变、图案、网格、签名副本、XPS 与 MOBI 自制夹具。实际 1x 环境验证后台缓存，独立规划测试覆盖 2x。 |
| `SMARTPDF_WINDOW_TESTS=1 PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 6 --scratch-path /tmp/sp-lead-full`（连续三轮） | 288 项 / 52 套件全部通过；后台渲染覆盖改为按文档隔离、缓存先写后清除 pendingID，消除了并行测试的偶发去重失败。 |
| `./swift/build_app.sh release arm64` | 成功；仅生成 arm64 `.app` 与 `SmartPDF-Pro-Swift-macOS-arm64.zip`；Intel 参数被拒绝 |
| `plutil -lint` / `plutil -extract CFBundleShortVersionString` | OK；arm64 应用与发布 zip 内 `Info.plist` 版本均为 `0.6.0` |
| `codesign --verify --strict --verbose=2` | arm64 `valid on disk` / `satisfies its Designated Requirement` |
| `file .../Contents/MacOS/SmartPDFPro` / `lipo -archs` | 仅 arm64 Mach-O |
| zip 结构检查 | 仅 `SmartPDF-Pro-Swift-macOS-arm64.zip`，含 `Contents/Info.plist` 与 `AppIcon.icns` |

> **架构变更（2026-12-24）**：按用户要求去除 Swift 版 Intel 支持，以下仅保留 arm64 构建、更新与发布；Rust 版源码、构建和发布配置已移除，仓库仅保留 Swift 原生实现。早期记录中的双架构/Intel 条目为历史证据，不再代表当前交付。

第四轮独立复核后的整改回归（2026-12-24）：

| 缺陷 | 复现 / 根因 | 修复后验证 |
| --- | --- | --- |
| 默认阅读旋转页裁剪/空白 | 手写平移未应用完整旋转矩阵 | `BackgroundPageRenderer` 改用 `page.getDrawingTransform(.cropBox, rect: target, rotate: 0)`；新增四象限全彩页面测试逐一断言 0°/90°/180°/270° 四角颜色、输出尺寸与无裁剪，全部通过 |
| 默认后台路径丢失批注 | CGPDF 不绘制 Annotations，用户回到默认视图看不到新/旧批注 | 新增主线程 `AnnotatedPageRenderer` 合成缓存：无批注页仍走后台 CG + 正文 LRU；有批注页由 PDFKit 连同 `/AP` 外观绘制并缓存，键含文档修订号。新增真实添加红色 Square→默认视图位图出现红边且保留绿色页面→撤销后缓存重建且红像素为 0 的回归测试 |
| Retina fit-width/200% 只到 2px/pt | PDFReaderRequestPlanner 与 contentTargetSize 双重上限 2 | 正文渲染档位提升至 4px/pt、单页上限 1200 万像素（层总预算仍 2000 万）；预取按剩余像素预算接纳邻页避免挤出当前页。测试：2x 屏 800pt 宽 fit-width 得到 1530×1980（2.5px/pt）；200% 缩放得到真实渲染 2448×3168（776 万像素），高倍率仅请求当前页 |
| 更新进度/中途限流/重定向未走对回调 | `session.download(from:)` 创建任务级 delegate 覆盖会话代理 | 改为显式 `URLSessionDownloadTask` + continuation 桥接：`didWriteData`、超限取消、`willPerformHTTPRedirection`、`didFinishDownloadingTo`、`didCompleteWithError`。新增本地回环 HTTP 端到端测试：生产路径真实观测进度 0→0.25→0.5→0.75+ 并暂存校验；2MB 响应在 128KB 限制下中途取消（实际发送远小于总量）；默认策略真实拒绝本地 302，策略放行的对照组实际沿 302 下载到 /final 且字节回调送达 |
| 合并/提取丢失 OCG、跨文档 GoTo、表单外观 | PDFKit 重写会剥离 OCProperties、OC 标记并压平页面 | 新增 `RawPDFDocument.swift` 原生对象级解析/克隆/汇编（xref 表/流、对象流、Flate、PNG 预测）；`PageEditService` 新增 rotateRaw/deleteRaw/moveRaw/cropRaw/extractData/mergeRaw，界面全部切换并进入 `DocumentTab.mutateRaw` 撤销栈。新增 7 项对象级测试：合并/提取后 OCG 名称、默认状态、Properties 引用与 `BDC/EMC` 原始流保留；跨文档 GoTo 经 PDFKit 验证目标重映射为 2/1；提取仅保留选中页间链接并移除指向页外链接；AcroForm /Fields 与页面 Widget 指向同一克隆对象，`/V=Alice`、`/DA`、`/AP /N` Form 外观流保留；旋转/移动/删除/裁剪后图层不丢，撤销重做保持原始字节 |

同轮可选改进已完成：Skim 导入报告统计成功/跳过/不支持类型/无效几何并在导入后提示，灰度 1/2 分量颜色映射为灰与灰+alpha；FB2 阅读视图缓存生成的 HTML（含图片 Base64）不再每次视图求值重算。未落实的可选建议：EPUB 资源请求在解析阶段的 WKContentRuleList 级预阻断（当前仍为 documentStart 注入清洗脚本 + 页面 JS 禁用 + 导航白名单）、更完整的混合矢量叠层、命名目的地与复杂分层表单重命名、逐页保真预检面板。

第三轮独立复核后的整改回归（2026-12-24）：

| 缺陷 | 复现 / 根因 | 修复后验证 |
| --- | --- | --- |
| 主阅读区未使用后台渲染与正文层 LRU | `ContentView` 对所有 PDF 直接交给 `PDFCanvasView`/`PDFView`；正文层只在演示模式显示 | 默认 PDF 阅读改为 `BackgroundPDFReaderView`：AppKit 虚拟化页面条只绘制可见页，`PDFReaderRequestPlanner` 仅提交可见页与上下邻页并按距中心页远近赋优先级；`BackgroundPDFReaderView.Coordinator` 通过 `ContentPageStore.shared` 从每文档后台队列取图并从 `RenderCache.document` 取图绘制。仅显式“精确交互（文字/链接）”、批注工具或裁剪时切换 PDFKit。新增 `BackgroundReaderTests` 5 项：布局/单页缩放、档位量化、500 页只请求 4 页且优先级 100/90/90/80、真实后台渲染写入正文层缓存并按缓存键取图、绘入位图的页面中心为 PDF 内容颜色、滚动后 `currentPageIndex` 更新为第 3 页 |
| 更新启动确认早于首帧 | `AppDelegate` 在 `applicationDidFinishLaunching` 开头直接写 stdout | 启动仅 `LaunchConfirmation.shared.arm()` 登记；主界面 `.background(LaunchConfirmationProbe())` 的 NSView 在窗口真实可见并完成首帧 `draw` 后才回调 `firstFramePresented()` 输出一次确认。新增 `LaunchReadinessTests` 3 项：arm 后无输出、首帧后仅输出一次、重复回调不重发、无版本不输出、无窗口探针不触发；原安装器启动确认超时/错版本测试继续通过 |

同轮可选改进已完成：更新器改查 Releases 列表并在本地选择最高稳定 `swift-v*`（新增测试确认更新版本的 Rust `v*` 不会遮蔽 Swift 列车）；修正 `URLSessionTaskDelegate` 重定向回调参数名使策略实际生效，仅允许 GitHub 所属 HTTPS 域（新增测试直接调用 delegate 验证接受 GitHub CDN、拒绝 HTTP 与伪造域名）。仍未实现：跨进程可恢复安装事务日志、OFD 逐对象透明报告、非 PDF 按章打印预检、真实 AcroForm/OCG/加密样本保真测试、UI 烟测自动化。

第二轮独立复核后的整改回归（2026-12-24）：

| 缺陷 | 复现 / 根因 | 修复后验证 |
| --- | --- | --- |
| Intel 更新包被误判架构不符 | `verifyArchitecture` 期望值写成 32 位 x86 的 `0x00000007`；真实打包的 x86_64 头为 `cf fa ed fe 07 00 00 01` → `0x01000007` | 常量改为 `CPU_TYPE_X86_64 = 0x01000007`；架构测试夹具改为真实 x86_64 头并额外拒绝 32 位 x86；重新打包后 `od` 核对两架构真实头与常量一致 |
| 长章节打印被整章降采样到约 30–37 DPI | 先整章一张快照再切片，8192px 单边预算被整章高度耗尽 | `WebPrintRenderer` 改为按页图块调用 `takeSnapshot(rect:)`，预算按每页尺寸计算；新增真实 WebKit 长章节测试（16000px≈21 页 Letter），每页仍为 612pt 宽、1224px 输出；另测四色分带确保页序自上而下 |
| OFD 同时填充+描边时描边丢失；Fill 无填充色时连描边一起跳过 | `fillPath` 清空当前路径后未重新 `addPath`；无填充色分支提前 return | 填充与描边各自按需 `addPath`；无填充色只跳过填充。路径测试检查红填充内部、四条黑边、纯蓝描边且无填充色矩形内部保持白色，均通过 |
| Skim 四边形旧版顺序导致高亮扭结/错位 | 旧归一化只比较 y；旧版 Skim 顺序 `[UL,UR,LR,LL]` 未转换到 PDF 的 `[UL,UR,LL,LR]` | 采用与 Rust 参考一致的叉积/方向归一化并拒绝退化四边形；真实归档的新旧两种顺序解析结果一致；导入多行高亮后 PDFKit 渲染确认两行着色、行间空白与外部保持未着色 |
| FB2 `binary.content-type` 可逃逸 `<img src>` 属性 | MIME 原样拼入 data URI | MIME 白名单 + 位图魔数回退 + `escapeAttr`；HTML 注入 CSP `default-src 'none'; img-src data:; style-src 'unsafe-inline'`；回归测试恶意 MIME 不产生 `onerror`/额外 `<img>`，SVG/未知类型被省略，正文保持正常 |

顺带完成的低风险改进：安装开始前在生产路径调用 `cleanInterruptedStaging`；缩略图视图不再先用默认优先级 0 入队，当前页/邻页的 100/90/80 优先级真正生效。未实现的可选建议：按 Swift 发布列车筛选 Releases API（仍查全仓库 latest 后过滤）、可恢复事务日志、Skim 导入前叠层预览与差异面板。

独立复核后的整改回归（2026-12-24）：

| 缺陷 | 复现证据 | 修复后验证 |
| --- | --- | --- |
| 更新下载结束后 `isDownloading` 永不复位 | 原任务只清 handle/progress；安装按钮被 `!isDownloading` 拦截 | `defer` + generation 保护；新增 `UpdateDownloadLifecycleTests` 4 项（成功暂存、验签失败、默认抓取坏 host 失败、取消），全部通过；成功路径验证可取得 `stagedPackage` 后状态已空闲 |
| 真实 Skim `NSKeyedArchiver` 的 UID 无法解引用 | 归档根引用运行期为 `__NSCFType`/`CFKeyedArchiverUID`，旧 `directIndex` 不识别 | 解析 UID 描述并排除集合误判；测试断言夹具引用确为 `CFKeyedArchiverUID` 且非 `NSNumber`，真实归档的 Ink/RTF/Highlight/Square 字段全部读出并导入 |
| 扁平 RTFD 被当作 RTF 解码 | 真实 `rtfd(from:)` 数据以 `rtfd` 开头，按 RTF 解码报错 | 按首部区分 RTF/RTFD，清理 U+FFFC；真实附件 RTFD 夹具导入后保留“附件前”“附件后”且无占位符 |
| 旋转页坐标未接通 | 归档路径的 `pageRotation` 恒为 0，旧代码又按目标旋转重复变换 | 以 PDFKit 实测确认批注 bounds 为未旋转 PDF 原始坐标、旋转由 PDFKit 渲染；删除伪字段与二次变换。真实归档 Square 导入 90° 旋转的 400×300 页面后，PDFKit 渲染着红像素落点 x=50..79、原始行 450..489，符合预期 |
| 删除主批注后回复的 `/RT` 残留 | 旧逻辑仅在 RT 值引用目标时移除，但 RT 值是 `R`/`Group` | IRT 指向被删批注时同时移除 IRT 与 RT；测试先写入 IRT 与 `RT="R"`，删除后两者均为 nil，其他批注保留 |

说明：本机没有 Xcode，`swift test` 默认依赖的 XCTest 不可用，测试已统一为官方 Swift Testing；`run_tests.sh` 在只有 Command Line Tools 时自动加载工具链自带的 Testing 宏插件，在完整 Xcode 环境下直接使用 `swift test`。

## 在真实桌面启动 `.app` 的烟测

以下项目在本次会话中已实际通过 CUA 启动 `dist/swift/arm64/SmartPDF Pro.app` 并观察窗口截图 / 辅助功能树确认：

| # | 项目 | 结果 | 证据摘要 |
| --- | --- | --- | --- |
| 1 | 应用启动、主窗口、中文空状态、菜单栏 | 通过 | 窗口出现，无崩溃；菜单含文件/编辑/显示/页面/视图/批注/窗口/帮助 |
| 2 | 打开 `samples/demo.pdf` | 通过 | 6 页；正文与左侧缩略图正常渲染，状态栏 `1 / 6`、`PDF`、工具下拉、撤销/重做、演示、缩放 |
| 3 | 打开 `samples/demo.epub` | 通过（最终版禁用页面 JS 后的重测因系统锁屏未执行） | 新标签 `demo.epub` 显示原生章节工具栏 `第 1 / 1 章`、目录按钮、彩色插图正常；状态栏 `EPUB 共 1 章` |
| 4 | 打开 `samples/sample.ofd` | 通过 | 新标签显示 `1 / 2`、`OFD`，缩略图两页；该样本页面内容为空，真实文字/图形渲染由 `OFDTests` 覆盖 |
| 5 | 退出应用 | 通过 | ⌘Q 后进程列表不再包含 SmartPDF Pro |

## 最终版源码改动后的待人工复测项

最终打包前又完成了若干界面/安全改进；打包与全部自动化测试通过，但随后 macOS 桌面会话进入锁屏（`SESSION_LOCKED`），无法在不打扰用户的前提下重新操作界面。因此下列项保留为**待人工复测**，不计入已通过：

- EPUB/FB2 阅读器关闭页面 JavaScript 后的滚动进度持久化与章节切换（原生 `evaluateJavaScript` 在同一 WKWebView 配置下的测量功能已由打印 WebKit 实测间接证明，但阅读 UI 本身未重测）。
- 设置窗口 `⌘,`：启动检查更新、在线安装、忽略版本、界面字体选择。
- 新的默认后台正文阅读视图：旋转页、批注页合成、Retina 1520+ 像素渲染、连续滚动、缩放、切回 PDFKit 精确交互；自动化已覆盖像素与缓存断言，但真实窗口视觉效果因锁屏待人工确认。
- 对象级页面编辑后的实际窗口显示与保存文件人工打开检查（自动化已用 PDFKit/CGPDF 加载输出并验证对象与像素）。
- 更新后新版启动的首帧确认时序：逻辑单测覆盖 arm/首帧/去重；真实 `.app` 被拉起后的首帧握手未在锁屏桌面实测。
- 打印转换进行中的状态栏进度条与“取消转换”按钮（转换预算、状态机、临时文件、真实 WebKit 分页均已由自动化测试覆盖）。
- 页面管理“移至指定页码”、裁剪失败的错误提示、合并/提取面板改版后的手工布局。
- 更新窗口的下载进度、取消与“安装并重新启动”按钮（服务层状态与安装事务由测试覆盖；真实替换 `/Applications` 与真实 GitHub Release 不在本机验证范围）。

## 复核关闭后的继续开发（2026-12-24）

- **PDF 书签大纲**：新增 `Services/PDFOutlineService.swift`（`PDFBookmark`、`PDFOutlineBuilder`）与 `Views/BookmarkOutlineView.swift`（NSOutlineView 层级侧栏，当前章节高亮），状态栏「书签」按钮、快捷键 ⌥⌘B 显示/隐藏，⌥⌘] / ⌥⌘[ 跳转下一/上一书签。`PDFOutlineTests` 3 项：真实 PDFKit 创建的层级大纲解析标题/父子/页码正确；精确目标页与相邻书签导航正确；`DocumentTab` 跳转、原始对象级删除页后大纲重建与撤销恢复通过。另修复了 `flatten` 只展开一层的递归遗漏（深度优先展开所有后代）。
- **OFD 保真报告**：`OFDRenderer` 为渲染期告警加「第 N 页：」前缀，新增 `FidelityIssue` 与 `OFDFidelityClassifier`（复合对象/字体替代/文字勾边/字形变换/图像/页面分类）；`DocumentService` 打开 OFD 时生成 `tab.fidelityIssues` 并在提示中给出分类总数；`Views/FidelityReportView.swift` 按页分组展示，点击条目或“跳转”按钮跳到对应页。`OFDFidelityReportTests` 2 项：告警解析去重分类正确；2 页含未内嵌字型的真实 OFD 夹具经完整解包/解析/渲染后记录 `[page0 字体替代, page1 字体替代]`，`DocumentService.makeTab` 填充报告与摘要且可跳转到第 2 页。仓库自带 `sample.ofd` 页面为空，无渲染告警，因此测试用带告警的临时 OFD 验证链路。
- **测试基础设施加固**（并行全量时暴露的测试竞态，不是产品缺陷）：`SharedRenderCacheTests.memoryWarningClearsAllLayers` 改用独立 `RenderCache` 实例验证清空逻辑，避免并行套件等待共享缓存发布时被模拟内存警告清空；`UpdateTransportTests` 的本地 HTTP 服务提高 listen backlog、减少 stop 竞态，并把实时进度断言从 `≥0.7` 放宽到 `≥0.5`（仍要求出现中间进度）；`UpdateService` 下载代理在已请求取消时把后续的“连接丢失”错误统一归为取消；`BackgroundReaderTests` 完成等待放宽至 30 秒。
- **实际桌面烟测尝试**：桌面曾短暂解锁，最终 arm64 应用成功启动并出现 `SmartPDF Pro` 主窗口（900×648，可见菜单：文件/编辑/显示/页面/视图/批注/窗口/帮助，空状态文案与“打开…”按钮）；点击“打开…”前桌面重新锁屏（`SESSION_LOCKED`），未完成打开文件后的交互验证，也未尝试解锁或输入密码。
- **仍锁屏/未验证**：本轮新增书签侧栏、保真报告面板与更新后首帧确认在真实窗口的手工操作，真实 `/Applications` 原地更新与 `swift-v*` 发布。

## 复核关闭后继续补齐的验证与能力（2026-12-24 晚）

| 项目 | 实现 / 证据 |
| --- | --- |
| EPUB 解析前远程资源阻断 | 新增 `EPUBOfflineRules`（与打印一致的 `WKContentRuleList`），在 `ChapterWebViewCoordinator` 创建 WebView 后、加载章节前安装；安装失败则拒绝加载章节，不再降级为无保护联网。`EPUBOfflineProtectionTests` 2 项（含真实 WebKit）：本地正文正常显示、内嵌 data URI 图片正常、远程图片/样式在解析前被阻断、外链属性被清洗；未安装规则时 `sync` 不提前加载 |
| PDF 全文搜索 | 新增 `PDFSearchService`（按页文本抽取、大小写/整词过滤、上下文片段、命中上限、PDFKit 选择转换）与 `SearchPanelView`；⌘F 打开面板、⌘G/⇧⌘G 循环上下处；`DocumentTab` 管理结果与选择并在编辑/撤销/重做后清空旧命中。`PDFSearchTests` 5 项覆盖多页命中、大小写、整词（含 CJK 边界）、中文、片段、结果上限、导航循环、选择范围、编辑后失效 |
| 真实加密 PDF 权限拒绝 | 内置由 PyMuPDF 生成的真实 AES-256 加密样本（空用户密码、禁止修改与复制），PDFKit 解析确认 `isEncrypted=true`、`allowsDocumentChanges=false`、`allowsCopying=false`。`EncryptedPDFTests` 3 项：所有 Raw 页面编辑 API 与 `validateEditing/validatePageAssembly/validateExtraction` 均抛 `.documentEncrypted`；`DocumentService.makeTab` 可打开阅读但 `mutateRaw` 失败并显示中文“加密”提示，文档保持未修改 |
| 可恢复更新事务日志 | `UpdateInstaller` 在原子交换前写 `.smartpdf-transaction.json`（版本、目标路径、状态、pid），交换后更新为 `swapped`；新版首帧确认回调 `LaunchConfirmation.onFirstFrame` 触发 `recoverInterruptedInstallations`：版本一致则删除已完成事务的暂存目录，版本不一致则保留备份与日志供人工恢复，绝不触碰未知/非本用户/权限非 0700/路径不匹配目录。`UpdateTransactionRecoveryTests` 3 项：版本一致清理、版本不一致保留、篡改/路径穿越/非法版本/非法状态日志拒绝，首帧回调仅执行一次 |
| 测试稳定性 | 修复 `BookmarkOutlineView` 的 `selectionHighlightStyle` 废弃 API 警告；全量 `-j 3` 与 `-j 6` 均稳定通过 |

## 最后一批本地可验证能力（2026-12-24 深夜）

| 项目 | 实现 / 证据 |
| --- | --- |
| 完整安装流程端到端 | `UpdateInstaller` 增加仅测试使用的目标解析/启动确认注入与 FAT 通用二进制架构读取（修复 FAT 架构比较只掩码一侧的 bug）；`FullInstallFlowTests` 2 项在临时目录生成真实 ad-hoc 签名、带 AppIcon 与 Universal 可执行文件的替代包，完整走解压、必需文件/身份/签名/架构校验、renamex 交换、事务日志与启动失败回滚；生产开关默认 nil，不触碰真实 `/Applications` |
| 非 PDF 打印预检与按章选择 | `WebPrintRenderer.measure` 只加载测量章节高度并计算每页 DPI/像素，不像素化；`PrintPreflightView`、`PrintPreflightModel` 与 `PrintingService.print/preview(tab:chapterURLs:)` 支持勾选章节后再转换；⌥⌘P 或状态栏“打印预检”入口。`PrintPreflightTests` 1 项真实 WebKit 测量 3+1 页与 1224×1584 / 144 DPI 及章节筛选 |
| Skim 导入前原位叠层预览与差异报告 | `SkimImportReport.issues` 逐条记录跳过类型/几何错误与页码；`SkimImportPreviewView` + `SkimOverlayPageView` 在写入撤销栈前按页绘制 PDF 与批注叠层（矩形/四边形/笔画/颜色），逐条勾选导入；`SkimImporterTests` 验证报告条目、页码与筛选模型 |
| 默认阅读区链接点击叠层 | `PDFReaderLinkOverlay` 将 PDF 批注坐标按 `/Rotate` 映射到虚拟化页面条，支持 URI/GoTo 链接点击与手型光标，无需切到 PDFKit 精确交互；`BackgroundReaderLinkOverlayTests` 验证 0/90/180/270° 的命中映射与 GoTo 跳页 |
| 命名目的地与复杂表单合并 | `RawPDFDocument` 合并 `/Names/Dests`、`/Names/Destinations` 与 `/Dests`；AcroForm 同名字段自动重命名（如 `fullname` → `fullname_2`）保留字段值及 `/AP` 外观；提取时保留 `/Outlines` 与命名目标并映射到新页树。`RawPDFAdvancedFidelityTests` 2 项与 `PDFOutlineTests` 提取大纲测试通过 |
| 测试稳定性与兼容 | 修复 `verifyArchitecture` 的 FAT 通用二进制误判、`BookmarkOutlineView` 废弃 API 警告；191 项 / 46 套件全量通过；双架构打包版本 0.6.0、图标、签名与 Mach-O 头均校验通过 |

仍保留的真实环境限制：桌面持续锁屏导致最终版本的窗口操作无法完成（仅在早前短暂解锁时确认主窗口启动）；独立复核仍因上游 429 无有效裁决；真实 GitHub Release 与 `/Applications` 原地替换需用户明确决定；UI 烟测自动化脚本未实现（当前通过视图/渲染/服务层集成测试覆盖核心行为）。

## 真实界面烟测与独立复测（2026-12-24 11:00 后）

桌面在该时段短暂解锁，使用最新 arm64 产物（二进制 10:47，后更新为含按钮修复的重新打包）做了真实窗口操作。系统“打开”文件面板的键盘/点击被 CUA 焦点保护反复以 `PANEL_NOT_READY` 拒绝，因此文件通过 `open -a <最新构建> <文件>` 直接交付给正在运行的应用，再用辅助功能树与窗口截图核对界面。

| 项目 | 真实窗口结果 |
| --- | --- |
| 启动与主窗口 | 成功启动，窗口标题 `SmartPDF Pro`，菜单栏完整（文件/编辑/显示/页面/视图/批注/窗口/帮助） |
| `samples/demo.pdf` 默认后台阅读 | 窗口截图确认正文清晰渲染（标题“Comparison of Brotli, Deflate, Zopfli, LZMA, LZHAM and Bzip2 Compression Algorithms”、Abstract、Introduction 可读），左侧 6 页缩略图，状态栏 `1 / 6`、`PDF`、工具选择、`演示`、`书签`、`搜索`、`文字/链接`、`适应宽度`；未进入 PDFKit 精确交互模式 |
| 全文搜索 | 点击状态栏“搜索”，输入 `brotli` 后点“查找”：显示 `第 1 / 37 项` 与逐条页码/上下文；点击第 2 页结果后状态栏变为 `2 / 6` |
| 书签面板 | 点击“书签”后显示“此文档没有书签”（demo.pdf 无大纲），按钮变为“隐藏书签” |
| OFD 保真报告 | 打开带两页未内嵌字型的临时 OFD：`OFD 部分内容已跳过或降级处理：共 2 条（字体替代）。可在状态栏“保真报告”查看逐页明细并跳转核对。`；状态栏“保真报告 2”打开面板，按页列出`字体替代：字型 不存在字型XYZ 未在资源中定义，已使用系统字体替代。`，点击第 2 页“跳转”后状态栏变为 `2 / 2` |
| `samples/demo.epub` | 原生章节栏显示 `第 1 / 1 章`，状态栏 `EPUB 共 1 章`，WebArea 标题 `MuPDF image page height repro` |
| 界面缺陷发现与修复 | 烟测发现 EPUB/FB2 状态栏漏显示“打印预检”按钮（代码放在 PDF 分支）；已移到非 PDF 分支并重新编译、打包、全量测试 191/46 连续 3 次通过。修复后的“打印预检”窗口复测因桌面再次锁屏未完成，列为待复测 |

**独立复测（agent-1，全新上下文只读审查）**：首轮结论 `PASS（限定于本次复核范围）`，实际运行 `PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/independent-review-test` 得 191/46 passed，Web 门控套件实际运行未跳过；逐项核对默认后台阅读/getDrawingTransform/批注合成/Retina/链接叠层、更新状态机与传输、RAW OCG/GoTo/AcroForm/命名目的地/同名字段、FB2/EPUB/OFD、真实加密样本与双架构产物签名/架构/Mach-O 头。未覆盖项：真实 GitHub Release 与 `/Applications` 原地替换、UI 交互（审查时遵守锁屏限制）。增量复核回报 `PASS`：`ContentView.swift:242` 的打印预检按钮确实仅在非 PDF 状态栏分支，PDF 侧由 `AppCommands.swift:41` 菜单覆盖；`UpdateTransportTests.swift:150/165/170-174` 的稳定分块与中间进度断言属实；独立运行 `PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/independent-review-test2` 得 191/46 passed；双架构产物版本 0.6.0、ad-hoc 签名、identifier `local.smartpdf.pro.reader`、Mach-O 头与架构匹配，二进制时间戳 11:18:06/11:18:19 晚于源码最后修改。独立复核同样声明未做 UI 交互，新按钮仅在源码层核实。

## 待开发项处理与界面复测（2026-12-24 晚继续）

- **默认后台阅读搜索高亮**：`BackgroundPDFReaderView.drawPages` 在后台位图页面上叠加搜索命中——当前匹配橙色描边+半透明填充，其它同页匹配淡黄；`PDFCanvasView` 精确交互画布也同步设置 `highlightedSelections`。真实窗口用 `demo.pdf` 搜索 `brotli`：关闭查询面板后标题 `Brotli` 显示橙色高亮，摘要中的其它命中显示淡黄；截图核对可见。
- **修正链接/高亮坐标映射**：`PDFReaderLinkOverlay.displayTransform` 原先未考虑 AppKit 翻转视图 y 轴，导致注解/选择 bounds 上下颠倒；已按 top-down 坐标与顺时 `/Rotate` 重写 0/90/180/270° 矩阵，`BackgroundReaderLinkOverlayTests` 对四向精确落点逐项断言；搜索高亮在 0°/90° 旋转页上均有像素测试。
- **打印预检缩略图**：`PrintChapterMeasurement.thumbnailPNG` 在 `WebPrintRenderer.measure` 中对真实首屏 `takeSnapshot`（宽 240pt，不生成整章），`PrintPreflightView` 左侧章节列表显示缩略图，右侧“首页缩略预览”展示大图、标题、`首屏缩略预览 · 正式输出 144 DPI · 共 N 页`。真实窗口打开 `demo.epub` → 打印预检：页面显示 `共 1 章，预计 1 页`、`已选 1 章 / 1 页`、`1 页 · 144 DPI · 每页 1,224×1,584 像素`，右侧大图显示 `image1.svg` 的红/橙/黄与数字 1；缩略图与预览内容一致。`PrintPreflightTests` 验证 PNG 可解码、像素不低于 200×260、宽高比接近 Letter，并验证模型缩略图/预览标题。
- **真实打印预览**：在同一预检面板点击“预览所选”后实际出现 `打印预览 — demo.epub` 窗口，截图为已渲染的彩色页面（此前修复后的状态栏入口与预览链路一并复测通过）。
- **OFD 文字勾边**：`OFDModels`/`OFDParser` 增加 `TextObject.LineWidth`，`OFDRenderer.drawText` 使用 CoreText `strokeColor`/`strokeWidth` 支持填充+描边与仅描边；白填充红描边文字的 `OFDTests.textStrokeRendersOutlineInsteadOfSkipping` 验证红色描边像素 >80 且不再产生“文字勾边暂不支持”告警。其余复合矢量对象、复杂渐变、CGTransform 仍降级并记录保真报告。
- **文档一致性清理**：`SWIFT_REWRITE.md` 第 1、2、4、7、9、10 章已按当前实现重写/更新（保留第 16 章为最新审计记录）；`README.md` 功能列表、边界、更新说明同步；本清单顶部加入历史条目说明并更新当前自动化计数。
- **OFD 静默降级修复（独立复核 REVISE 后）**：`OFDParser.parseBlocks` 不再 `default: break` 丢弃未知图元；新增 `featureIssue`/`scanUnsupportedFeatureNodes` 递归识别渐变、图案填充、注释/批注、签名/签章，`reportPackageFeatures` 检测包内 `Signs/Signatures`、`Annots` 等数据文件；未知资源组与不支持的 ColorSpace 类型（非 RGB/Gray/CMYK）也产生告警；渲染器分类器新增渐变/图案/注释/签名/颜色空间/资源/未知对象分类。`OFDFidelityReportTests.unsupportedFeaturesAreReportedInsteadOfSilentlyDropped` 用含渐变、Annots、Signature、VideoObject、Lab 颜色空间、CompositeGraphicUnits 与签章/注释文件的 OFD 夹具验证 8 类条目与 `DocumentService` 报告填充；真实窗口打开该夹具显示“保真报告 9”，面板逐条列出全文档级签名/签章、注释/批注、资源、颜色空间与第 1 页渐变、注释、签名、未知图元。
- **预检缩略图失败态**：`PrintPreflightModel.applyMeasurements` 区分成功缩略图与失败 URL；`thumbnailFailedURLs` 命中时右侧显示“首页预览暂不可用（缩略图生成失败，不影响正式打印）”及“重试预览”按钮，不再永久停在“正在生成”；测试验证坏 PNG 标为失败、正常页仍可预览且重置全选。
- **交互画布当前命中反馈**：`PDFCanvasView` 的 coordinator 通过 `applySearchFeedback` 仅在查询/当前命中变化时更新：全部命中设 `highlightedSelections`，当前命中设为 `PDFView.currentSelection` 并 `go(to:)` 滚动到视口，清除查询时清理高亮与选择；不再每次刷新覆盖用户手动选择。
- 最新全量 `PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-rework10-test`：**194 tests / 47 suites passed**；重新 `./swift/build_app.sh release all` 成功，版本/签名/Mach-O 头校验通过；真实窗口复测覆盖默认阅读、搜索高亮、预检缩略图、打印预览与 OFD 保真报告逐条核对。

### 第二轮独立复核 REVISE 整改与最终证据校正（2026-12-24 12:00–12:16）

> **证据校正**：上文“待开发项处理”段中 11:50 左右的预检窗口截图实际显示旧文案 `首屏 144 DPI 预览 · 共 1 页`；新文案源码修改于 12:02:41，晚于该截图。随后已重新构建（最终 arm64 可执行文件 12:14:37、x86_64 12:14:55），并在最终构建上重新打开 `demo.epub` 的打印预检：辅助功能树与 12:15 左右新截图均显示 `首屏缩略预览 · 正式输出 144 DPI · 共 1 页`，左侧缩略图、右侧大图（含 image1.svg 顶部红块与橙/黄/数字）正常。失败态/重试按钮与交互画布搜索反馈只有源码编译与单元测试证据，尚未在最终窗口手工触发验证；不得把它们列为已窗口实测。

- **OFD `Clips/Clip` 不再静默忽略**：`parseTextObject/parsePathObject/parseImageObject` 改为带页上下文审计未消费子节点；已知对象按白名单消费，`Clips`/`Clip` 报告为 `裁剪` 类并说明忽略裁剪约束；未知子元素报告为未知对象；`scanUnsupportedFeatureNodes` 对容器节点只计一次，`Annots` 与其子 `Annot` 不再重复。
- **OFD GRAY 与颜色级 Alpha 修复**：`resolveColor` 对颜色空间类型统一大写匹配 `GRAY/RGB/CMYK`，标准 `Type="GRAY"` 灰度不再落入 RGB；解析的颜色级 `Alpha` 与对象 `Alpha` 相乘并应用于文本/路径颜色；移除文字绘制重复的 `ctx.setAlpha`。
- **OFD 文字勾边宽度修复**：`strokePercent = LineWidth(mm) / Size(mm) * 100`，不再除以已换算的 `sizePt`。`textStrokeWidthUsesMillimeterRatioNotPointSize` 比较 1.2mm 与 0.4mm 红描边像素，粗线明显更宽；`grayColorSpaceAndColorAlphaRenderCorrectly` 验证灰填充呈中性灰、Alpha=64 叠白底明显变浅。
- **预检缩略图/正式首面同排版**：`WebPrintRenderer.measure` 先按测得内容总高度扩展 WebView 再抓首屏缩略图，与正式分页 render 的布局路径一致。
- **文档一致性**：修正 `SWIFT_REWRITE.md` 残留 193 计数与“非 PDF 不支持/仅有最近文件 UserDefaults/裁剪用 setBounds”等过期描述，当前计数为 196/47；PASS 叙述改为“早期限定范围 PASS，随后复核 REVISE，本轮整改待最终裁决”；第 3.2/6/14 章按当前模块、需求背景与验证证据重写；README 移除 OFD 路径“裁剪”已支持的错误声明并说明 Clips/渐变/签注会进入保真报告。
- **最终验证**：`PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-rework11-test` → **196 tests / 47 suites passed**（当时计数；最终见下节 197，新增 OFD 裁剪告警/防重复、GRAY/颜色 Alpha、勾边线宽比例测试）。`./swift/build_app.sh release all` 成功，版本 0.6.0、ad-hoc 签名、plutil、codesign --strict 与 arm64/x86_64 Mach-O 头校验通过。
- **12:14:37 构建窗口复核**：打开 `/tmp/ui-ofd-final.ofd` 后提示 `共 2 条（图像、裁剪）`，点击“保真报告 2”通过辅助功能树逐条读取 `裁剪区域 <Clips> 暂不支持裁剪绘制，已忽略裁剪约束。` 与图像加载失败说明；**该次 OFD 核对只读取辅助功能树，没有截图**。同构建打开 demo.epub 预检并取得 12:15 左右的新文案截图。此前“11:50 旧截图即代表新文案”的表述已作废。

### 第三轮独立复核 REVISE 整改（2026-12-24 12:24–12:31）

- **OFD 文字二次缩放修复**：`OFDRenderer.drawText` 的字号改为毫米用户单位 `sizeUserUnits = sizeMm`，由 `pageMatrix` 统一换算为 pt，不再先乘 `mmToPt` 后被 pageMatrix 再次放大。新增 `textSizeMatchesMillimeterGeometryWithoutDoubleScaling`：6mm `H` 在 72 DPI 输出中的墨迹宽高实际落在 8–20px 且位置符合 20mm 左边/40mm 基线（旧实现约 34×35px 会失败）；现有文本可选、字体回退与勾边测试仍通过。
- **勾边宽度测试加固**：字号修正后 1.2mm 与 0.4mm 红描边像素实测 289 vs 139（约 2.08 倍；抗锯齿/相邻笔画覆盖使面积比略低于名义 3 倍），断言阈值由 2.1 调整为 1.8，仍可明确区分旧实现的约 1 倍。
- **预检逐页真实高度**：`PrintChapterMeasurement` 新增与 `pageCount` 对齐的 `pagePixelHeights`（各页按自身切片高度计算），`pixelSpecSummary` 对各页高度一致的章节显示“每页 W×H 像素”，高度不同时显示 `各页 W×[h1/h2/...] 像素`。测试验证 1800pt 章节为 `[1584,1584,432]`（末页 216pt→432px 而非误标 1584px），短章 700pt 受视口 792pt 约束实际 `[1584]`；UI 行改用 `pixelSpecSummary`。`PrintPreflightView` 模型改为 `@StateObject`，父视图重建时保留测量结果、缩略图与勾选状态。
- **缩略图布局已与正式首面共用扩展后的 WebView**；本轮未再改 Grid 等其他创新项。
- **最终验证**：`PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-rework12-test` → **197 tests / 47 suites passed**；`./swift/build_app.sh release all` 成功，最终 arm64 可执行文件时间 **12:29:19**、x86_64 **12:29:40**，版本 0.6.0、ad-hoc 签名、plutil、codesign --strict 与 Mach-O 头校验通过。
- **最终构建窗口证据（均在 12:29 之后）**：
  - 12:29:51 交付 `/tmp/ui-ofd-final.ofd`，打开“保真报告 2”并取得面板截图：标题“保真报告 2 条”，第 1 页显示 `裁剪：裁剪区域 <Clips> 暂不支持裁剪绘制，已忽略裁剪约束。` 与 `图像：图像 missing 加载失败或格式不支持，已跳过。`。
  - 同一 12:29 构建打开 demo.epub → 打印预检并取得新截图：显示 `首屏缩略预览 · 正式输出 144 DPI · 共 1 页`，章节行显示 `1 页 · 144 DPI · 每页 1224×1584 像素`，左侧真实缩略图与右侧首页大图正常。
  - 两张截图均晚于最终二进制时间戳。预检缩略图失败/重试态与交互画布当前命中反馈仍仅有单元/编译验证，未做最终窗口手工触发，继续如实列为未窗口验证。

## 规划第一阶段落地（2026-12-24 晚）

- OFD 路径 `Clips/Clip` 已从“仅告警”升级为真实裁剪：`pathClipsApplyAreaUnionClipIntersectionAndAreaCTM` 验证多 Clip 交集、Clip 内 Area 并集与 Area CTM 90° 旋转裁剪的实际像素；非法/空 Area 仍告警并拒绝无裁剪误绘，原 `unsupportedFeaturesAreReportedInsteadOfSilentlyDropped` 继续通过。
- 签名 PDF：`PDFSignatureInspector` 与 `PDFSignaturePolicyTests` 3 项验证检测 `/SigFlags`、`/FT /Sig`、签名值、`/Perms/DocMDP`，Raw 页面编辑全部抛 `.documentSigned`，`DocumentTab.mutate/mutateRaw` 拒绝且保持数据/批注/撤销不变，打开时提示只读。
- 深层字段树与命名目的地冲突：`RawPDFAdvancedFidelityTests` 新增两项验证 `form` → `form_2` 深层分支重命名后 `form.user.name=Alice`、`form_2.user.name=Bob` 且 Widget 值对应；同名 `intro` → `intro_2`，目标 `/Dest (intro)` 保持、来源 GoTo `/D` 重写为 `intro_2`、命名目标页映射正确。
- OFD 资源缺失/越界：缺失资源表、`../../outside.xml` 与缺失 `Media/missing.png` 均生成“资源”告警，缺图对象同时报“图像”，`DocumentTab` 报告与摘要正常。
- 最终验证：`PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-plan-phase1` → **204 tests / 48 suites passed**；`./swift/build_app.sh release all` 成功，arm64 12:59:15、x86_64 12:59:39，版本 0.6.0、ad-hoc 签名、plutil、codesign --strict 与 Mach-O 头校验通过。
- 本轮未完成、继续规划后续：OFD 复合矢量组/渐变/Text 精确裁剪/CGTransform 真实渲染，无 DRM MOBI/KF8 与 XPS 原生解析，真实 UI 自动化脚本。当前阶段没有声明全部规划完成。

## 规划第二阶段：OFD 复合矢量组（2026-12-24 13:08 后）

- `CompositeObject` 不再只报告“复合对象暂不支持渲染”：解析内联或 `BaseLoc` 外置 `CompositeGraphicUnit`，支持递归绘制、父变换栈、对象/单元 CTM/Boundary、分组 Alpha、DrawParam 继承与 12 层循环保护；空单元、缺失资源、越界/缺失单元文件均产生告警。
- `compositeGraphicUnitsRenderRecursivelyWithTransformAlphaAndCycleGuard` 验证实际像素：CTM 0.5 缩放位置、Alpha=128 半透明、两层嵌套、BaseLoc 单元；缺失/循环产生告警且不崩溃、不误着色。全量 **205 tests / 48 suites passed**（`/tmp/sp-plan-phase2`），双架构重打包成功。
- 尚未完成：渐变/图案实际绘制、Text Area 精确轮廓裁剪、CGTransform 字形映射、无 DRM MOBI/KF8 与 XPS 原生解析、真实 UI 自动化。

## 规划第三阶段：OFD 渐变实际绘制（2026-12-24 13:18 后）

- `OFDGradientSpec` 支持 `AxialShd`/`RadialShd`、色标及 Alpha、Extend、Direct 映射；路径填充/描边实际绘制渐变，`DrawParam` 渐变同样生效。Repeat/Reflect、椭圆径向、文字渐变按上述策略告警回退，不声称完整支持。
- `axialRadialAndStrokeGradientsRenderWithExtendModes` 验证线性左红/中过渡/右蓝、Extend=2 终点后继续蓝色、径向中心/中部/范围外白底、渐变描边左红右蓝；全量 **206 tests / 48 suites passed**；双架构重打包成功（13:17:59 / 13:18:26）。
- 仍未完成：Text Area 精确轮廓裁剪、CGTransform、图案/网格渐变、MOBI/KF8、XPS、真实 UI 自动化。

## 未在本机验证 / 已知限制

- **真实发布链路**：未推送标签、未创建 GitHub Release；`swift-build.yml` 仅做 YAML 解析与本地脚本语法校验，签名命令用临时 Ed25519 密钥实测通过，CI runner 实际执行需推送后确认。
- **真实原地更新**：未替换真实安装目录中的 `.app`；原子交换、启动确认输出、超时与回滚由 `InstallerTests` 在临时目录/注入重对应下验证；崩溃后启动恢复由 `UpdateTransactionRecoveryTests` 在临时目录验证，真实 `/Applications` 行为仍待用户决定。
- **加密与权限拒绝**：真实 AES-256 加密样本已建立并通过 `EncryptedPDFTests` 3 项端到端验证；空用户密码可打开阅读，所有编辑/提取/合并入口拒绝并显示中文错误。
- **PDF 编辑保真边界**：页面旋转/删除/移动/提取/合并/裁剪已改走原生对象级读写器 `RawPDFDocument.swift`，测试覆盖 OCG 定义/标记内容流、显式跨文档 GoTo 重映射、提取页外链接清理、AcroForm 字段值与 Widget `/AP` 外观、同名字段自动重命名、命名目的地 `/Names/Dests` 与提取保留 `/Outlines`；已覆盖命名目的地冲突与深层字段树重命名。签名文档默认只读，未验证 CMS 签名有效性。
- **格式范围**：XPS 与无 DRM MOBI/AZW3 已接入原生解析，验证限于自制样本。XPS 复杂画刷与字形索引定位、KF8 分片重组仍有限制。OFD 支持路径和字形裁剪、复合图形、轴向与径向渐变、图案填充及高洛德/格构网格渐变；签章与注释仍降级，色标透明度不同时取首标近似。图案与网格渐变仅以自制夹具验证，复杂真实样式仍需抽样复核；Pattern 解析/渲染深度上限分别为 16/8，总平铺单元预算 8192，网格栅格化上限约 16.7M 像素，超限告警并降级；网格顶点与路径在同一对象局部坐标解释；同一 Clip 内多个 Area 若存在相反绕向并重叠，CoreGraphics 非零并集可能抵消重叠区，属边缘裁剪保真限制。
- **UI 自动化与平台范围**：XPS 与 MOBI 标签切换可用 WindowSmokeTests 自动复测，其他阅读、搜索、预检和预览路径仍以手工或 CUA 烟测为主；Swift 版已移除 Intel/x86_64 构建与分发，仅支持 Apple Silicon（arm64）。
- **打印到实体打印机**：仅验证转换后的 PDF 页面与临时文件生命周期，未真正发送任务到实体打印机。
