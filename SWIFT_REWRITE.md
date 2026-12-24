# SmartPDF Pro Swift 重写与后续完善文档

> 本文档面向在 macOS 上继续完善 SmartPDF Pro Swift 版的开发者。  
> 基准提交：`4162cdf`（分支 `swift-rewrite-0.6.0`，`master` 同指针）。  
> 产品版本：`0.6.0`。SwiftPM tools 版本：`5.9`。CI 实际工具链：`Swift 6.1.2`。  
> 文档中的路径均相对仓库根目录 `repo/`。

---

## 1. 结论与当前状态

> **当前状态（2026-12-24 晚更新）**：本节至第 11 章保留重写初期的架构说明；与下文第 16 章冲突之处，**以第 16 章和源码/测试为准**。历史基线之后已补齐更新安装回滚、OFD 原生解析、非 PDF 打印、Skim 保真、对象级页面编辑、真正后台渲染与双层 LRU、设置/日志、书签/全文搜索、离线规则与事务恢复。

SmartPDF Pro 已从 Rust/egui 主线切换为 SwiftUI + AppKit 实现。Swift 版不是一次性复刻 Rust 版所有能力，而是先完成可构建、可测试、可打包、核心 PDF 阅读与编辑闭环，再逐步补齐与 Rust 版的行为对等。

当前已经确认：

- Swift 源码位于 `swift/`，原 Rust 源码及 Rust 构建/发布流程原样保留作重构参考，本次不修改 Rust。
- **架构变更：Swift 版仅支持 Apple Silicon（arm64）。** 不再构建或分发 Intel 版 Swift 应用，更新服务只识别 `SmartPDF-Pro-Swift-macOS-arm64.zip`，安装校验拒绝非 arm64 可执行文件。Rust 版仍按原配置保留自己的架构支持。
- 本地验证环境为 macOS + Command Line Tools 的 Swift Testing；`./swift/run_tests.sh` 在无 XCTest 的 CLT 环境自动加载测试宏插件，在完整 Xcode 环境使用 `swift test`。
- 全量自动化：`SMARTPDF_WINDOW_TESTS=1 PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3` 最新为 **296 项测试 / 52 个套件通过**（含真实 WKWebView 打印、预检、EPUB 离线规则实测）。
- Swift 版 `.app` / zip 由 `./swift/build_app.sh release arm64` 生成：版本 `0.6.0`，仅含 arm64 Mach-O；`plutil` 与 `codesign --verify --strict` 通过；Swift 专用发布资产为 `SmartPDF-Pro-Swift-macOS-arm64.zip`。下文历史记录中的 Intel / 双架构条目已不再适用。
- 真实窗口烟测（arm64）：主窗口、默认后台阅读 `demo.pdf`、全文搜索高亮与跳页、书签侧栏、OFD 保真报告跳转、EPUB 阅读、打印预检测量与缩略预览/打印预览均已实际核对；详细记录见 `QA_CHECKLIST.md`。
- 独立只读复测（全新上下文）曾给出限定范围 `PASS`；随后独立复核给出 `REVISE`，指出 OFD 对裁剪/渐变/签章等静默漏报、GRAY/颜色 Alpha 与勾边线宽偏差、文档残留过期状态及最终窗口证据不同步。本轮已完成对应整改并等待最新独立复审判定。
- 历史 CI 记录：早期曾推送 master、运行 `swift-build.yml` 并通过构建；**仍未创建 `swift-v*` 标签、未发布 GitHub Release、未真实替换 `/Applications` 中的已安装应用**。真实发布/原地升级需用户明确决定。

当前已知边界（以第 16 章与 QA 清单为准）：

- XPS 原生解析 OPC 包并重绘为 PDF；不支持 VisualBrush、OpacityMask，Indices 按 Unicode 近似。MOBI/AZW/AZW3 支持无 DRM 未压缩、PalmDOC 及 HUFF/CDIC 正文，部分组合书回退旧版正文；未实现完整 KF8 分片重组。以上验证使用自制夹具。
- OFD 支持文本（含填充/勾边、颜色级 Alpha）、路径（含填描边、弧线、GRAY/RGB/CMYK）、图片、模板/图层/多文档体；路径 `Clips/Clip` 实现 Area 并集、Clip 交集与 Area CTM 真实裁剪（Text Area 使用 CoreText 实际字形轮廓，无可用轮廓时告警并跳过区域）；`CompositeObject` 支持引用内联/`BaseLoc` 外置 `CompositeGraphicUnit` 并递归绘制（CTM、Boundary、对象/单元 Alpha、父变换栈、最多 12 层循环保护）。路径填充/描边支持 Direct 线性/径向渐变、Extend 延伸与颜色 Alpha（椭圆径向支持离心率和旋转；文字渐变使用矢量轮廓填充与描边，不保留可搜索文本；Repeat/Reflect 按轴长或半径差与 MapUnit 展开，估算超过 4096 个色标或参数无效时按 Direct 近似，色标透明度不一致时取首个色标，降级时告警）。图案填充（Pattern/CellContent：Width/Height、XStep/YStep、四种植换方式、RelativeTo=Object/Page、CTM、Alpha、多层嵌套与总平铺预算）与网格渐变（GouraudShd 的 EdgeFlag 0/1/2、BackColor/Extend；LaGouraudShd 的 VerticesPerRow 规则网格，顶点与路径共用对象局部坐标）已实现，平铺、嵌套与栅格化设安全上限，超限或非法输入降级告警；未支持的复杂渐变、签名/签章、注释/批注、未知图元/资源组、不支持颜色空间、资源表缺失/越界与无法解析的 CGTransform 映射（内嵌字体已支持等量、多对一及一对多映射，两端均多于一个的非等量簇仍回退）不宣称已支持，由解析/渲染审计逐页或全文档列入「保真报告」。
- 原始对象级编辑支持 OCG、显式 GoTo、AcroForm 终端字段/外观、完整限定名的深层字段树冲突分支重命名、命名目的地同名冲突后缀与来源链接重写、提取保留大纲；检测 AcroForm/SigFlags/签名字段/DocMDP 的签名 PDF 默认拒绝编辑与批注并显示只读提示。常规另存副本保留签名原始字节；显式确认后可将页面正文重绘到全新的未签名 PDF，不保留表单、批注、书签和链接，不覆盖既有文件。未做 CMS 验签或字段计算脚本重写。
- 真实 GitHub 发布、真实 `/Applications` 原地替换、实体打印机出纸、Intel 实机启动未在本机验证。

---

## 2. 技术选型与架构原则

### 2.1 当前技术栈

| 层 | 选型 | 说明 |
| --- | --- | --- |
| UI | SwiftUI | 主窗口、标签栏、状态栏、面板、菜单命令 |
| 原生桥接 | AppKit / NSViewRepresentable | `PDFView` 精确交互、后台位图页面条、`NSPrintOperation`、`NSOpenPanel`、`NSOutlineView` 书签、报告/预检面板 |
| PDF 默认内核 | CoreGraphics `CGPDFDocument` + 每文档后台队列 | 无批注页用 `getDrawingTransform` 在后台光栅化，正文/缩略图双层 LRU；`getDrawingTransform` 正确覆盖四向 `/Rotate` |
| PDF 交互/合成 | PDFKit | 文字选择、链接/批注/裁剪精确交互；带批注页面主线程合成外观并缓存 |
| PDF 保真编辑 | 原生 `RawPDFDocument` 对象读写器 | 解析 xref 表/流、对象流、Flate/PNG 预测；保留 OCG 标记内容、GoTo、表单字段/外观、命名目的地、大纲 |
| 图片/CBZ/SVG | AppKit + CoreGraphics + ZIP 解包 | CBZ/图片转 PDF 页，SVG 转原生 PDFPage |
| EPUB | `XMLParser` + `WKWebView` | 解析 spine/目录/NCX，完整章节导航；解析前 `WKContentRuleList` 离线阻断远程资源 |
| FB2 | 原生 `FB2Parser` + `WKWebView` | MIME 白名单/转义/CSP，生成安全 HTML 并缓存 |
| OFD | `XMLParser` + CoreGraphics/CoreText | 原生 OFD/Content XML、模板、资源、路径/文字/图片，按页结构化保真报告 |
| XPS/MOBI/AZW3 | XPSReader / MOBIReader | OPC 页面转 PDF；无 DRM 电子书转离线 HTML |
| 打印 | WebKit 逐页图块快照 + PDF 写入 | 每页 144 DPI 预算；打印预检测量页数/DPI并给首页缩略图，章节可勾选 |
| 安全校验 | CryptoKit + `/usr/bin/ssh-keygen` + 显式 URLSession 下载代理 | SHA-256、Ed25519、256MB 中途限流、Swift 专用资产/重定向白名单、arm64 架构校验（拒绝 Intel） |
| 构建/CI | SwiftPM + shell 脚本 + GitHub Actions | `build_app.sh` 仅构建 arm64 并生成 Swift 专用签名发布资产 |

### 2.2 设计原则

1. **PDF 主路径优先**：PDF 是当前唯一完整支持批注、页面管理、打印和保存的文档类型。
2. **系统框架优先**：能用 PDFKit/AppKit 实现的能力不再引入第三方交互库。
3. **UI 与状态分离**：SwiftUI 视图读取 `DocumentStore` / `DocumentTab`，状态集中在 `ObservableObject`。
4. **所有 PDF 变更走快照式撤销**：批注/撤销重做走 `DocumentTab.mutate`；页面旋转/删除/移动/合并/提取/裁剪走原始字节级 `mutateRaw`，保持对象级保真并进入同一撤销栈。
5. **安全边界明确**：更新只从 `swift-v*` 正式发布列车选版，校验大小、SHA-256 和发布者签名；显式 `URLSessionDownloadTask` 上报进度/中途限流/重定向白名单；原子交换、首帧确认与失败回滚、事务日志恢复均已实现。
6. **Rust 版作为行为参考**：遇到“原版怎么做”的问题，优先查 `src/` 与 `README.md` 的原 Rust 行为描述。

---

## 3. 工程结构与模块地图

### 3.1 顶层文件

```text
repo/
├── README.md
├── SWIFT_REWRITE.md              # 本文档
├── Cargo.toml                    # 原 Rust 版配置，保留作参考
├── src/                          # 原 Rust 源码，保留作参考
├── packaging/                    # 原 Rust 打包与签名资源
├── .github/workflows/
│   ├── build-macos.yml           # Rust 版 CI 与 Release
│   └── swift-build.yml           # Swift 版构建验证 CI
└── swift/
    ├── Package.swift
    ├── Info.plist
    ├── build_app.sh
    ├── Sources/SmartPDFPro/
    └── Tests/SmartPDFProTests/
```

### 3.2 `swift/` 源码地图

| 文件 | 职责 | 当前状态 |
| --- | --- | --- |
| `Package.swift` | SwiftPM 包定义，macOS 13+，可执行目标 + 测试目标 | 已验证 |
| `Info.plist` | bundle id、版本、文档类型、UTI 声明 | 已验证；OFD 声明为 Owner 并已原生解析渲染 |
| `build_app.sh` | 构建、图标必需性校验、组装 `.app`、ad-hoc 签名、Swift 专用 zip | 已验证；资产名 `SmartPDF-Pro-Swift-macOS-<arch>.zip` |
| `Sources/SmartPDFPro/Resources/VERSION` | 产品版本单一来源 0.6.0 | 构建与 CI 校验一致 |
| `SmartPDFProApp.swift` / `AppDelegate.swift` | SwiftUI 入口、DocumentStore、命令行/Finder 打开、首帧确认 arm、退出保护、自动检查 | 已实现 |
| `AppCommands.swift` | 菜单命令与快捷键（查找、书签、打印预检、精确交互等） | 已实现 |
| `Models/DocumentModels.swift` | 文档类型、标签、撤销栈、`mutate`/`mutateRaw`、搜索/书签/保真状态 | 已实现并有测试 |
| `Models/PageGeometry.swift` / `SkimAnnotation.swift` | 页尺寸/缩放钳制、批注中间模型 | 已实现 |
| `Services/DocumentService.swift` / `DocumentArchive.swift` | 格式路由、原生 ZIP 解包、OFD/EPUB/FB2/CBZ/SVG 打开、保真报告 | 已实现 |
| `Services/BackgroundPageRenderer.swift` / `RenderCache.swift` / `PageRenderer.swift` | 每文档后台 CG 光栅化、正文/缩略图双层 LRU、请求对账与去重 | 已实现并有像素/缓存测试 |
| `Services/AnnotatedPageRenderer.swift` | 带批注页主线程 PDFKit 合成缓存（键含修订号） | 已实现并有像素测试 |
| `Views/BackgroundPDFReaderView.swift` | 默认虚拟化页面条、预取、滚动同步、搜索高亮、链接叠层 | 已实现并有真实窗口烟测 |
| `Services/RawPDFDocument.swift` | 原生 PDF 对象解析/克隆/汇编（xref、对象流、Flate、PNG 预测） | 已实现并有 OCG/GoTo/表单/大纲测试 |
| `Services/PageEditService.swift` | PDFKit 兼容 API + Raw 对象级页面编辑 API | 已实现；高级结构边界见 §1/§16 |
| `Services/PDFOutlineService.swift` / `Views/BookmarkOutlineView.swift` | PDF 大纲解析、活动章节、侧栏导航 | 已实现并有测试 |
| `Services/PDFSearchService.swift` / `Views/SearchPanelView.swift` | 全文搜索（大小写/整词/片段/上限）、面板与选择 | 已实现并有测试及真实窗口烟测 |
| `Services/SkimImporter.swift` / `AnnotationWriter.swift` | 真实归档 UID、RTF/RTFD、多笔画/四边形、写回、回复清理 | 已实现并有自报告/预览/导入测试 |
| `Services/PrintConversionService.swift` / `WebPrintRenderer.swift` / `PrintingService.swift` | 非 PDF 打印、每页预算、进度取消、预检缩略图与预览 | 已实现并有真实 WebKit/窗口测试 |
| `Views/PrintPreflightView.swift` | 章节页数/DPI/像素、真实首页缩略图与大图、勾选打印 | 已实现并有真实窗口烟测 |
| `Services/OFDModels.swift` / `OFDParser.swift` / `OFDRenderer.swift` | 原生 OFD 解析/渲染、文字勾边、逐页保真告警 | 已实现；高级特性降级均进入保真报告 |
| `Services/EPUBLibrary.swift` / `Views/EPUBReaderView.swift` | EPUB 解析、全章节离线阅读、解析前资源规则 | 已实现并有真实 WebKit 测试 |
| `Services/FB2Parser.swift` / `Views/FB2ReaderView.swift` | FB2 解析、MIME 白名单/CSP/转义、HTML 缓存 | 已实现并有安全/缓存测试 |
| `Views/SkimImportPreviewView.swift` / `FidelityReportView.swift` | 导入前叠层/差异勾选、按页保真报告面板 | 已实现并有模型/文档/窗口测试 |
| `Services/UpdateService.swift` / `UpdateInstaller.swift` / `LaunchConfirmation.swift` / `LaunchConfirmationProbe.swift` | Swift 列车更新、显式下载任务、验签、原子安装、回滚、事务恢复与首帧确认 | 已实现并有传输/安装/恢复测试；真实发布未执行 |
| `Services/Preferences.swift` / `AppLogger.swift` / `Views/SettingsView.swift` / `UpdateView.swift` | 设置、偏好、并发安全日志、更新 UI | 已实现 |
| `Views/PDFCanvasView.swift` / `ThumbnailsView.swift` / `PageManagerView.swift` / `AnnotationPanel.swift` / `PresentationPageView.swift` | 精确交互画布、缩略图、页面管理、批注列表、演示 | 已实现；默认后台阅读另有独立视图 |
| `Services/XPSReader.swift`、`Services/MOBIReader.swift` | XPS 页面绘制、无 DRM MOBI 解析 | 以自制包和正文记录验证，不代表完整 KF8 支持 |
| `Tests/SmartPDFProTests/` | 多格式/渲染/缓存/传输/安装/编辑/安全/界面模型测试 | 最新 296 项 / 52 套件通过（含真实 WebKit 套件） |

---

## 4. 当前实现路径

### 4.1 启动

1. `SmartPDFProApp` 作为 `@main` 入口。
2. 创建 `DocumentStore` 并注入环境。
3. `WindowGroup` 显示 `ContentView`，最小窗口 900×620。
4. `AppDelegate` 在启动后解析命令行参数，过滤存在且受支持的路径，发送 `.smartPDFOpenFiles` 通知。
5. `ContentView` 监听通知，调用 `DocumentStore.open(urls:)`。
6. Finder 双击文档经 `application(_:open:)` 走同一通知路径。

### 4.2 打开文档

入口：`DocumentStore.open(urls:)` → `DocumentService.makeTab(for:)`

按扩展名路由：

| 扩展名 | Swift 当前行为 |
| --- | --- |
| `.pdf` | 读取全量数据；后台 `CGPDFDocument` 默认阅读 + PDFKit 交互/批注合成；原始对象级编辑用于页面操作 |
| 图片 | 原生 `NSImage` → `PDFPage(image:)` → 单页 PDF；AFV/HEIC 等由 ImageIO 解码 |
| `.cbz` / `.zip` | 原生安全 ZIP（STORED/DEFLATE、CRC、大小/数目/路径穿越防护）解包，图片按自然序转 PDF 页 |
| `.svg` | 原生解码为位图再转 `PDFPage`；失败时回退提示，不走远程资源 |
| `.epub` | 原生安全 ZIP 解包，`XMLParser` 解析 container/OPF/spine/NCX/导航目录，全部章节由禁用 JS 的 `WKWebView` 离线阅读并保存阅读位置 |
| `.fb2` / `.fb2.zip` | 原生 `FB2Parser` 解析元数据/章节/二进制图片，生成经 MIME 白名单、属性转义与 CSP 保护的 HTML 并缓存 |
| `.ofd` | 原生安全 ZIP 解包 + `OFDParser`/`OFDRenderer` 渲染为 PDF；支持文本（含勾边）、路径、图片、模板/图层/多文档体与保真报告 |
| `.xps` / `.mobi` / `.azw*` | XPS 经原生解析生成 PDF；无 DRM MOBI/AZW/AZW3 提取为离线 HTML，未实现完整 KF8 分片重组 |
| 其他 | 不被 `DocumentKind.isSupported` 接受 |

同一路径重复打开会激活已有标签，不重复创建。最近文件用 `UserDefaults`，key 为 `SmartPDFPro.RecentFiles`，上限 10 条。

### 4.3 主视图与渲染

- 默认阅读区是 `BackgroundPDFReaderView`：AppKit `NSScrollView` + 虚拟化 `PDFPageStripDocumentView`，只绘制可见页。
- 无批注页由 `BackgroundRenderingCoordinator` 的每文档串行 worker 在后台用 `CGPDFDocument` 光栅化，`getDrawingTransform(.cropBox…)` 正确处理 `/Rotate` 0/90/180/270°、cropBox 原点与翻转；结果进入 `ContentPageStore` 的正文层 LRU（20M 像素 / 16 项）。
- 缩略图使用独立 `ThumbnailStore`/缩略图层 LRU（4M 像素 / 16 项）；缓存键包含文档 UUID、层、页码、旋转、页尺寸与目标像素档位；`generations` 防止过期回填。
- 带批注页面由 `AnnotatedPageRenderer` 在主线程用 PDFKit 合成含 `/AP` 外观的页面并缓存，缓存键含文档修订号；撤销/编辑后自动失效。
- Retina 渲染档位最高 4px/pt、正文单页上限 1200 万像素；预取按剩余像素预算优先可见页/邻页。
- 默认位图视图支持：统一页宽/实际大小/自定义缩放、单页/连续、搜索命中原位高亮（当前命中橙框、其它命中淡黄）、URI/GoTo 链接点击叠层、旋转页命中映射；滚动中心页同步 `currentPageIndex`。
- 文字选择/复制、批注绘制、裁剪及精确链接交互切换到 `PDFCanvasView`（`PDFKit`），退出后回到后台位图路径。

### 4.4 批注

工具由 `AnnotationTool` 定义：

- `none`
- `highlight`
- `underline`
- `strike`
- `note`
- `square`
- `ink`
- `text`

交互路径：

1. 用户从菜单或状态栏选择工具。
2. `AnnotatablePDFView.mouseDown/mouseDragged/mouseUp` 根据工具分流。
3. `AnnotationWriter` 创建 PDFKit annotation。
4. 所有修改通过 `tab.mutate { ... }` 包住，进入撤销栈。

当前能力：

- 便笺：点击放置。
- 矩形/文本框：拖拽创建。
- 画笔：收集拖拽点，生成 `PDFAnnotationInk`。
- 高亮/下划线/删除线：利用 `PDFView.currentSelection`，在 `mouseUp` 后创建。
- 批注面板：列出所有页批注，支持前往、修改 contents、删除。

当前能力与边界：

- 文字标记按 PDFKit `selectionsByLine()` 逐行生成四边形/标记，不再使用整块外接矩形。
- 批注可撤销/重做，支持打印标志、颜色/线宽/内容编辑；Skim 导入的回复引用在删除主批注时清理 IRT/RT/Popup/Parent。
- 复杂 PDF 表单逻辑与签名编辑仍不支持。

### 4.5 Skim 导入

路径：

```text
菜单「批注 → 导入 Skim 批注…」
→ NSOpenPanel(.skim)
→ SkimImporter.report(from:)
→ SkimImportPreviewView（逐条勾选 + 原位叠层预览 + 差异报告）
→ 校验后 tab.mutate { AnnotationWriter.importSkim }
```

当前支持：

- 真实 `NSKeyedArchiver`（`CFKeyedArchiverUID` 解引用）与手写 plist。
- `Note`/`Text`、`Square`、`Highlight`、`Underline`、`StrikeOut`、`Ink`、`FreeText`。
- 扁平 RTF 与 RTFD（按头部 `rtf`/`rtfd` 解码，清理 `U+FFFC`）；纯文本正文。
- 1/2 分量灰度/灰度+alpha 与 RGB/RGBA 颜色。
- 多笔画 Ink、逐行四边形（兼容旧/新 Skim 顺序并归一化为 PDF 锯齿顺序）、旋转页原始坐标直接映射。
- 导入前页数/页面尺寸/几何校验；报告成功、跳过、不支持类型、无效几何条目；叠层预览仅显示选中项。
- 打印标志与标题/正文写入 PDFKit annotation。

仍有限制：未知/第三方 Skim 私有类型会跳过；附件本身不嵌入 PDF（仅保留正文/占位清理），复杂表格富文本样式在 PDFKit 批注文本中可能简化。

### 4.6 页面管理

`PageManagerView` 提供：

- 多选页面
- 旋转 90°
- 删除页面，至少保留一页
- 提取为 PDF
- 合并 PDF 到末尾
- 裁剪指定页

裁剪流程：

1. 在页面管理面板选择一页并点击“裁剪指定页”。
2. 面板关闭，`tab.cropPageIndex` 被设置。
3. `ContentView` 显示裁剪提示。
4. 主阅读路径自动切到精确交互画布，用户拖框。
5. `PDFCanvasView.mouseUp` 经 `DocumentTab.mutateRaw` 调用 `PageEditService.cropRaw`，用原始对象级编辑设置新 `/CropBox` 并进入撤销栈。
6. 清除 `cropPageIndex` 与提示；失败时保留中文错误提示。

当前实现与边界：

- 旋转/删除/移动/合并/提取/裁剪界面走 `PageEditService` 的 Raw 数据 API（`RawPDFDocument` 对象级克隆），不经过 PDFKit 压平重写。
- 保留目录级 OCG `/OCProperties`（OCG 名称、ON/OFF/Order/AS 等默认配置）、`/OC` 标记内容流、显式跨文档 GoTo 目的页重映射、AcroForm 字段值与 Widget `/AP` 外观、命名目的地与提取后的书签大纲；同名字段合并自动重命名。
- 删除/提取会移除指向被删/未提取页的显式 GoTo 链接；批注回复链与 RT 一并清理。
- 边界：字段计算脚本/事件动作、签名 PDF 编辑（已检测并拒绝）与自动剥离签名、冷门过滤器/畸形 xref 仍不支持；加密与签名文档均明确拒绝编辑。

### 4.7 撤销与重做

`DocumentTab` 维护：

- `undoStack: [Data]`
- `redoStack: [Data]`
- `savedSnapshot: Data?`

每次 `mutate`：

1. 保存当前 `pdfDocument.dataRepresentation()`。
2. 执行修改。
3. 追加到 undo 栈，上限 100。
4. 清空 redo 栈。
5. 清缩略图缓存。
6. 刷新 `isDirty`。

撤销/重做用整份 PDF 数据快照重建 `PDFDocument`。

优点：实现简单、语义一致、Skim 整批导入天然算一次修改。

缺点：大文档每步都序列化整份 PDF，内存和耗时较高。

### 4.8 保存与打印

- `⇧⌘S` 另存 PDF 副本；另存不改变原文档撤销栈/`isDirty`。
- PDF `⌘P` 调用 `PDFDocument.printOperation`（页面适配、自动旋转）；自建预览窗口用 `PDFView`。
- 非 PDF（EPUB/FB2 等）打印：`WebPrintRenderer` 用离线 `WKWebView` 按每页图块截图（不整章降采样）、正文每页 612×792pt @144 DPI、按像素预算输出 PDF；`PrintingService` 有转换进度、取消与临时文件清理。
- 打印预检：`WebPrintRenderer.measure` 不生成整页，只测量各章高度、预计页数、DPI/像素并抓取真实首屏缩略图（PNG）；`PrintPreflightView` 展示章节缩略图/大图预览，允许勾选章节后再预览/打印。
- 预览窗口关闭（红色按钮或关闭命令）即清理临时 PDF；打印操作与转换互斥并由更新安装阻止中途退出。

### 4.9 更新检查与安装

`UpdateService` 当前流程：

1. 请求仓库 Releases 列表（`/releases?per_page=100`），由 `selectSwiftRelease` 过滤 `swift-v*` 稳定版并选择最高版本，忽略 Rust `v*` 与 draft/prerelease。
2. 查找 Swift 专用资产 `SmartPDF-Pro-Swift-macOS-<arch>.zip` 与 `.sig`。
3. 校验资产大小/摘要格式；显式 `URLSessionDownloadTask` + `ArchiveDownloadDelegate` 驱动实时进度、256MB 中途限流取消、HTTPS 重定向白名单（github.com/.github.com/.githubusercontent.com）。
4. 校验 SHA-256 与大小，调用 `/usr/bin/ssh-keygen -Y verify` 验证 Ed25519 签名；暂存临时包并在替换/失败后清理。
5. `UpdateInstaller` 校验 ZIP 中央目录/路径/符号链接/大小、解包后身份/版本/签名/架构（仅接受 arm64，拒绝 Intel 与 32 位二进制），通过 `renamex_np(RENAME_SWAP)` 原子交换安装。
6. 旧实例拉起新版并等待 stdout `SmartPDF-ready-<version>`；新版主窗口真实绘制首帧且仍可见后由 `LaunchConfirmation` 输出单次确认，超时/错误/退出则换回旧版；支持启动失败回滚与不可回滚时保留备份路径。
7. 安装事务日志 `.smartpdf-transaction.json` 记录目标/版本/状态；首帧确认回调调用 `recoverInterruptedInstallations`，确认版本一致清理暂存目录，版本不符保留备份与日志供人工恢复；生产路径启动前清理仅本用户/0700/带标记的中断残留。
8. 早期同名问题已修正：Swift 资产名独立、CI 发布流程只签名/发布 Swift 资产；真正的 GitHub Release 创建与真实 `/Applications` 替换尚未在本机执行。

---

## 5. 已实现菜单与快捷键

| 菜单/动作 | 快捷键 | 当前实现 |
| --- | --- | --- |
| 打开 | ⌘O | 已实现 |
| 最近打开 | 无 | 已实现，含清除 |
| 撤销 | ⌘Z | 已实现 |
| 重做 | ⇧⌘Z | 已实现 |
| 关闭当前文档 | ⌘W | 已实现 |
| 打印 | ⌘P | 已实现 |
| 打印预览 | ⌥⌘P | 已实现 |
| 打印预检 | 无（非 PDF 状态栏按钮） | 已实现：页数/DPI/首页缩略图/章节选择 |
| 全文查找 | ⌘F | 已实现；⌘G / ⇧⌘G 下一处/上一处 |
| 书签侧栏 | ⌥⌘B | 已实现；⌥⌘] / ⌥⌘[ 下一/上一书签 |
| 保真报告 | 状态栏/视图菜单 | 已实现：按页分类并跳转 |
| 关闭打印预览 | 无 | 已实现 |
| 另存为 PDF 副本 | ⇧⌘S | 已实现 |
| 管理页面 | 无 | 已实现 |
| 下一页/上一页 | ↓ / ↑ | 已实现 |
| 首页/末页 | Home / End | 已实现 |
| 显示模式 | 无 | 已实现 |
| 统一页宽 | 无 | 已实现 |
| 适应宽度 | 无 | 已实现 |
| 实际大小 | ⌘0 | 已实现 |
| 放大/缩小 | ⌘+ / ⌘− | 已实现 |
| 缩放预设 | 无 | 50%–200% |
| 演示模式 | F5 | 通过本地键盘监听实现，菜单项本身未标注快捷键 |
| 精确交互（文字/链接） | 视图菜单/状态栏 | 已实现：切换到 PDFKit 文字选择/批注画布，默认后台视图已支持链接点击与搜索高亮 |
| 批注面板 | 无 | 已实现 |
| 复制选中文字 | 无 | 已实现 |
| 批注工具 | 无 | 8 种工具 |
| 导入 Skim 批注 | 无 | 已实现：导入前原位叠层预览与差异报告，可逐条勾选 |
| 检查更新 | 无 | 已实现 |
| PageUp/PageDown | PageUp/PageDown | 已实现 |
| 演示模式导航 | ←/→/↑/↓/空格/Home/End | 已实现 |
| 退出演示 | Esc / ⌘/ | 已实现 |

---

## 6. 重点完善清单（单独列出）

> 以下 P0/P1/P2 为 2026-12 重写初期的需求背景；“当前/基线时”均指当时状态，逐项落地与验证结果见第 16 章。
> 优先级含义：  
> P0 = 发布前必须处理，否则可能导致错误升级、错误声明或用户数据风险。  
> P1 = 与 Rust 版核心行为对齐，建议尽快补齐。  
> P2 = 体验、测试覆盖、工程化 polish，可按反馈排期。

### P0-1 修复更新包命名冲突，并实现 Swift 版安装/回滚链路

**为什么重要**

基线时（已解决）`build_app.sh` 和 `UpdateService.findInstallable` 都使用 `SmartPDF-Pro-macOS-<arch>.zip`，与 Rust 版资产相同会导致错误升级；现已改为 Swift 专用资产并隔离发布列车。

此外基线时只做到“检查 + 下载 + 验签”；现已补齐显式下载任务进度/限流取消、原子替换、首帧确认、失败回滚、事务日志恢复与更新日志。

**涉及文件**

- `swift/build_app.sh`
- `swift/Sources/SmartPDFPro/Services/UpdateService.swift`
- `swift/Sources/SmartPDFPro/Views/UpdateView.swift`
- `.github/workflows/swift-build.yml`
- 新增 `swift/Sources/SmartPDFPro/Services/UpdateInstaller.swift`
- 新增日志模块，例如 `swift/Sources/SmartPDFPro/Services/AppLogger.swift`

**实现要点**

1. 把 Swift 发布资产改为独立名称，例如：
   - `SmartPDF-Pro-Swift-macOS-arm64.zip`（仅 Apple Silicon；Intel 资产已停用）
2. `UpdateService.findInstallable` 只匹配 arm64 新名称，忽略 Intel 资产。
3. Swift 版 CI 在 tag 发布时用 `SMARTPDF_UPDATE_KEY` 生成 `.sig`，并验证签名。
4. 下载改为流式，支持进度、取消、256MB 上限。
5. 解压时防路径穿越、限制文件数、限制符号链接范围。
6. 安装前校验 bundle id、可执行名、版本、架构和签名。
7. 使用原子交换替换 `.app`，保留旧版备份。
8. 新版启动后通过 Unix socket 或临时文件确认启动，45 秒超时。
9. 启动失败自动回滚，失败时提示备份路径。
10. 写更新日志到 `~/Library/Logs/SmartPDF Pro/update.log`。

**验收标准**

- Swift 应用只下载 Swift 发布包，不会匹配 Rust 包。
- 篡改包即使 SHA-256 匹配，只要签名不匹配就拒绝安装。
- 下载过程有进度条并可取消。
- 正常升级成功。
- 人为制造新版启动失败，可以自动回滚到旧版。
- 回滚失败时显示备份路径。
- 日志可被用户找到并包含关键步骤。

---

### P0-2 修正 OFD 等格式的能力声明

**为什么重要**

基线时（已解决）`Info.plist` 把 OFD 声明为 `Owner`，但 `DocumentService` 只交给 `QLPreviewView`。现已实现原生 OFD 解析/渲染并保留 Owner 声明；XPS/MOBI 已接入原生解析，声明为备用处理器。

**涉及文件**

- `swift/Info.plist`
- `swift/Sources/SmartPDFPro/Services/DocumentService.swift`
- `swift/Sources/SmartPDFPro/Views/QuickLookView.swift`
- `README.md`

**实现要点**

短期：

1. 将 OFD 的 `LSHandlerRank` 从 `Owner` 降为 `Alternate`。
2. 在 README 中明确 Swift 版 OFD 只做尽力预览或暂不支持。
3. 对 XPS/MOBI 的未支持内容提示具体降级原因，拒绝受 DRM 保护的电子书。

中期：

1. 为 OFD 引入原生解析渲染。可选方案：
   - 移植 `ofd-core` 的关键解析逻辑到 Swift；
   - 将 Rust `ofd-core` 编成静态库，由 Swift 通过 C ABI 桥接；
   - 开发一个轻量 OFD → PDF 转换器，再由 PDFKit 阅读。
2. 实现页尺寸从毫米到 pt 的换算，异常尺寸回退 A4。
3. 实现多文档体页序拼接。
4. 为 OFD 增加翻页、缩放、打印回归样本。

**验收标准**

- 如果仍不支持 OFD，Info.plist 不再声明为默认处理器。
- 如果用户打开 OFD，得到明确且准确的提示。
- 如果实现原生 OFD，至少能打开样本、渲染、翻页、打印，页尺寸符合预期。

---

### P0-3 发布前补 macOS UI 烟测

**为什么重要**

基线时 CI 仅验证构建和单元测试，没有启动 `.app`。后续已做真实窗口烟测并记录在 `QA_CHECKLIST.md`；CI 尚无自动 UI 测试阶段。

**涉及文件**

- 新增 `swift/Tests/UITests/` 或手工 QA 清单
- `.github/workflows/swift-build.yml`
- 新增 `QA_CHECKLIST.md`（如果需要）

**实现要点**

先建立手工烟测清单，稳定后再转 XCTest UI 测试。至少覆盖：

1. 启动应用。
2. 打开 PDF。
3. 翻页、缩放、单页/连续切换。
4. 添加高亮、便笺、矩形、画笔、文本框。
5. 删除和修改批注。
6. 撤销/重做。
7. 页面旋转、删除、提取、合并、裁剪。
8. 另存 PDF 副本。
9. 打印面板和打印预览。
10. 打开 CBZ/EPUB/图片。
11. 检查更新面板。
12. 关闭未保存标签时的确认。
13. 退出时未保存确认。

**验收标准**

- 每项有明确通过/失败记录。
- 发现的问题写入 issue 或 TODO。
- 发布前最后一次 CI 构建产物与烟测产物版本一致。

---

### P1-1 非 PDF 打印转换

**为什么重要**

基线时 Swift 版对非 PDF 直接提示不支持；现已由 `WebPrintRenderer` 逐页图块渲染、像素预算、进度取消、打印预检（页数/DPI/首页缩略图/勾选）与 `PrintingService` 输出 PDF 并预览/打印。

**涉及文件**

- `swift/Sources/SmartPDFPro/Services/PrintingService.swift`
- `swift/Sources/SmartPDFPro/Views/ContentView.swift`
- `swift/Sources/SmartPDFPro/Services/DocumentService.swift`

**实现要点**

1. 为非 PDF 文档抽象一个“可打印页”接口。
2. 将每页渲染为位图，再生成临时 PDF。
3. 保留每页原始 pt 尺寸。
4. 加像素预算：单边不超过 8192px，总像素不超过 1600 万。
5. 状态栏显示转换进度和取消按钮。
6. 打印完成后删除临时 PDF。

**验收标准**

- EPUB/CBZ 可打印。
- 打印页数与原文档页数一致。
- 超大页面不会 OOM。
- 转换过程可取消。

---

### P1-2 Skim 导入保真

**为什么重要**

基线时 Swift 版会丢失富文本、多笔手绘连成一条线、旋转页定位不准。现已支持真实归档 UID、RTF/RTFD、多笔画、四向四边形/旋转页、自报告与导入前叠层预览/勾选。

**涉及文件**

- `swift/Sources/SmartPDFPro/Services/SkimImporter.swift`
- `swift/Sources/SmartPDFPro/Services/AnnotationWriter.swift`
- `swift/Sources/SmartPDFPro/Models/SkimAnnotation.swift`

**实现要点**

1. `SkimAnnotation` 增加 quads、strokes、原始坐标、旋转矩阵等字段。
2. 支持 RTF/RTFD：`NSAttributedString(data:options:documentType:)`。
3.  Ink 按 `pointLists` 逐笔画创建多个 `NSBezierPath`，不要拍平。
4. 处理 quad 几何，按行创建 markup annotation。
5. 导入前校验目标 PDF 页数和页面尺寸。
6. 对旋转页做坐标转换。
7. 保持整批导入为一次撤销。

**验收标准**

- 含多笔画的 Skim 文件导入后形状正确。
- 含 RTF 正文的便笺导入后文本可读。
- 旋转页导入位置正确。
- 页数或尺寸不匹配时给出明确提示。
- 一次撤销可完整回退。

---

### P1-3 页面编辑保真

**为什么重要**

基线时 `PageManagerView` 直接使用 PDFKit 插入、删除页面；现已改走 `RawPDFDocument` 对象级保真编辑，处理 OCG、显式 GoTo、表单外观、命名目的地、大纲与回复链。

**涉及文件**

- `swift/Sources/SmartPDFPro/Views/PageManagerView.swift`
- `swift/Sources/SmartPDFPro/Services/DocumentService.swift`
- 新增 `swift/Sources/SmartPDFPro/Services/PageEditService.swift`

**实现要点**

1. 提取页面时保留页面资源和表单外观。
2. 合并 PDF 时处理目标/链接坐标变换。
3. 删除页面时清理指向已删页的批注回复。
4. 保留 OCG 图层状态。
5. 加密或受保护 PDF 合并前做权限检查。
6. 给复杂 PDF 准备专门测试样本。

**验收标准**

- 含表单、链接、图层、批注回复的 PDF 经合并/删除/提取后仍正确显示。
- 删除页后不出现悬空回复。
- 合并后链接仍指向正确位置。
- 加密/受保护 PDF 被拒绝且提示明确。

---

### P1-4 真正后台渲染与双层 LRU 缓存

**为什么重要**

基线时缩略图在主线程渲染、只按条数淘汰；现为正文/缩略图每文档串行后台 worker + 双层 LRU（条数与像素预算）、generation 对账、去重、优先级与预算感知预取。

**涉及文件**

- `swift/Sources/SmartPDFPro/Services/PageRenderer.swift`
- `swift/Sources/SmartPDFPro/Views/ThumbnailsView.swift`

**实现要点**

1. 每文档建立独立渲染队列。
2. 后台持有可跨线程使用的文档副本，例如基于 `CGPDFDocument` 或图片快照。
3. 正文与缩略图层分开缓存。
4. 缓存键包含页码和缩放档位。
5. 双层 LRU：每层次数上限 + 像素预算。
6. 渲染结果按请求 id 对账，过期结果丢弃。
7. 连续滚动时优先渲染视线中心页。

**验收标准**

- 500 页 PDF 连续滚动无明显主线程阻塞。
- 缩略图不会挤占正文缓存。
- 缓存总量受像素预算约束。
- 快速翻页后不会显示旧页缩略图。

---

### P1-5 EPUB/FB2 阅读能力

**为什么重要**

基线时 EPUB 只显示 spine 首章、FB2 直接塞进 WebView；现支持完整 spine/目录/NCX/阅读位置，FB2 原生解析安全 HTML 并缓存，EPUB 解析前离线规则阻断远程资源。

**涉及文件**

- `swift/Sources/SmartPDFPro/Services/DocumentService.swift`
- `swift/Sources/SmartPDFPro/Views/WebView.swift`
- 新增 `swift/Sources/SmartPDFPro/Views/EPUBReaderView.swift`

**实现要点**

1. 解析完整 spine。
2. 提供章节列表和跳转。
3. 正确解析 OPF manifest 路径。
4. 处理 CSS、图片和相对路径资源权限。
5. FB2 使用 XML 解析后生成 HTML 或原生文本视图，不要直接显示 XML 原文。
6. 支持翻页和阅读位置保存。

**验收标准**

- 多章 EPUB 可以阅读全部章节。
- 章节跳转可用。
- 图片与 CSS 正常加载。
- FB2 文本可读且排版基本合理。

---

### P1-6 设置、偏好与日志体系

**为什么重要**

基线时 Swift 版只有最近文件的 UserDefaults；现已实现 `Preferences`、`SettingsView`（⌘,）、启动检查开关、忽略版本、界面字体选择与并发安全 `AppLogger`。

**涉及文件**

- `swift/Sources/SmartPDFPro/AppCommands.swift`
- `swift/Sources/SmartPDFPro/Services/UpdateService.swift`
- 新增 `swift/Sources/SmartPDFPro/Views/SettingsView.swift`
- 新增 `swift/Sources/SmartPDFPro/Services/Preferences.swift`
- 新增 `swift/Sources/SmartPDFPro/Services/AppLogger.swift`

**实现要点**

1. 添加 `⌘,` 设置窗口。
2. 设置项至少包含：
   - 启动时检查更新
   - 允许在线安装
   - 忽略指定版本
   - UI 字体
3. 用 UserDefaults 持久化。
4. 启动时按偏好执行一次检查。
5. 使用 `os_log` 或文件日志。
6. 更新日志路径与 Rust 版一致或明确改名。

**验收标准**

- 关闭启动检查后重启不会请求 GitHub。
- 忽略版本后不再提示该版本。
- 字体选择后界面生效且重启保持。
- 关键错误和成功步骤可在日志中查到。

---

### P1-7 扩充测试覆盖

**为什么重要**

基线时仅 6 个纯逻辑测试；现已扩充到 296 项 / 52 套件，覆盖真实 WebKit、HTTP 传输、对象级编辑、安全夹具与界面模型。

**涉及文件**

- `swift/Tests/SmartPDFProTests/CoreLogicTests.swift`
- 新增多个测试文件
- `samples/`

**建议测试**

1. PDF 打开、页数、页尺寸。
2. 批注创建、修改、删除、撤销、重做。
3. Skim 解析与导入。
4. 页面旋转、删除、提取、合并。
5. EPUB spine 解析。
6. 更新 release 筛选、资产匹配、版本忽略。
7. 缩略图缓存键和失效。
8. 打印转换预算计算。

**验收标准**

- 核心路径各有至少一个测试。
- CI 中 `swift test` 覆盖这些测试。
- 新增测试使用小体积样本，避免拖慢 CI。

---

### P2-1 统一版本号来源

当前：

- 产品版本：`0.6.0`
- `Package.swift` tools：`5.9`
- CI 实际 Swift：`6.1.2`
- `UpdateService` 默认值：`0.6.0`
- `Info.plist`：`0.6.0`
- Rust `Cargo.toml`：`0.5.3`

建议：

1. 明确 `0.6.0` 是产品版本，不是 Swift 工具链版本。
2. 用单一配置文件或构建脚本生成 `Info.plist` 版本和 Swift 常量。
3. CI 增加版本一致性断言。
4. README 区分产品版本和工具链版本。

---

### P2-2 批注几何与回复关系

1. 使用 `selectionsByLine` 或逐行 rect 创建高亮/下划线/删除线。
2. 批注创建时设置打印标志。
3. 删除批注时清理 IRT/RT/Popup/Parent 引用。
4. 校验几何有效性，拒绝 NaN、退化矩形、单点笔画。

---

### P2-3 Swift 版签名发布 CI

基线时 `swift-build.yml` 只构建验证；现已增加仅 `swift-v*` tag 触发的签名发布 job，与 Rust 列车隔离（真实发布尚未执行）。

建议新增 tag 触发流程：

1. 构建 arm64 zip。
2. 使用 `SMARTPDF_UPDATE_KEY` 生成 `.sig`。
3. 验证签名。
4. 发布到 GitHub Release。
5. 资产名使用 Swift 专用命名。
6. 更新 `RELEASE_NOTES` 或单独的 Swift release notes。

---

### P2-4 文档与代码一致性清理

基线时 README 前半段已改成 Swift，但架构描述仍易被误认为 Rust 项目；现已按 Swift 当前实现重写功能列表、技术栈与边界，本文档历史章节也已标注基线。

建议：

1. 将 README 中 Rust 架构说明移到“原 Rust 实现参考”章节。
2. 在 Swift 章节明确当前限制，不要沿用 Rust 版 ✅ 功能清单。
3. 在 README 顶部链接本文档。
4. 删除或改写“OFD 支持 ✅”等不符合 Swift 版现状的描述。

---

## 7. 功能对照矩阵

> 2026-12-24 晚按实际源码、测试与真实窗口烟测更新；历史基线差异见第 16 章。

| 能力 | Rust 版 | Swift 版当前 | 说明 |
| --- | --- | --- | --- |
| PDF 阅读 / 批注 / 页面编辑 | 已实现 | 已实现 | 默认后台 CG + 正文 LRU；带批注页 PDFKit 合成；精确交互 PDFKit |
| PDF 保真编辑 | MuPDF/对象级 | 已实现（原始对象级） | 旋转/删除/移动/提取/合并/裁剪经 `RawPDFDocument`；OCG、显式 GoTo、AcroForm、命名目的地、大纲有测试 |
| 书签大纲 / 全文搜索 | 已实现 | 已实现 | 书签侧栏、上一/下一书签；⌘F/⌘G，后台位图与交互画布均显示命中高亮 |
| OFD 原生解析与渲染 | 已实现 | 已实现 | 文本/路径/图片/模板/图层/多文档体；文字勾边、复合填描边；复杂渐变/签名/复合矢量组仍降级并报告 |
| EPUB / FB2 / CBZ / 图片 / SVG | 已实现 | 已实现 | EPUB 全章节与阅读位置、解析前离线规则；FB2 原生解析、MIME/CSP/HTML 缓存；SVG 原生转页 |
| XPS / MOBI / AZW3 | 已实现/XPS | XPS 转 PDF，无 DRM MOBI 转 HTML | 复杂画刷、KF8 分片重组仍有限制 |
| 七类批注 + 文本/FreeText、回复链、打印标志 | 已实现 | 已实现 | 逐行四边形、Ink 多笔画、IRT/RT/Popup/Parent 清理 |
| Skim 导入 | 高保真 | 已实现（带导入前预览） | 真实 NSKeyedArchiver UID、RTF/RTFD、四向坐标、自报告/差异、勾选；未知私有类型跳过 |
| 非 PDF 打印 / 预检 | 已实现 | 已实现 | 每页 144 DPI 预算、真实 WebKit 分页、进度取消、首页缩略预览与章节选择 |
| 后台渲染 / 双层 LRU / 虚拟化 | 已实现 | 已实现 | 每文档串行 worker、generation 对账、去重、优先级、预算感知预取、Retina 到 4px/pt |
| 打印预览 / 临时文件清理 | 系统/自建 | 已实现 | PDFKit 预览、非 PDF 自建预览窗口、关闭红色按钮即清理 |
| 更新检查 / 下载 / 验签 | 已实现 | 已实现 | Swift 发布列车筛选、实时进度/256MB 限流/重定向白名单、Ed25519 |
| 更新安装 / 回滚 / 首帧确认 | 已实现 | 已实现 | 原子交换、arm64 架构校验（拒绝 Intel）、首帧可见确认、失败回滚、事务日志恢复；真实 `/Applications` 未替换 |
| 设置窗口 / 自动检查 / 忽略版本 / 日志 | 已实现 | 已实现 | `SettingsView`、`Preferences`、`AppLogger` 并发安全 |
| arm64 打包 / 签名发布 CI | 已实现 | 流程已实现 | 本地 arm64 打包/signing 脚本与 CI `swift-release` job 已写；真实 `swift-v*` tag/Release 未推送执行 |

---

## 8. 构建、测试与本地验证

### 8.1 环境要求

- macOS 13 或更高
- Xcode 15 或更高，能安装 Swift 5.9+ 工具链
- Xcode Command Line Tools
- 当前 CI 实测 Swift 6.1.2，可正常工作

### 8.2 常用命令

```bash
cd /path/to/SmartPDFPro/repo

# 构建
swift build --package-path swift

# 运行
swift run --package-path swift

# 测试
swift test --package-path swift

# 构建 Apple Silicon（arm64）.app 与 zip
./swift/build_app.sh release arm64

# 打开本地产物
open "dist/swift/arm64/SmartPDF Pro.app"
```

### 8.3 本机验证清单

在 macOS 上拿到构建产物后建议按顺序检查：

```bash
plutil -lint "dist/swift/arm64/SmartPDF Pro.app/Contents/Info.plist"
codesign --verify --strict --verbose=2 "dist/swift/arm64/SmartPDF Pro.app"
```

然后手动检查：

1. 应用能启动，不弹崩坏提示。
2. 菜单栏中文正常。
3. 打开 `samples/demo.pdf`。
4. 翻页与缩放正常。
5. 缩略图正常生成。
6. 批注工具可用。
7. 批注面板可打开。
8. 页面管理可打开。
9. 更新面板可打开。
10. 打印面板能弹出。
11. 关闭未保存标签有确认。
12. 退出未保存有确认。

---

## 9. CI 与发布说明

### 9.1 当前 Swift CI

macOS Release 全部本地构建，GitHub Actions 不再自动构建或发布 macOS 应用：

- GitHub 仓库已删除 `.github/workflows/swift-build.yml` 和 `build-macos.yml`，并在 GitHub 停用对应的残余工作流；不再有 macOS 构建、自动 Release 或标签触发的发布任务。旧 `swift-rewrite-0.6.0` 分支（仍带旧触发器且无独有提交）已删除；标签和已上传的 Release 资产保留。
- 本地流程：校验 VERSION/Info.plist 一致性（`Resources/VERSION` 单一来源）、`SMARTPDF_WINDOW_TESTS=1 PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 6`、`./swift/build_app.sh release arm64`、校验仅 arm64、版本/图标/`plutil`/`codesign --verify --strict` 与 ZIP 完整性。
- 维护者确认本地包后再手动创建或更新 GitHub Release 并上传 ZIP、`.sha256`。需要应用内自动更新时，在本机使用 `SMARTPDF_UPDATE_KEY` 的 Ed25519 专用私钥生成 `.zip.sig` 并用内置公钥验证；私钥不入库、不上传。无签名包仅供手动下载。
- 桌面烟测与全文/协议测试均在本机执行并记录在 `QA_CHECKLIST.md`；历史上由 GitHub Actions 触发的构建仅作变更记录，不再沿用为发布入口。

### 9.2 发布前建议流程

1. 确认 `VERSION` 与 Info.plist 一致（当前 0.6.0），更新变更记录。
2. Apple Silicon 实机执行 `PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3` 和 `./swift/build_app.sh release arm64`。
3. 用最终 `.app` 做 `QA_CHECKLIST.md` 的界面烟测。
4. 由维护者在本地使用与 `Resources/update-signers` 配对的 `SMARTPDF_UPDATE_KEY` 对最终 ZIP 签名并验证（禁止将私钥提交、上传或写入工作流）；没有签名时仅作为手动下载包上传。
5. 由仓库维护者明确决定创建 `swift-v<version>` tag，并在 GitHub Release 页面上传本地校验过的 ZIP、可选 `.zip.sig` 与校验和。不再触发 GitHub Actions 的 macOS 构建或发布。
6. 用旧版本实机验证更新下载、安装、首帧确认与回滚；真实替换 `/Applications` 属不可逆操作，需要明确授权与备份。

---

## 10. 已知风险与技术债

### 10.1 更新发布链路（流程已隔离，真实发布未执行）

资产名已隔离为 `SmartPDF-Pro-Swift-macOS-<arch>.zip`（+ `.sig`）；更新器按 `swift-v*` 列车筛选并限制 GitHub HTTPS 重定向域名。剩余风险是：真实 `swift-v*` Release 与真实 `/Applications` 原地替换尚未在本机执行，需真实环境验收。

### 10.2 能力声明与剩余格式边界

OFD 已原生解析并有 `Owner` 声明、保真报告；XPS 与无 DRM MOBI/AZW3 已有原生解析路径，验证限于自制夹具。OFD 支持复合矢量单元、轴向/径向渐变、图案填充与高洛德/格构网格渐变；签章与注释仍降级报告。

### 10.3 线程安全边界

默认后台渲染使用每文档 `CGPDFDocument` 数据副本，不跨线程使用 PDFKit 对象；批注页仅主线程用 PDFKit 合成，缩略图/正文缓存由 NSLock 保护。新增路径需继续遵守此边界。

### 10.4 全量快照撤销

撤销栈仍保存完整 PDF 原始字节快照（最多 100 项且总字节上限 128MB）。大文档多次编辑有内存/序列化成本；长期可改操作级历史。

### 10.5 文档维护

README、本文档与 QA 清单按日期追加验证记录，历史条目保留作审计轨迹；发生冲突时以最新章节与源码/测试为准。

### 10.6 外部命令依赖

仍依赖系统 `/usr/bin/unzip`（安装包解压）、`/usr/bin/ssh-keygen`（Ed25519 验签）、`/usr/bin/codesign`、`/bin/ps` 等；应用内 ZIP 解析/解压为原生实现。已对安装、签名、错误路径做校验与提示。

### 10.7 UI 自动化与真机矩阵

真实窗口烟测已在 arm64 与解锁期间执行主要路径；尚未实现独立 UI 自动化脚本/CI UI 阶段，Intel 实机、实体打印机与真实原地更新仍需目标环境验证；GitHub Release 由本地校验包人工上传。

---

## 11. 建议工作顺序（历史基线，已完成项见第 16 章）

### 阶段 A：发布安全

目标：让 Swift 版可以被安全发布或被明确声明为预览版。

1. P0-1 更新包命名与安装链路
2. P0-2 OFD/格式声明修正
3. P0-3 macOS UI 烟测
4. P2-4 README 与文档一致性清理

### 阶段 B：核心行为对齐

目标：让常用工作流接近 Rust 版。

1. P1-1 非 PDF 打印
2. P1-2 Skim 保真
3. P1-3 页面编辑保真
4. P1-7 扩充测试覆盖

### 阶段 C：性能与多格式

目标：提升大文档与多格式体验。

1. P1-4 后台渲染与 LRU
2. P1-5 EPUB/FB2
3. P2-2 批注几何与回复关系

### 阶段 D：产品化

目标：长期维护和发布。

1. P1-6 设置、偏好与日志
2. P2-1 版本号统一
3. P2-3 Swift 签名发布 CI
4. 构建可信度面板或关于页

---

## 12. 开发约定

1. 新功能优先放在 `Services/` 或 `Models/`，避免继续把逻辑堆到 `Views/`。
2. 所有修改 PDF 内容的操作都要经过 `DocumentTab.mutate`。
3. 新增状态应放 `ObservableObject`，避免在视图里保存业务状态。
4. 与 PDFKit 交互时，先确认真实 API 签名；本项目已经踩过多次签名差异。
5. 任何新增构建脚本文件需要设置可执行位。
6. 任何新增资源不能放在 SwiftPM 的 `Resources/Info.plist` 位置；SwiftPM 禁止 `Info.plist` 作为顶层资源文件。
7. 发布相关资产名必须带 Swift 标识，避免与 Rust 版冲突。
8. CI 失败时先读 `gh run view <id> --log-failed`，不要凭猜测改代码。
9. 提交前运行 `swift test --package-path swift`。
10. 大改动优先在 macOS 本地跑一次，不要只依赖静态检查。

---

## 13. 附录：关键命令

```bash
# 查看当前分支与提交
git status --short --branch
git log --oneline -10

# 查看远端分支
git ls-remote origin refs/heads/master refs/heads/swift-rewrite-0.6.0

# 触发 Swift CI
gh workflow run swift-build.yml --ref master

# 查看最近 CI
gh run list --workflow swift-build.yml --branch master --limit 5

# 跟踪某个 CI
gh run watch <run-id> --exit-status --interval 10

# 查看失败日志
gh run view <run-id> --log-failed

# 查看 CI artifacts
gh api repos/small32/SmartPDF-Pro/actions/runs/<run-id>/artifacts
```

---

## 14. 附录：当前验证证据

> 2026-12-24 晚更新（重写初期基线记录见第 16.1 节历史条目）。

- 分支：`master`；工作区包含本轮及此前未提交的 Swift 改造改动（尚未提交或推送）。
- 本地全量自动化：`PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-plan-phase3` → `Test run with 206 tests in 48 suites passed`（含真实 WebKit 打印/预检、EPUB 解析前规则与本地 HTTP 下载传输、OFD 静默特性/裁剪/GRAY/Alpha/勾边宽度/6mm 绝对几何、预检逐页高度与失败态）。
- 构建产物：`./swift/build_app.sh release all` 成功，arm64 与 x86_64 两个 `.app` 与 Swift 专用 zip；版本 0.6.0、`plutil` 与 `codesign --verify --strict` 通过、Mach-O 头分别为 arm64/x86_64。
- 真实窗口烟测（arm64，最新构建）：主窗口、默认后台阅读 `demo.pdf`、搜索 `brotli` 当前/其它命中高亮与跳页、书签侧栏、OFD 保真报告跳转、EPUB 阅读、打印预检测量/首页缩略图与大图预览、`打印预览 — demo.epub` 窗口；详见 `QA_CHECKLIST.md`。
- 独立复核历史：全新上下文审查者曾对早期 191 项快照给出限定范围 PASS（不含真实发布、原地替换与 UI 交互）；2026-12-24 晚后续独立复核给出 REVISE（OFD `Clips/Clip`、GRAY、颜色 Alpha、勾边线宽、文档残留及窗口证据不同步），本轮据此修复并等待最终裁决。
- 尚未验证：真实 `swift-v*` GitHub Release 发布、真实 `/Applications` 原地升级、Intel 实机启动、实体打印机出纸。

---

## 15. 最后提醒

这份文档描述的是“当前代码状态”和“下一阶段需要做什么”，不是承诺所有 Rust 能力已经完全复刻。继续开发时，请以实际源码、CI 日志和 macOS 运行结果为准。若文档与代码冲突，优先更新代码验证结果，再同步修正本文档。

---

## 16. 后续落地状态（2026-12-24 更新）

上文第 1–15 章保留 `4162cdf` 基准时的现场记录。此后按第 6 章清单完成了以下原生改造，代码与验证以仓库现状为准：

| 文档项 | 落地内容 | 主要文件 |
| --- | --- | --- |
| P0-1 | Swift 专用资产 `SmartPDF-Pro-Swift-macOS-<arch>.zip`，拒绝 Rust 同名包；流式下载、SHA-256/Ed25519 验签、bundle 校验、原子交换、启动确认与 45 秒超时回滚、失败备份路径、更新日志 | `Services/UpdateService.swift`、`UpdateInstaller.swift`、`AppLogger.swift`、`Views/UpdateView.swift` |
| P0-2 | 原生 OFD 解析与渲染（多文档体、模板、文本/路径/图片、mm→pt、A4 回退），`Info.plist` 恢复 `Owner` | `Services/OFDParser.swift`、`OFDRenderer.swift`、`OFDModels.swift`、`DocumentService.swift` |
| P0-3 | 本机真实启动新版 `.app` 完成 PDF / EPUB / OFD 烟测；双架构打包、版本、`plutil`、`codesign --strict` 校验通过 | `swift/build_app.sh`、`.github/workflows/swift-build.yml` |
| P1-1 | 位图逐页转 PDF、8192px/1600 万像素预算、进度与取消状态机、临时目录统一清理 | `Services/PrintConversionService.swift`、`WebPrintRenderer.swift`、`PrintingService.swift` |
| P1-2 / P2-2 | Skim 归档与 plist 双格式、RTF/RTFD、逐笔画 Ink、逐行四边形、旋转页坐标转换、导入前页数/尺寸校验、逐行 markup、打印标志、删除回复链清理 | `Models/SkimAnnotation.swift`、`Services/SkimImporter.swift`、`AnnotationWriter.swift`、`Views/AnnotationPanel.swift` |
| P1-3 | 页面旋转/删除/移动/提取/合并/裁剪集中服务，链接与批注回复清理、权限校验 | `Services/PageEditService.swift`、`Views/PageManagerView.swift` |
| P1-4 | `CGPDFDocument` 后台渲染、双层 LRU（条数与像素预算）、generation 对账与去重；主阅读区虚拟化页面条按可见区预取并从正文层缓存绘制 | `Services/BackgroundPageRenderer.swift`、`RenderCache.swift`、`PageRenderer.swift`、`Views/BackgroundPDFReaderView.swift`、`ThumbnailsView.swift` |
| P1-5 | EPUB 完整 spine 与章节导航/阅读位置持久化、FB2 原生解析与 HTML 转义 | `Services/EPUBLibrary.swift`、`FB2Parser.swift`、`Views/EPUBReaderView.swift`、`FB2ReaderView.swift` |
| P1-6 / P2-1 | 设置窗口（⌘,）、偏好持久化、字体偏好、更新日志；版本单一来源 `Resources/VERSION` 与 CI 一致性断言 | `Services/Preferences.swift`、`Views/SettingsView.swift`、`build_app.sh` |
| P2-3 | 本地 Release 验证后人工上传 Swift 专用资产；如应用内自动更新需要，在本地用 `SMARTPDF_UPDATE_KEY` 生成并验证 `.zip.sig`（GitHub Actions 不再构建或发布 macOS） | `swift/build_app.sh`、GitHub Release |
| P2-4 | README 区分 Swift 现状与 Rust 参考清单 | `README.md` |

测试入口统一为 `./swift/run_tests.sh`（仅 Command Line Tools 环境下自动启用 Swift Testing 宏插件）。

### 16.1 本轮最终验证与遗留边界

- 全量自动化（第四轮独立复核整改后）：166 项测试 / 36 个套件全部通过；设置 `PRINT_WEB_TESTS=1` 时包含 5 项真实 WKWebView 分页实测（含 21 页长章节每页 1224px 清晰度与分带页序验证）。测试覆盖见 `swift/Tests/SmartPDFProTests/`。
- 双架构 release 打包成功；版本 `0.6.0` 在 `Resources/VERSION`、`Info.plist`、两个 `.app` 与 zip 内一致；`plutil` 与 `codesign --verify --strict` 通过。
- 已在真实桌面启动应用并验证 PDF/EPUB/OFD 打开与退出，详见根目录 `QA_CHECKLIST.md`；最终少量 UI 改动后的复测项因桌面锁屏未执行，也在该清单中逐条列出。
- 独立只读审计提出的五项问题已修复：裁剪失败保留错误且不写撤销栈、安装期间禁止退出、图标缺失使构建失败、日志并发加锁、暂存更新包及时清理。
- 独立复核指出的必改项已复现并整改：更新下载成功/失败/取消均复位 `isDownloading`（4 项生命周期测试新增）；Skim 支持真实 `NSKeyedArchiver` 的 `CFKeyedArchiverUID`、扁平 RTFD（清理 U+FFFC）、旋转页按 PDFKit 原始坐标实测落点、删除回复时同步清理 `/RT`。测试夹具已全部改用真实归档/RTFD 生成，不再用整数冒充 UID 或手工注入 `pageRotation`。
- 可选建议中落实了 OFD 降级警告在文档内提示、非 PDF 预览窗口关闭即清理临时 PDF；未实现可恢复的事务日志与导入前差异预览，属后续增强。
- 第二轮复核整改：修正 Intel CPU 类型 `0x01000007`；非 PDF 打印改为逐页图块快照并按页预算光栅化；OFD 填充与描边分别重建路径且无填充色不跳过描边；Skim 四边形采用 Rust 参考的稳定归一化并增加多行高亮像素回归；FB2 图片 MIME 白名单/魔数识别/属性转义并加入 CSP。另把中断暂存清理接入安装生产路径，并修复当前页/邻页缩略图优先级入队。
- 仍未实现的可选建议：跨进程可恢复安装事务日志、Skim 导入前原位预览/差异报告。按 Swift 发布列车筛选与重定向校验已在第三轮完成。
- 仍存在的限制：无 DRM MOBI/AZW3 与 XPS 的原生解析仅用自制夹具验证，复杂表单脚本及签名验证未覆盖；真实在 `/Applications` 中原地更新与 `swift-v*` GitHub Release 发布需在目标环境/推送后验证。以上均不作为已通过项。

### 16.2 第三轮独立复核整改

- 主阅读区默认切换为 `BackgroundPDFReaderView`（`Views/BackgroundPDFReaderView.swift`）：虚拟化页面条只绘制可见页；`PDFReaderLayoutEngine` 计算连续/单页与 fitWidth/actual/custom 布局；`PDFReaderRequestPlanner` 仅请求可见页和上下邻页，按与中心页距离赋优先级并把缩放量化为 0.25 档；`Coordinator` 使用 `ContentPageStore.shared` 的每文档后台队列，从正文层 `RenderCache.document` 取图绘制。文字选择/复制、链接点击通过“精确交互（文字/链接）”开关进入 PDFKit；批注工具和裁剪自动进入，退出后回到后台位图路径。`DocumentTab.renderRevision` 标识内容修订，`usesInteractiveCanvas`/`showsInteractiveCanvas` 管理交互模式。
- 启动确认改为首帧驱动：`Services/LaunchConfirmation.swift` 只负责登记与单次输出；`Views/LaunchConfirmationProbe.swift` 的 NSView 仅在关联窗口可见（`occlusionState.visible`）且完成 `draw` 后，到下一主运行循环确认窗口仍可见才触发。`AppDelegate` 不再在 `applicationDidFinishLaunching` 直接输出。
- 更新器查询 `/releases?per_page=100` 并由 `selectSwiftRelease` 选择最高稳定 `swift-v*`，忽略 Rust `v*`、draft/prerelease；`ArchiveDownloadDelegate` 的 `willPerformHTTPRedirection` 使用正确 `completionHandler` 标签并只放行 GitHub 所属 HTTPS 域。
- 测试新增 `BackgroundReaderTests` 5 项、`LaunchReadinessTests` 3 项、`UpdateReleaseTrainAndRedirectTests` 2 项；全量 152 项 / 34 套件通过（含 5 项真实 WKWebView）。
- 桌面锁屏仍未解除，主阅读新视图与首帧探针的真实窗口时序只有自动化/逻辑测试证据，已列入 `QA_CHECKLIST.md` 待人工复测项。最终改动后已重新执行双架构打包：版本 0.6.0、`plutil` 与 `codesign --verify --strict` 均通过，arm64/x86_64 的 Mach-O CPU 类型分别为 `0x0100000c` / `0x01000007`。

### 16.3 第四轮独立复核整改

- 旋转渲染：`BackgroundPageRenderer` 采用 `CGPDFPage.getDrawingTransform(.cropBox, rect:rotate:preserveAspectRatio:)` 取代手写平移；四象限颜色测试验证四个角度输出完整且方向正确，后台默认主阅读/缩略图/演示同时受益。
- 默认阅读批注：`AnnotatedPageRenderer` 仅对含批注页用 PDFKit 在主线程合成页面+批注外观并按文档修订号缓存；无批注页继续走 `CGPDFDocument` 后台 worker 与正文层 LRU。主阅读集成测试通过渲染位图 RGB 断言验证添加 Square 后红边出现、撤销后消失且后台缓存重新生成。
- Retina 分辨率：`PDFReaderRequestPlanner.maxRenderTier = 4px/pt`，`contentTargetSize` 上限 4，`RenderLayer.document.perPagePixelLimit = 12_000_000`（总预算仍 20_000_000）；预取按总像素预算先满足可见页再接纳邻页。测试覆盖 2x fit-width 的 1530×1980 与 200% 的 2448×3168 真实输出。
- 更新下载：显式 `URLSessionDownloadTask` 真实驱动会话级 delegate 的进度/超限/重定向/完成回调；`UpdateTransportTests` 以本地回环 HTTP 服务器完成生产路径端到端验证。按 Swift 列车筛选与重定向签名修正在前轮已完成并继续通过。
- 页面编辑保真：新增原生 PDF 对象解析/克隆器 `RawPDFDocument.swift`（支持传统 xref 与 xref 流、对象流、Flate 与 PNG 预测），`PageEditService` 新增 Raw API；`PageManagerView`/PDFCanvasView 裁剪改用 `DocumentTab.mutateRaw`。对象级测试验证 OCG `/OCProperties`、`/OC` 标记内容流、Resources/Properties 引用、显式 GoTo 跨文档重映射、提取页外链接清理、AcroForm 字段值/Widget `/AP` 外观以及同文档旋转/移动/裁剪/删除后图层保留与撤销重做原始字节。
- 可选改进：Skim 自报告与灰度色、FB2 HTML 缓存已完成。仍保留边界：EPUB 预请求内容规则、命名目的地/复杂分层表单、跨进程安装事务日志、逐页保真报告与打印预检未实现；桌面仍锁屏，真实窗口视觉与真实更新握手属于待人工复测项。

### 16.4 复核关闭后的继续开发（2026-12-24）

- 新增 PDF 大纲书签：`PDFOutlineService.swift` 解析真实 `PDFDocument.outlineRoot` 层级；`BookmarkOutlineView.swift` 侧栏高亮当前章节、点击跳转；视图菜单/状态栏入口与上一/下一书签快捷键；编辑或原始对象级删除页面后重建书签；`PDFOutlineTests` 3 项通过。
- 新增 OFD 保真报告：渲染告警带页码前缀并结构化为 `FidelityIssue`（分类：复合对象/字体替代/文字勾边/字形变换/图像/页面），打开文档时保存到 `DocumentTab.fidelityIssues`；`FidelityReportView.swift` 按页分组并可跳转；`OFDFidelityReportTests` 2 项通过（含 2 页未内嵌字型 OFD 夹具的完整链路）。
- 测试并行稳定性加固（非产品行为变更）：共享缓存内存警告测试改用独立实例，本地 HTTP 测试 backlog/stop 竞态处理，下载代理统一已取消后的“连接丢失”错误，并行全量 `-j 3` 连续 3 次与 `-j 6` 一次均通过，171 项 / 38 套件。
- 真实桌面：桌面曾短暂解锁，最终 arm64 应用成功启动并出现主窗口与完整菜单栏；在打开文件前重新锁屏，未继续输入或尝试解锁。设置、书签侧栏、保真报告面板、打印状态与更新握手的真实窗口操作仍待人工复测，已在 `QA_CHECKLIST.md` 记录。
- 目前仍未实现的文档可选建议：真实 `/Applications` 原地更新与 `swift-v*` GitHub Release 发布、跨进程可恢复安装事务日志、EPUB 解析前内容规则预阻断、按章打印预检、Skim 导入前原位叠层预览、更复杂的分层表单字段级重命名与签名 PDF 编辑、UI 烟测自动化脚本。

### 16.5 复核关闭后继续补齐能力与验证（2026-12-24 晚）

- EPUB 解析前远程资源阻断：`EPUBOfflineRules` 在 WKWebView 配置中挂载 `WKContentRuleList`，章节加载前必须安装完成；安装失败则不加载任何章节。`EPUBOfflineProtectionTests` 2 项通过（含真实 WebKit 本地/远程/内嵌图片断言）。
- 全文搜索：`PDFSearchService.swift`、`SearchPanelView.swift`，⌘F/⌘G/⇧⌘G；大小写、整词（CJK 边界）、多页排序、片段、选择、结果上限与编辑后失效。`PDFSearchTests` 5 项通过。
- 真实加密 PDF 权限拒绝：内置 AES-256 加密样本，`EncryptedPDFTests` 3 项通过，覆盖所有 Raw 编辑 API、提取/合并来源校验与 `DocumentTab.mutateRaw` 中文错误提示。
- 可恢复更新事务日志：`UpdateInstaller` 事务日志 + `LaunchConfirmation` 首帧回调恢复；版本一致清理、版本不一致保留备份与日志、严格校验所有者/权限/路径/版本。`UpdateTransactionRecoveryTests` 3 项通过。
- 全量 `-j 3`、`-j 6` 均通过（184 项 / 42 套件）；双架构最终打包版本 0.6.0、图标、签名与 Mach-O 头均校验通过。
- 桌面仍锁屏：本轮新增界面（全文搜索面板、书签侧栏、保真报告面板）及真实 `/Applications` 更新、GitHub Release 仍未人工操作，已如实列在 `QA_CHECKLIST.md`。独立复核仍因上游 429 无有效裁决。

### 16.6 最后一批本地可验证能力（2026-12-24 深夜）

- 完整安装事务端到端：`FullInstallFlowTests` 2 项在临时目标上生成真实 ad-hoc 签名、带 AppIcon 的 Universal 应用包，走完解压/身份/签名/架构校验/renamex 交换/事务日志/启动失败回滚；修复 `verifyArchitecture` 对 FAT 通用二进制的比较错误。
- 非 PDF 打印预检：`WebPrintRenderer.measure` + `PrintPreflightView` 先测量章节页数、DPI 与每页像素，再勾选章节打印或预览；`PrintPreflightTests` 真实 WebKit 通过。
- Skim 导入前原位叠层预览与差异报告：`SkimImportReport.issues` 与 `SkimOverlayPageView` 在写入前逐条核对并勾选导入。
- 默认后台阅读链接叠层：`PDFReaderLinkOverlay` 支持 0/90/180/270° 页的 URI/GoTo 点击，不切 PDFKit 画布。
- 对象级高级保真：合并保留 `/Names/Dests` 命名目的地并重映射目标页；AcroForm 同名字段自动重命名并保留 `/V` 与 `/AP`；提取保留 `/Outlines` 大纲。
- 全量 191 项 / 46 套件通过，双架构打包与校验通过；桌面锁屏与独立复核 429 限制未解除，真实 GitHub Release 与 `/Applications` 原地替换未执行。

### 16.7 待开发项处理与界面复测（2026-12-24 晚继续）

- 默认后台阅读路径添加全文搜索命中高亮：`BackgroundPDFReaderView.drawPages` 绘制当前命中橙框、其它命中淡黄，`PDFCanvasView` 同步 `highlightedSelections`；修正 `PDFReaderLinkOverlay.displayTransform` 对 AppKit 翻转视图 y 轴的遗漏，四向 `/Rotate` 坐标精确测试与旋转页高亮像素测试通过。真实窗口 `demo.pdf` 搜索 `brotli` 的截图确认标题当前命中橙框、摘要其它命中淡黄。
- 打印预检扩展：`WebPrintRenderer.measure` 抓取真实首屏 240pt 缩略图 PNG；`PrintPreflightView` 在章节列表显示缩略图，右侧显示大图、标题和 `首屏缩略预览 · 正式输出 144 DPI · 共 N 页`。真实窗口 `demo.epub` 预检显示真实彩色页面缩略图与大图，并成功打开 `打印预览 — demo.epub` 窗口；此前修复的 EPUB/FB2 状态栏“打印预检”按钮复测通过。
- OFD 文字勾边：`TextObject` 支持 `LineWidth`，`drawText` 使用 CoreText 描边属性；白填充红描边测试确认红色描边像素并移除旧的跳过告警。复合矢量对象/复杂渐变/CGTransform 仍是已知降级项，在保真报告中显示。
- 文档清理：`SWIFT_REWRITE.md` 第 1、2、4、7、9、10 章更新为当前实现，历史章节明确标注；`README.md` 与 `QA_CHECKLIST.md` 同步当前状态、能力边界与最新验证计数。
- 验证：`PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-rework10-test` = **194 tests / 47 suites passed**；`./swift/build_app.sh release all` 成功，arm64/x86_64 版本 0.6.0、签名与 Mach-O 头校验通过。
- 仍未开发/未验证：MOBI/AZW3/XPS 原生解析、OFD 复合矢量组/复杂渐变/CGTransform、更深层表单字段树重命名/冲突命名目的地、独立 UI 自动化脚本、真实 `swift-v*` Release 发布与真实 `/Applications` 原地替换（后者需维护者明确授权）。

### 16.8 独立复核 REVISE 整改（2026-12-24 晚续）

- OFD 静默降级：未知页面对象不再静默丢弃；递归特性扫描覆盖渐变/图案/批注注释/签名签章，资源未知组与不支持 ColorSpace 类型产生告警，包内 Signs/Signatures/Annots 数据文件也会报告；分类器与保真面板新增对应分类。测试与真实窗口均确认含这些内容的 OFD 会显示报告（9 条）。
- 预检缩略图失败态：失败 URL 与加载中区分，显示不可用说明与“重试预览”；正常页缩略图仍可用。
- 交互画布搜索反馈：全部命中高亮 + 当前命中选择/滚动到视口，清除时清理，避免覆盖手动选择。
- 文档清理继续：§3.2 模块表、§6 P0/P1 需求背景措辞、§14 验证证据已改为当前真实状态；历史基线仅在明确标注的历史章节保留。
- 验证：194 项 / 47 套件通过，双架构重新打包与签名/Mach-O 校验通过；真实窗口复测默认阅读/搜索、预检缩略图、打印预览和 OFD 新报告分类。

### 16.9 第二轮独立复核 REVISE 整改（2026-12-24 12:00 后）

- OFD 已知对象改为白名单消费内部子元素；`Clips/Clip` 产生“裁剪”告警并说明忽略约束，未知子元素和资源显式告警；容器 `Annots` 不重复计数子 `Annot`。
- `resolveColor` 对 GRAY/RGB/CMYK 大小写不敏感，颜色级 Alpha 与对象 Alpha 合并；文字勾边直线宽百分比按 `LineWidth(mm)/Size(mm)*100` 修复；测试用中性灰/半透明灰与 1.2mm vs 0.4mm 描边像素比例验证。
- 预检缩略图抓取前按测得内容高度扩展 WebView，与正式分页首面走相同布局路径。
- 该阶段文档计数统一为 196 项/47 套件（下一轮增至 197 项/47 套件）；清理“非 PDF 不支持/仅最近文件 UserDefaults/裁剪 setBounds”等旧表述；PASS/REVISE 历史如实呈现。
- 最终构建（12:14:37/12:14:55）已经真实验证：OFD 样本报告 `图像、裁剪` 两条并逐条显示；最终版预检界面树与新截图确认 `首屏缩略预览 · 正式输出 144 DPI · 共 1 页`，配真实缩略图/大图。预检失败态与交互画布当前命中反馈仅单元/编译验证，未做最终窗口手工触发，已如实记录。

### 16.10 第三轮独立复核 REVISE 整改（2026-12-24 12:24 后）

- OFD 文字二次缩放修复：`drawText` 使用毫米用户单位字号，经 `pageMatrix` 一次换算为 pt；新增 6mm `H` 的绝对像素墨迹边界测试（约 12px，旧实现约 34px 会失败）。勾边换算保持 mm/mm 百分比，像素面积比阈值按实测抗锯齿修正为 1.8 倍。
- 预检逐页真实高度：`pagePixelHeights` 记录各页真实输出高度，`pixelSpecSummary` 区分统一页高与末页较短；`@StateObject` 保留预检模型跨越父视图重绘。
- 证据记录校正：明确 12:14 构建只对 OFD 报告读取辅助功能树、未截图；最终 12:29:19/12:29:40 构建重新完成窗口验证并取得两张新截图（12:29 后）——OFD 保真报告（裁剪/图像）与 demo.epub 打印预检（新文案 + `每页 1224×1584 像素` + 真实缩略图/大图）。失败/重试与交互画布搜索反馈仍仅单元/编译验证。
- 全量 197 项 / 47 套件通过，双架构最终产物签名/版本/Mach-O 校验通过。

### 16.11 规划第一阶段落地（2026-12-24 晚）

- **OFD 路径 Clips 实际裁剪**：`OFDModels` 增加 `OFDClip/OFDClipArea/OFDClipPath`，解析 `<Clips><Clip><Area><Path/Text>`；`OFDRenderer.applyClips` 在文字/路径/图片绘制前应用：单 Clip 多 Area 非零并集，多个 Clip 逐级求交，Area/Path CTM 与对象 Boundary/pageMatrix 正确组合；文本 Area 按外接矩形近似并告警，非法/空几何保留降级报告并拒绝无裁剪误绘。新测试验证多 Clip 交集、Area 并集和 Area CTM 90° 旋转裁剪的实际像素；原非法裁剪保真报告测试继续通过。
- **数字签名 PDF 保护**：新增 `PDFSignatureInspector` 检查 `/AcroForm /SigFlags`、字段 `/FT /Sig`、`/V /Type /Sig`、页面批注、`/Perms`（DocMDP/UR3/UR/MR）。`DocumentTab` 与 `PageEditService.validateEditing/validateExtraction` 和所有 Raw API 拒绝签名文档，错误说明“签名会失效、请先移除签名另存未签名副本”；打开时显示只读提示，不改 `renderData`、不新增批注/撤销。新增 3 项测试，含合成签名字段/签名值/DocMDP 夹具。
- **深层 AcroForm 字段树与命名目的地冲突**：合并以完整限定路径收集名称，子树任意冲突时重命名来源分支最高 `/T`（`form.user.name` → `form_2.user.name`），保留字段值与 Widget 共享对象；`/Names/Dests`、`/Names/Destinations` 同名时稳定后缀（`intro` → `intro_2`）并仅重写来源克隆对象的 `/Dest` 与 GoTo `/A /D` 命名引用，目标文档链接不变。新增 2 项回归测试。
- **OFD 资源缺失告警**：资源 XML 缺失、路径越界、读取/解析失败，以及字体/媒体文件缺失、越界、缺 ID 路径均在解析期生成分类告警；渲染阶段缺失 DrawParam、ColorSpace 也会告警。测试覆盖缺失资源表、`../../outside.xml` 越界与缺失媒体文件，报告类别含资源/图像。
- 全量：`PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-plan-phase1` → **204 tests / 48 suites passed**；`./swift/build_app.sh release all` 成功，arm64 12:59:15、x86_64 12:59:39，版本 0.6.0、签名/plutil/Mach-O 校验通过。
- 下一步仍待实施：OFD 复合矢量组/渐变/Text 精确裁剪/CGTransform 真实渲染、无 DRM MOBI/KF8 与 XPS 原生解析、真实 UI 自动化脚本。

### 16.12 规划第二阶段：OFD 复合矢量组实际渲染（2026-12-24 13:08 后）

- `OFDCompositeObject`/`OFDCompositeUnit` 接入 `OFDResources.compositeUnits`；`CompositeObject` 不再直接 `.composite` 跳过，解析 `ResourceID`、Boundary、CTM、Alpha、DrawParam；资源 `CompositeGraphicUnits/CompositeGraphicUnit` 支持内联 `Content/Layer` 或 `BaseLoc` 外置 XML（缺文件/越界/空单元报告告警）。
- `OFDRenderer.drawComposite` 使用父级变换栈递归渲染：子对象局部 CTM/Boundary 后依次应用父复合变换与 pageMatrix；支持对象/单元 CTM、Boundary、分组 Alpha（透明层合成）与 DrawParam 回退；最大嵌套 12 层防止循环引用，缺资源或非法矩阵明确告警。裁剪坐标同步经过父复合变换栈。
- 新增测试 `compositeGraphicUnitsRenderRecursivelyWithTransformAlphaAndCycleGuard`：CTM 0.5 路径缩放定位、Alpha=128 半透明混合、嵌套 Composite(60,60)→unit2(10,10)→路径、BaseLoc 外置单元、缺失 ResourceID 告警、自引用循环深度保护全部通过；原空 `CompositeGraphicUnit` 保真报告断言更新为“复合对象”分类的“不包含可绘制对象”告警。
- 验证：`PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 3 --scratch-path /tmp/sp-plan-phase2` → **205 tests / 48 suites passed**；`./swift/build_app.sh release all` 成功，版本 0.6.0、签名与 plutil 校验通过。文档能力与边界同步；渐变/图案、Text 精确裁剪、CGTransform、MOBI/KF8、XPS 与 UI 自动化仍待后续阶段。

### 16.13 规划第三阶段：OFD 渐变填充/描边（2026-12-24 13:18 后，历史阶段记录）

> 本节及以下更早的阶段条目仅记录当时进度；当前能力以第 1 章与 §16.14 为准。

- `OFDColor` 增加 `gradient: OFDGradientSpec?`；`parseColor` 解析 `<FillColor/StrokeColor>` 下的 `AxialShd`/`RadialShd`、`Segment` 颜色与位置（缺省均匀分布）、Extend、MapType、MapUnit、Start/EndPoint、Start/EndRadius、Eccentricity、Angle。
- `OFDRenderer.drawGradient`：颜色 Alpha 与对象 Alpha 合并；轴向着色用 `CGGradient.drawLinearGradient`，径向用 `drawRadialGradient`；Extend 1 起始延伸、2 结束延伸、3 双向；路径填充以填充路径裁剪后画渐变；渐变描边以 `replacePathWithStrokedPath` + 裁剪后画渐变。`DrawParam` 的渐变 FillColor/StrokeColor 同样生效。
- 降级策略：少于两个色标/非法起止点回退纯色；`MapType=Repeat/Reflect` 告警并按 Direct 绘制；径向 `Eccentricity>0` 告警并按圆形近似；文字渐变等尚无渐变着色能力的路径由 `resolveColor` 取中间色标近似并告警，分类为“渐变”。
- 新增 `axialRadialAndStrokeGradientsRenderWithExtendModes` 像素测试：100mm 线性红→蓝渐变的左/中/右颜色与单调趋势、Extend=2 在终点后继续蓝色、径向中心红→半径中部过渡→半径外白底、4mm 宽渐变描边左红右蓝；Direct 渐变无告警。全量 **206 tests / 48 suites passed**（`/tmp/sp-plan-phase3`）。
- 双架构重新打包：arm64 13:17:59、x86_64 13:18:26，版本 0.6.0，签名/plutil/Mach-O 校验通过。
- 仍未完成（当时状态，已由后续阶段补齐）：Text Area 精确字形轮廓裁剪、CGTransform 字形映射、图案/网格渐变与复杂映射、MOBI/KF8、XPS、真实 UI 自动化。

### 16.14 阶段收尾与当前能力基准（2026-12-24）

- 以第 1 章、`README.md`、`QA_CHECKLIST.md` 与实际源码/测试为准；§16.13 及更早阶段中“仍未完成”的清单均为历史进度，不代表当前边界。
- OFD 已实现：Area 并集与 Clip 交集裁剪、Text Area 字形轮廓裁剪、复合图形单元、等量/多对一/一对多 CGTransform、Direct/Repeat/Reflect 轴向与径向渐变（含椭圆）、文字轮廓渐变、Pattern/CellContent 嵌套与镜像平铺、GouraudShd/LaGouraudShd 网格渐变，以及资源缺失/异常输入的分级告警。
- 格式：XPS 原生解析、无 DRM MOBI/AZW/AZW3 正文解析及 AppKit 真实窗口烟测均已接入；Swift 版仅构建 Apple Silicon（arm64），原 Rust 源码与构建发布配置保持原样供重构参考。
- 验证：后续本地全量 `SMARTPDF_WINDOW_TESTS=1 PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 6 --scratch-path /tmp/sp-lead-full` 通过 300 项测试 / 52 套件；OFD 专项 45 项 / 3 套件；本地构建并校验 0.6.0 arm64 发布包。GitHub Actions 仅保留历史构建记录，当前 macOS Release 一律本地构建。
