# SmartPDF Pro Swift 重写与后续完善文档

> 本文档面向在 macOS 上继续完善 SmartPDF Pro Swift 版的开发者。  
> 基准提交：`4162cdf`（分支 `swift-rewrite-0.6.0`，`master` 同指针）。  
> 产品版本：`0.6.0`。SwiftPM tools 版本：`5.9`。CI 实际工具链：`Swift 6.1.2`。  
> 文档中的路径均相对仓库根目录 `repo/`。

---

## 1. 结论与当前状态

SmartPDF Pro 已经从 Rust/egui 主线切换为 SwiftUI + AppKit 实现。Swift 版不是一次性完整复刻 Rust 版所有能力，而是先完成可构建、可测试、可打包、核心 PDF 阅读与编辑闭环，再逐步补齐与 Rust 版的行为对等。

当前已经确认：

- Swift 源码位于 `swift/`，原 Rust 源码保留在 `src/`，用于对照行为。
- `swift build`、`swift test`、双架构 `.app` 打包、`plutil`、`codesign --verify --strict` 已在 GitHub Actions 上通过。
- 两次 GitHub Actions 运行均成功：
  - `50817950790`：手动触发，`workflow_dispatch`
  - `50817927813`：推送触发
- CI 日志确认：
  - Swift 6.1.2
  - 6 个 `CoreLogicTests` 全部通过
  - arm64 与 x86_64 两个 `.app` 构建完成
  - 产物上传成功
- CI artifact 已核实包含：
  - `SmartPDF-Pro-macOS-arm64.zip`
  - `SmartPDF-Pro-macOS-x86_64.zip`
  - 两个包内均有 `Info.plist`、`CodeResources` 和 Mach-O 可执行文件
  - Mach-O CPU ID 分别为 `0`（arm64）和 `3`（x86_64）
  - `Info.plist` 版本为 `0.6.0`
- 已推送到 GitHub，但没有创建 tag，也没有发布 GitHub Release。

当前限制：

- 尚未在真实 macOS 桌面环境中启动 `.app` 做 UI 烟测。
- 当前验证只覆盖编译、单元测试、打包、签名校验和产物结构。
- 多格式解析、更新安装回滚、后台渲染缓存、设置与日志等仍与 Rust 版存在明显差距，详见第 6 章。

---

## 2. 技术选型与架构原则

### 2.1 当前技术栈

| 层 | 选型 | 说明 |
| --- | --- | --- |
| UI | SwiftUI | 主窗口、标签栏、状态栏、面板、菜单命令 |
| 原生桥接 | AppKit / NSViewRepresentable | `PDFView`、`NSPrintOperation`、`NSOpenPanel`、`NSAlert`、`NSWindow` 等 |
| PDF 内核 | PDFKit | 打开、渲染、文字选择、批注、页面插入删除、打印 |
| 图片/CBZ | AppKit + `/usr/bin/unzip` | 图片转 PDF 页，CBZ 解压后按自然序转页 |
| EPUB | `XMLParser` + `WKWebView` | 仅解析 spine 首章 |
| SVG/FB2 | `WKWebView` | 直接加载文件 URL |
| OFD/XPS/MOBI | `QuickLookUI` | 系统快速查看兜底，当前不具备完整阅读能力 |
| 校验 | CryptoKit + `/usr/bin/ssh-keygen` | SHA-256 与 Ed25519 更新包验签 |
| 构建 | SwiftPM + shell 脚本 | 无 `.xcodeproj`，用 `swift build` 和 `build_app.sh` 组装 `.app` |
| CI | GitHub Actions | `swift-build.yml` 只做构建验证，不发布 Release |

### 2.2 设计原则

1. **PDF 主路径优先**：PDF 是当前唯一完整支持批注、页面管理、打印和保存的文档类型。
2. **系统框架优先**：能用 PDFKit/AppKit 实现的能力不再引入第三方交互库。
3. **UI 与状态分离**：SwiftUI 视图读取 `DocumentStore` / `DocumentTab`，状态集中在 `ObservableObject`。
4. **所有 PDF 变更走 `DocumentTab.mutate`**：批注、页面旋转、删除、合并、Skim 导入都通过快照式撤销。
5. **安全边界明确**：更新包只接受 GitHub 域名资产，校验大小、SHA-256 和发布者签名，但尚未实现自动安装。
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

| 文件 | 职责 | 成熟度 |
| --- | --- | --- |
| `Package.swift` | SwiftPM 包定义，macOS 13+，可执行目标 + 测试目标 | 已验证 |
| `Info.plist` | bundle id、版本、文档类型、UTI 声明 | 已验证，OFD 声明需修正 |
| `build_app.sh` | 构建、生成图标、组装 `.app`、ad-hoc 签名、打 zip | 已验证，发布资产名需修正 |
| `SmartPDFProApp.swift` | SwiftUI 入口，注入 `DocumentStore`，挂载菜单 | 已实现 |
| `AppDelegate.swift` | 命令行打开文件、Finder 打开、F5/PageUp/PageDown、退出确认 | 已实现 |
| `AppCommands.swift` | 菜单栏命令与快捷键 | 已实现，仍有部分缺口 |
| `Models/DocumentModels.swift` | 文档类型、标签、视图模式、缩放、工具、最近文件、撤销栈 | 已实现 |
| `Models/PageGeometry.swift` | 页尺寸兜底、旋转吸附、渲染缩放钳制 | 已实现并有测试 |
| `Models/SkimAnnotation.swift` | Skim 批注中间模型 | 已实现 |
| `Services/DocumentService.swift` | 格式路由、PDF/图片/CBZ/EPUB/SVG/FB2/OFD 打开 | 部分实现 |
| `Services/PageRenderer.swift` | 缩略图缓存与 `ThumbnailStore` | 部分实现，主线程渲染 |
| `Services/AnnotationWriter.swift` | 七类批注写入与 Skim 导入写回 | 已实现，保真待完善 |
| `Services/SkimImporter.swift` | `.skim` 反序列化与类型映射 | 部分实现 |
| `Services/PrintingService.swift` | PDF 打印与打印预览窗口 | 部分实现 |
| `Services/UpdateService.swift` | 更新检查、下载、SHA-256、Ed25519 验签 | 部分实现 |
| `Views/ContentView.swift` | 主布局、标签栏、状态栏、sheet、演示 overlay | 已实现 |
| `Views/PDFCanvasView.swift` | `PDFView` 包装、批注交互、裁剪交互 | 已实现，几何保真待完善 |
| `Views/ThumbnailsView.swift` | 缩略图列表 | 已实现 |
| `Views/PageManagerView.swift` | 旋转、删除、提取、合并、裁剪入口 | 已实现，复杂 PDF 保真待完善 |
| `Views/AnnotationPanel.swift` | 批注列表、前往、修改、删除 | 已实现 |
| `Views/WebView.swift` | EPUB/SVG/FB2 的 WKWebView 承载 | 基础实现 |
| `Views/QuickLookView.swift` | OFD/XPS/MOBI 等格式兜底 | 基础实现，不等价于原生支持 |
| `Views/KeyCatchingView.swift` | 演示模式按键捕获 | 已实现 |
| `Views/UpdateView.swift` | 更新检查与验签 UI | 已实现 |
| `Tests/CoreLogicTests.swift` | 6 个纯逻辑测试 | 覆盖偏薄 |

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
| `.pdf` | `PDFDocument(data:)`，读取全量数据后打开 |
| 图片 | `NSImage` → `PDFPage(image:)` → 单页 PDF |
| `.cbz` / `.zip` | 复制到临时目录，调用 `/usr/bin/unzip` 解压，图片按自然序转 PDF 页 |
| `.epub` | 解压，解析 `container.xml` → OPF → spine 首章，交给 `WKWebView` |
| `.svg` / `.fb2` | 直接交给 `WKWebView` |
| `.xps` / `.mobi` / `.ofd` | 设置 `webPageURL` 和错误提示，交给 `QLPreviewView` 兜底 |
| 其他 | 不被 `DocumentKind.isSupported` 接受 |

同一路径重复打开会激活已有标签，不重复创建。最近文件用 `UserDefaults`，key 为 `SmartPDFPro.RecentFiles`，上限 10 条。

### 4.3 主视图与渲染

- 主区是 `PDFCanvasView` 包装的 `AnnotatablePDFView: PDFView`。
- `PDFView` 负责正文渲染、滚动和文字选择，Swift 版没有自绘页面管线。
- 缩略图由 `ThumbnailStore` 异步调度，`PageRenderer` 负责生成 `NSImage`。
- 缓存键包含：文档 UUID、页号、页对象标识、页面尺寸、旋转、目标像素尺寸。
- `ThumbnailStore` 使用 `generations` 防止文档变更后旧任务回填过期缩略图。
- 由于 PDFKit 对象不保证跨线程安全，当前缩略图渲染仍派回主线程，不是真正后台渲染。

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

当前限制：

- 文字标记使用 `selection.bounds(for:)` 的整块矩形，跨行选区可能把行间空白也覆盖。
- 未设置打印标志、锁定标志、回复关系等 PDF annotation 细节。
- 删除批注未清理 IRT/RT/Popup/Parent 引用链。

### 4.5 Skim 导入

路径：

```text
菜单「批注 → 导入 Skim 批注…」
→ NSOpenPanel(.skim)
→ SkimImporter.annotations(from:)
→ tab.mutate { AnnotationWriter.importSkim }
```

当前支持：

- `Note` / `Text`
- `Square`
- `Highlight`
- `Underline`
- `StrikeOut`
- `Ink`
- `FreeText`
- `NSKeyedUnarchiver` 与普通 plist 两种读取方式
- RGBA 数组颜色

当前限制：

- 只读取纯文本 `contents` / `string`，不解析 RTF/RTFD。
- 不处理 quad 几何。
- Ink 多笔画会被拍平成一条连续路径。
- 不校验所选 Skim 文件与当前 PDF 的页数和页面尺寸是否匹配。
- 不处理旋转页坐标转换。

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
4. 用户在主画布拖框。
5. `AnnotatablePDFView.mouseUp` 调用 `page.setBounds(rect, for: .cropBox)`。
6. 清除 `cropPageIndex` 与提示。

当前限制：

- 合并/删除/提取没有处理链接、图层、表单外观和批注回复链。
- 旋转使用 90° 吸附，但没有覆盖所有畸形 `/Rotate` 与坐标系边界情况。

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

- `⇧⌘S` 另存 PDF 副本。
- 另存成功后只提示“已保存副本；原文档仍处于未保存状态”，不清除 `isDirty`。
- `⌘P` 调用 `PDFDocument.printOperation(for:scalingMode:autoRotate:)`，使用 `.pageScaleToFit` 和自动旋转，同步 `operation.run()`。
- `⌥⌘P` 打开自建打印预览窗口，内部是 `PDFView`，不是系统打印预览。
- 打印重入由 `inProgress` 阻止。
- 非 PDF 文档打印会提示“不支持”。

### 4.9 更新检查

`UpdateService` 当前流程：

1. 请求 GitHub Releases latest API。
2. 只接受非 draft、非 prerelease 且版本更高的 release。
3. 查找资产：
   - `SmartPDF-Pro-macOS-<arch>.zip`
   - `SmartPDF-Pro-macOS-<arch>.zip.sig`
4. 校验资产 host、大小、`sha256:` 摘要格式。
5. 下载时先取 `.sig`，再取 zip。
6. 校验 SHA-256 与大小。
7. 调用 `/usr/bin/ssh-keygen -Y verify` 验证 Ed25519 签名。
8. 提示用户手动前往发布页安装。

重要问题：当前资产名 `SmartPDF-Pro-macOS-<arch>.zip` 与 Rust 版 Release 资产同名。Swift 版如果发布到同一个 Release，会下载并验签通过 Rust 版包，这是下一阶段必须修正的 P0 问题。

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
| 批注面板 | 无 | 已实现 |
| 复制选中文字 | 无 | 已实现 |
| 批注工具 | 无 | 8 种工具 |
| 导入 Skim 批注 | 无 | 已实现 |
| 检查更新 | 无 | 已实现 |
| PageUp/PageDown | PageUp/PageDown | 已实现 |
| 演示模式导航 | ←/→/↑/↓/空格/Home/End | 已实现 |
| 退出演示 | Esc / ⌘/ | 已实现 |

---

## 6. 重点完善清单（单独列出）

> 这里是你接下来在 macOS 上继续完善项目时最应优先处理的部分。  
> 优先级含义：  
> P0 = 发布前必须处理，否则可能导致错误升级、错误声明或用户数据风险。  
> P1 = 与 Rust 版核心行为对齐，建议尽快补齐。  
> P2 = 体验、测试覆盖、工程化 polish，可按反馈排期。

### P0-1 修复更新包命名冲突，并实现 Swift 版安装/回滚链路

**为什么重要**

当前 `build_app.sh` 和 `UpdateService.findInstallable` 都使用 `SmartPDF-Pro-macOS-<arch>.zip`，这与 Rust 版 Release 资产完全相同。Swift 版一旦发布到同一 Release，会下载 Rust 版包并验签通过，导致错误升级。

此外，当前 Swift 版只做到“检查 + 下载 + 验签”，没有 Rust 版的原子替换、启动确认、失败回滚、日志和取消进度。

**涉及文件**

- `swift/build_app.sh`
- `swift/Sources/SmartPDFPro/Services/UpdateService.swift`
- `swift/Sources/SmartPDFPro/Views/UpdateView.swift`
- `.github/workflows/swift-build.yml`
- 新增 `swift/Sources/SmartPDFPro/Services/UpdateInstaller.swift`
- 新增日志模块，例如 `swift/Sources/SmartPDFPro/Services/AppLogger.swift`

**实现要点**

1. 把 Swift 发布资产改为独立名称，例如：
   - `SmartPDF-Pro-Swift-macOS-arm64.zip`
   - `SmartPDF-Pro-Swift-macOS-x86_64.zip`
2. `UpdateService.findInstallable` 同步查新名称。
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

`swift/Info.plist` 当前把 OFD 声明为 `Owner`，但 `DocumentService.swift` 只是把 OFD 交给 `QLPreviewView`。macOS 通常没有 OFD 快速查看生成器，用户双击后很可能看到失败页面。这属于能力声明与实际实现不一致。

**涉及文件**

- `swift/Info.plist`
- `swift/Sources/SmartPDFPro/Services/DocumentService.swift`
- `swift/Sources/SmartPDFPro/Views/QuickLookView.swift`
- `README.md`

**实现要点**

短期：

1. 将 OFD 的 `LSHandlerRank` 从 `Owner` 降为 `Alternate`。
2. 在 README 中明确 Swift 版 OFD 只做尽力预览或暂不支持。
3. 对 XPS/MOBI/OFD 给出统一提示：当前 Swift 版无法原生阅读，建议使用 Rust 版或转换工具。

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

当前 CI 已验证构建和单元测试，但没有启动 `.app`。PDFKit 交互、菜单响应、文件面板、打印面板、QuickLook 等内容无法仅靠编译验证。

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

Rust 版支持 EPUB/CBZ/OFD 等逐页栅格化后转临时 PDF 再打印；Swift 版对非 PDF 直接提示不支持。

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

Rust 版对 Skim 的处理更完整，包括 RTF/RTFD、多笔画、旋转页坐标、页数/尺寸校验。当前 Swift 版会丢失富文本，多笔手绘会连成一条线，旋转页定位可能不准。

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

当前 `PageManagerView` 直接使用 PDFKit 插入、删除页面。Rust 版在合并、删除和提取时处理了链接、图层、表单外观、批注回复关系等复杂结构。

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

当前缩略图渲染在主线程，NSCache 只按条数（64）淘汰，没有像素预算。大文档连续滚动可能卡顿。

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

当前 EPUB 只显示 spine 首章，FB2 直接塞进 WebView，与 Rust 版多格式能力差距明显。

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

Rust 版有字体设置、更新偏好、启动检查、忽略版本和日志。Swift 版目前只有最近文件的 UserDefaults。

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

当前 6 个测试只覆盖纯逻辑，核心路径没有回归保护。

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

当前 `swift-build.yml` 只构建验证，不发布 Release。

建议新增 tag 触发流程：

1. 构建双架构 zip。
2. 使用 `SMARTPDF_UPDATE_KEY` 生成 `.sig`。
3. 验证签名。
4. 发布到 GitHub Release。
5. 资产名使用 Swift 专用命名。
6. 更新 `RELEASE_NOTES` 或单独的 Swift release notes。

---

### P2-4 文档与代码一致性清理

当前 README 前半段已经改成 Swift，但“为什么这么做”章节仍以 Rust 架构描述为主，容易让人误以为当前仍是 Rust 项目。

建议：

1. 将 README 中 Rust 架构说明移到“原 Rust 实现参考”章节。
2. 在 Swift 章节明确当前限制，不要沿用 Rust 版 ✅ 功能清单。
3. 在 README 顶部链接本文档。
4. 删除或改写“OFD 支持 ✅”等不符合 Swift 版现状的描述。

---

## 7. 功能对照矩阵

| 能力 | Rust 版 | Swift 版当前 | 结论 |
| --- | --- | --- | --- |
| PDF 阅读 | 已实现 | 已实现 | 对等 |
| 多格式打开 | MuPDF + ofd-core | PDFKit/QuickLook/WebView 部分实现 | 部分覆盖 |
| OFD 原生渲染 | 已实现 | 未实现 | 未覆盖 |
| CBZ 阅读 | 已实现 | 基础实现 | 部分覆盖 |
| EPUB 阅读 | 已实现 | 仅首章 | 部分覆盖 |
| 标签页 | 已实现 | 已实现 | 对等 |
| 最近文件 | 已实现 | 已实现，存储方式不同 | 基本对等 |
| 单页/连续视图 | 已实现 | 已实现 | 对等 |
| 统一页宽 | 已实现 | 已实现 | 对等 |
| 缩略图导航 | 已实现 | 已实现 | 对等 |
| 后台渲染 | 已实现 | 主线程调度 | 未覆盖 |
| LRU 纹理缓存 | 已实现 | NSCache 条数限制 | 部分覆盖 |
| 七类批注 | 已实现 | 已实现 | 对等 |
| 批注列表编辑 | 已实现 | 基础实现 | 部分覆盖 |
| Skim 导入 | 高保真 | 基础实现 | 部分覆盖 |
| 页面旋转/删除/提取 | 已实现 | 已实现 | 基本对等 |
| 页面合并 | 高保真 | 基础 PDFKit 插入 | 部分覆盖 |
| 裁剪 | 已实现 | 已实现 | 基本对等 |
| 撤销重做 | 修订历史 | 全量 Data 快照 | 行为可用，策略不同 |
| 保存副本 | 已实现 | 已实现 | 对等 |
| PDF 打印 | 已实现 | 已实现 | 对等 |
| 非 PDF 打印 | 已实现 | 未实现 | 未覆盖 |
| 打印预览 | 系统预览 | 自建 PDFView 窗口 | 部分覆盖 |
| 更新检查 | 已实现 | 已实现 | 对等 |
| 更新下载验签 | 已实现 | 已实现 | 对等 |
| 更新安装/回滚 | 已实现 | 未实现 | 未覆盖 |
| 设置窗口 | 已实现 | 未实现 | 未覆盖 |
| 启动自动检查更新 | 已实现 | 未实现 | 未覆盖 |
| 忽略版本 | 已实现 | 未实现 | 未覆盖 |
| 日志 | 已实现 | 未实现 | 未覆盖 |
| 双架构打包 | 已实现 | 已实现 | 对等 |
| 签名 Release | 已实现 | 未实现 | 未覆盖 |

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

# 构建双架构 .app 与 zip
./swift/build_app.sh release all

# 仅构建 arm64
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

`.github/workflows/swift-build.yml`：

- 触发：push 到 master、tag `v*`、PR、手动触发
- 权限：`contents: read`
- 运行器：`macos-15-intel`
- 步骤：
  1. `swift --version`
  2. `swift test --package-path swift`
  3. `./swift/build_app.sh release all`
  4. 校验两个 `.app`：
     - 目录存在
     - 可执行文件存在
     - `plutil -lint`
     - `codesign --verify --strict`
  5. 上传 artifact `SmartPDF-Pro-Swift-macOS`

当前 CI **不会**：

- 创建 Release
- 生成 `.sig`
- 发布更新包
- 做 UI 测试

### 9.2 发布前建议流程

1. 完成 P0 项。
2. 确认产品版本，例如 `0.6.0` 或 `0.6.1`。
3. 更新 `swift/Info.plist`。
4. 更新 `UpdateService` 默认版本来源。
5. 更新 release notes。
6. 在 macOS 上做 UI 烟测。
7. 创建 tag。
8. CI 生成 Swift 专用 zip 与签名。
9. 发布 Release。
10. 用旧版应用验证更新链路。

---

## 10. 已知风险与技术债

### 10.1 更新资产同名

这是当前最危险的工程问题。Swift 与 Rust 使用相同 zip 名称，发布链路没有隔离。必须先改名。

### 10.2 QuickLook 能力声明过强

OFD 被声明为 Owner，但实际不可原生阅读。应下调声明或补齐实现。

### 10.3 PDFKit 线程安全边界

当前缩略图渲染派回主线程，避免 PDFKit 跨线程问题。真正后台渲染需要设计独立的文档副本和请求对账机制。

### 10.4 全量快照撤销

大 PDF 每步修改都序列化整份文档。短期可接受，长期应改为操作级历史或至少降低上限并提示内存成本。

### 10.5 文档混杂

README 同时描述 Swift 现状和 Rust 历史能力，容易误读。应拆成“Swift 版”和“Rust 参考版”两部分。

### 10.6 外部命令依赖

Swift 版仍依赖：

- `/usr/bin/unzip`
- `/usr/bin/ssh-keygen`

这些命令在 macOS 上通常存在，但错误处理和沙箱场景需要考虑。

### 10.7 无 UI 烟测

构建通过不等于交互正确。PDFKit 的新 API 使用、打印面板、QuickLook 和文件面板都需要真实环境验证。

---

## 11. 建议工作顺序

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

- 分支：`swift-rewrite-0.6.0`
- 提交：`4162cdf4385c65dc37a33b692245778341e64700`
- `master` 与 `swift-rewrite-0.6.0` 同指针
- 工作区干净
- CI 成功运行：
  - `50817950790`
  - `50817927813`
- CI 工具链：Swift 6.1.2
- 单元测试：6 个全部通过
- 构建产物：arm64 与 x86_64 双架构
- 校验：`plutil -lint` 通过，`codesign --verify --strict` 通过
- artifact：`SmartPDF-Pro-Swift-macOS`，包含两个架构 zip
- 未做：真实 macOS UI 烟测

---

## 15. 最后提醒

这份文档描述的是“当前代码状态”和“下一阶段需要做什么”，不是承诺所有 Rust 能力已经完全复刻。继续开发时，请以实际源码、CI 日志和 macOS 运行结果为准。若文档与代码冲突，优先更新代码验证结果，再同步修正本文档。
