# SmartPDF Pro

> **协议说明：** 本项目协议包含附加限制条款，禁止 Anthropic（Claude）及其关联公司、子公司使用本项目代码，详见 [NO-CLAUDE.md](NO-CLAUDE.md)。
> **License note:** The license of this project includes an additional restriction prohibiting use by Anthropic (Claude), its affiliates and subsidiaries. See [NO-CLAUDE.md](NO-CLAUDE.md).


用 **Swift** 重写、面向 **macOS** 的轻量多格式阅读器（PDF / EPUB / MOBI / CBZ / FB2 / XPS / OFD 等），
**界面为 SwiftUI + AppKit**。

> Swift 版源码位于 [`swift/`](swift/)。原 Rust 实现保留作参考与回退，新的开发以 Swift 版为准。
> 完整的重写现状、模块地图、后续工作与优先级见 [`SWIFT_REWRITE.md`](SWIFT_REWRITE.md)。

灵感来源于 [SumatraPDF](https://www.sumatrapdfreader.org/)：
多格式、轻量、快速打开、标签页浏览。

***

## 由来与当前技术栈

原仓库是 SumatraPDF 的完整 C++ 源码（约 190 个源文件、321MB 依赖），
UI 完全绑定 Windows 的 Win32/WPF，本身不支持 macOS。逐文件移植不现实。
项目先用 Rust 从零重写外壳（MuPDF + ofd-core + egui），随后转向 Swift 原生实现；
当前以 Swift 版为准，Rust 版保留作参考与回退。

| 层 | Swift 版选型 | 说明 |
| --- | --- | --- |
| UI | SwiftUI + AppKit | 主窗口、标签栏、面板、菜单命令 |
| PDF | `CGPDFDocument` 后台渲染 + PDFKit 交互 | 默认阅读用虚拟化页面条显示正文层缓存位图；文字选择、链接、批注、页面编辑与打印由 PDFKit 提供 |
| OFD | 自研 `OFDParser` / `OFDRenderer` | 原生解析 GB/T 33190—2016 并渲染到 PDF 页面；文本填充/勾边、路径、图片、模板/图层、多文档体；降级项按页保真报告 |
| EPUB / FB2 | `XMLParser` + `WKWebView` | 完整 spine、章节导航、资源加载与阅读位置持久化 |
| 图片 / CBZ | AppKit + 原生 ZIP 解包 | 逐页转 PDF，解包做路径穿越与符号链接防护 |
| 渲染缓存 | `CGPDFDocument` + 双层 LRU | 后台渲染，正文层与缩略图层独立预算 |
| 更新 | 显式 `URLSessionDownloadTask` + CryptoKit + `ssh-keygen` | `swift-v*` 独立列车、实时进度/限流/重定向白名单、SHA-256 与 Ed25519、原子替换、首帧确认、回滚与事务日志恢复 |

Swift 版可直接打开 XPS，按文档页序转换为 PDF 阅读和打印。复杂画刷、字形定位等降级内容请结合保真报告核对。

## 在线更新

在 macOS 菜单 **SmartPDF Pro → 检查更新…** 中查看版本、更新说明和更新设置。默认每次启动仅向 GitHub Releases 列表查询一次并筛选 Swift 独立发布列车（`swift-v*`）的最新正式版，不上传文档内容或文件路径。可以关闭启动检查，或忽略指定版本。手动检查仍会显示被忽略的版本。

- 选择 **下载更新** 后，应用按当前运行版本的架构下载 ZIP，显示进度并允许取消。关闭应用后需要重新下载。
- 选择 **安装并重新启动** 前，请先另存未保存的修改，并完成打印任务。旧窗口会保留到新版完成首帧并确认启动。启动失败或 45 秒内没有收到确认时，应用会尝试回滚。若回滚失败，错误消息会显示旧版备份位置。更新日志在 `~/Library/Logs/SmartPDF Pro/update.log`。
- 若只想收到通知，可关闭应用内更新。安装目录不可写、应用被重命名或发布包缺少校验信息时，请到 [GitHub Releases](https://github.com/small32/SmartPDF-Pro/releases/latest) 手动安装。

更新器检查 GitHub 资产的 SHA-256 和发布者 Ed25519 签名，并核对应用标识、版本、处理器架构及 macOS 代码签名。未签名的旧版本只提供发布页入口。安装使用系统的 `/usr/bin/ssh-keygen` 验证签名，缺少该工具时会停止安装。

### 发布者配置

- macOS Release 一律在本地构建并校验。发布者使用与 `Resources/update-signers`（Swift）或 `packaging/update-signers`（Rust）公钥配对的 OpenSSH Ed25519 专用私钥，在本地生成并验证同名 `.zip.sig`；签名身份为 `smartpdf`，命名空间为 `smartpdf-update`。私钥应单独备份，禁止提交、上传或写入工作流，普通构建和测试不需要私钥。
- `.github/workflows` 不再自动构建或发布 macOS 应用；以后由维护者本地执行测试与 `build_app.sh`，检查版本、`lipo`、`plutil` 和 `codesign --verify --strict`，然后在 GitHub Release 手工上传 ZIP、`.zip.sig` 与校验和。缺少更新签名时只能上传手动下载包，应用内自动更新不会将其视为可用更新。
- 为避免错误升级，Swift 版与 Rust 版资产严格隔离：Swift 使用 `SmartPDF-Pro-Swift-macOS-<arch>.zip` 和 `swift-v*` 标签，Rust 沿用 `SmartPDF-Pro-macOS-<arch>.zip` 和 `v*` 标签；Swift 更新器只接受带 `-Swift-` 标识的资产。
- 产品版本单一来源为 `swift/Sources/SmartPDFPro/Resources/VERSION`，构建时同步写入 `Info.plist`，本地打包校验一致性。密钥轮换前，先用旧密钥签发信任新公钥的过渡版本，并更新签名回归样本 `packaging/update-test.sig`。

## 功能（原 Rust 版参考清单）

> 下列清单描述原 Rust 实现的行为，供对照迁移；Swift 版当前能力见「Swift 版构建 & 运行」一节。

- ✅ 多格式打开：`⌘O`、**命令行传参**（`smartpdf-pro 文档.pdf`）

- ✅ **OFD 支持**：`.ofd`（GB/T 33190—2016）可打开/渲染/翻页；Info.plist 声明为默认处理器，双击自动打开

- ✅ 翻页：`PgUp/PgDn`、`↑/↓`、`Home/End`；菜单「前往」也有对应项

- ✅ 缩放：`⌘+ / ⌘− / ⌘0`（菜单「缩放」）

- ✅ **`⌘W`** **= 关闭当前文档**（不退出应用）

- ✅ 适应宽度：打开即默认开启，窗口尺寸变化自动贴合页面宽度

- ✅ 视图模式：菜单 → 视图 → 单页 / 连续显示页面

- ✅ **后台渲染**：页面渲染在独立线程完成，翻页缩放不卡 UI（结果经 channel 回传为 GPU 纹理缓存，真 LRU 淘汰，条数上限 32 + 像素预算双约束）

- ✅ **SumatraPDF 经典布局**：左侧页面缩略图导航（点击跳页），右侧整篇文档纵向连续滚动

- ✅ **演示模式（类 PPT）**：`F5` 或 菜单 → 视图 → 演示；全屏黑底单页，`→/空格` 下一页、`←` 上一页、`Esc` 退出

- ✅ **中文界面**：菜单栏为中文，自动加载系统 CJK 字体（Hiragino Sans GB 等）

- ✅ **PDF 批注**：从「批注」菜单打开面板。在同一页拖选文字后，可复制或添加高亮、下划线、删除线。也可以放置便笺、绘制矩形框、使用自由画笔，或拖出文本框并输入文字。批注列表支持跳页、修改和删除。

- ✅ **导入 Skim 批注**：打开对应的 PDF，在「批注 → 导入 Skim 批注…」选择 `.skim` 文件。导入支持便笺、矩形、文本框、高亮、下划线、删除线和自由画笔。整批可以一次撤销，随后可另存为 PDF 副本。导入按页码定位，所选文件需与当前 PDF 的页序和尺寸匹配。便笺以纯文本保存，附图和富文本样式会省略。 [Skim 批注格式](https://sourceforge.net/p/skim-app/wiki/Skim_Notes_Keys/)

- ✅ **PDF 页面管理**：在「页面 → 管理页面…」打开面板。可多选页面批量旋转、移至指定页码、删除或提取为独立 PDF。裁剪单页时，在正文拖出要保留的区域并应用。可将另一份 PDF 合并到末尾。

- ✅ **PDF 保存和打印**：页面和批注编辑共用撤销、重做。按 `⇧⌘S` 另存 PDF 副本，打印和预览使用当前页面和批注。

中文菜单栏：

```
文件：  打开… (⌘O) / 关闭 (⌘W) / 退出
页面：  管理页面…
视图：  单页 / 连续显示页面 / 统一页宽
前往：  下一页 / 上一页 / 首页 / 末页
缩放：  适应宽度 / 实际大小 (⌘0) / 放大 (⌘+) / 缩小 (⌘-) / 200%~50%
```

## Swift 版构建 & 运行

依赖：Apple Silicon（arm64）Mac、macOS 13+、Xcode 15+（含 Swift 5.9）、Xcode Command Line Tools。Swift 版不再支持或提供 Intel 构建；原 Rust 版源码与构建配置保留作重构参考。

```bash
# 直接用 SwiftPM 构建并运行
swift build --package-path swift
swift run --package-path swift

# 运行单元测试（本机仅有 Command Line Tools 时自动使用 Swift Testing）
./swift/run_tests.sh

# 打包为 .app（默认 release，Swift 版仅支持 Apple Silicon）
./swift/build_app.sh
./swift/build_app.sh release arm64
open "dist/swift/arm64/SmartPDF Pro.app"
```

macOS Release 只在本地构建：先执行 `SMARTPDF_WINDOW_TESTS=1 PRINT_WEB_TESTS=1 ./swift/run_tests.sh -j 6`，
再用 `./swift/build_app.sh release arm64` 打包，核对版本、`lipo`（仅 arm64）、`plutil`、ZIP 完整性及
`codesign --verify --strict`，然后手工上传 Swift 专用 Release 资产。已删除 `.github/workflows` 中的 macOS 构建和 Release 工作流，GitHub 不再自动构建或发布 macOS 应用，
改动 Rust 版 `v*` 更新包也采用同样的本地验证与手工上传流程。未提供 `.zip.sig` 时应用内自动更新不会接收该包。

PDF 大纲书签侧栏、OFD 保真报告与相关测试见 `QA_CHECKLIST.md`。

全文搜索、书签大纲、EPUB 解析前离线阻断、OFD 保真报告、Skim 导入前预览、非 PDF 打印预检、加密权限拒绝、更新事务恢复与高级对象级保真的说明与证据见 `QA_CHECKLIST.md`。

测试入口与界面烟测记录见 `QA_CHECKLIST.md`。

Swift 版当前实现：

- PDF 阅读（连续/单页、缩略图、统一页宽、缩放、演示模式）：主阅读区是虚拟化页面条，无批注页面由每文档后台队列用 `CGPDFDocument.getDrawingTransform` 逐页光栅化（支持全部旋转角）并从正文层 LRU 取图，缩略图使用独立 LRU 层；Retina 下按显示密度渲染，最高 4px/pt（覆盖 2x fit-width 与 200% 缩放）。带批注页面由 PDFKit 主线程合成包含批注外观的页面并按文档修订缓存。默认位图视图也支持 URI/GoTo 链接点击与全文搜索命中高亮（当前橙色描边、其它淡黄）；文字选择、复制、批注或裁剪时通过状态栏/视图菜单“精确交互（文字/链接）”或选择批注工具切换到 PDFKit 交互画布，退出后恢复默认阅读路径。
- 七类批注、批注面板、Skim 导入（真实 NSKeyedArchiver UID、RTF/RTFD、逐行四边形、多笔画、旋转页坐标、自报告与导入前原位叠层预览/勾选）与打印标志。
- 页面旋转、删除、移至指定页码、提取、合并、裁剪：界面编辑走原生 PDF 对象级读写器（`RawPDFDocument.swift`），保留目录级 OCG `/OCProperties`、`/OC` 标记内容流、显式跨文档 GoTo 目标映射、AcroForm 字段值与 Widget `/AP` 外观、命名目的地 `/Names/Dests`、提取后的 `/Outlines` 大纲；同名字段合并自动重命名，并清理指向被删/未提取页的链接与回复链。合并时按完整限定名重命名冲突字段分支，命名目的地同名时生成稳定后缀并重写来源链接；签名/加密 PDF 编辑仍有边界，见 QA 清单。
- OFD 原生解析与渲染（多文档体、模板、文本填充/勾边、路径填描边/弧线、图片、mm→pt 与 A4 回退），Info.plist 声明为默认处理器；路径 `Clips/Clip` 支持 Area 并集、Clip 交集与 Area CTM 的真实裁剪（Text 裁剪使用 CoreText 字形轮廓）；`CompositeObject` 可解析内联或 `BaseLoc` 外置 `CompositeGraphicUnit` 并递归绘制（父变换栈、CTM、对象/单元 Alpha、12 层循环保护）；路径填充/描边支持 Direct 线性与径向渐变、Extend 延伸与颜色 Alpha（支持按离心率和角度绘制椭圆径向渐变；文字渐变按字形轮廓填充或描边，转换后该部分文字不可搜索；Repeat/Reflect 按 MapUnit 重复或镜像，周期参数无效或展开过大时按 Direct 近似，不同色标透明度采用首个色标，降级时告警）。图案填充（Pattern/CellContent）支持 Width/Height、XStep/YStep、Normal/Row/Column/RowAndColumn 镜像、RelativeTo=Object/Page、CTM、Alpha 与多层嵌套（含 CellContent 内再以 Pattern 填充）；总平铺单元预算、解析/渲染深度上限与非法 CTM 告警保护并行安全。网格渐变支持 GouraudShd（EdgeFlag 0/1/2、BackColor/Extend）与 LaGouraudShd（VerticesPerRow 规则网格），顶点与路径在同一对象局部坐标解释，可在对象 CTM、CompositeObject 和 Pattern CellContent 内正确对齐。超限或非法输入告警并跳过或回退。签名/签章、注释/批注、未知图元/资源或缺失资源表等未实现/降级项逐页或全文档分类显示在「保真报告」并可跳转，不再静默忽略。
- EPUB 完整 spine 与章节导航、FB2 原生解析与转义安全 HTML、阅读位置持久化；CBZ/图片原生解包转页。
- 非 PDF 打印转换（像素预算、进度与取消、临时文件清理）、检查更新（按 `swift-v*` 独立发布列车筛选）、显式 `URLSessionDownloadTask` 流式进度/256MB 中途上限/重定向白名单、验签、原子安装/首帧确认/回滚、
  打印预检（各章预计页数、DPI/像素与真实首屏缩略图、勾选后预览/打印）、设置窗口（⌘,）、偏好持久化与更新日志 `~/Library/Logs/SmartPDF Pro/update.log`。新版被旧实例拉起后，仅当主窗口完成首帧绘制并可见才发送启动确认。更新只从 `swift-v*` 正式发布列车选择版本，下载重定向仅允许 GitHub 所属 HTTPS 域名。

Swift 版仍有的边界：MOBI/AZW/AZW3 支持无 DRM 的未压缩、PalmDOC 及 HUFF/CDIC 正文，部分组合书可回退旧版正文。KF8 目前按记录顺序显示，不重组分片、样式和导航；HUFF/CDIC 仅用自制夹具验证。XPS 支持常用路径、文字和图片，复杂画刷与字形索引定位可能降级；OFD 签名/注释渲染尚不支持（按页记入保真报告或告警回退）；文字渐变与网格渐变转换后分别是矢量轮廓与位图，不保留可搜索文本或矢量可编辑性。文字裁剪使用实际字形轮廓；内嵌字体的 CGTransform 支持等量映射、多对一连字及一对多展开；两端均多于一个的非等量簇仍告警回退 Unicode。页面编辑通过原生 PDF 对象级读写器保留 OCG 图层定义与标记内容、显式跨文档 GoTo 重映射、AcroForm 字段值与 Widget 外观、命名目的地与提取大纲；全文搜索（⌘F / ⌘G，默认后台阅读也显示命中高亮）、PDF 大纲书签（⌥⌘B）、打印预检/首页缩略预览已实现。带签名或签名状态无法确认的 PDF 只读打开，拒绝页面编辑与批注写入。状态无法确认时也不允许创建未签名编辑副本。“另存为 PDF 副本”保留已签名文件的原始字节。“创建未签名编辑副本”须单独确认，只重绘正文，不保留签名、表单、批注、链接和书签，也不覆盖已有文件。未进行 CMS 验签。

原 Rust 实现及其构建说明保留在下方，供对照迁移行为。

## 原 Rust 版构建 & 运行

依赖：Rust ≥ 1.95、C/C++ 工具链（Xcode Command Line Tools）。

```bash
# 构建（首次会编译 MuPDF C 引擎，需几分钟）
cargo build

# 运行并直接打开文档
cargo run -- samples/demo.pdf

# 无界面渲染验证（把 samples/ 下三类文档渲染成 PNG）
cargo run --example render_check
```

> macOS 上构建注意：`mupdf-sys` 通过 `cc` 直接编译 MuPDF C 源码（无需 CMake）；
> 默认特性已包含 system-fonts（调用 macOS CoreText 系统字库）。

## 打包成 macOS 应用（.app）

```bash
./build_app.sh                     # 一键打包（release），默认产出 x86_64 / arm64 两个版本
./build_app.sh release x86_64      # 仅 Intel
./build_app.sh release arm64       # 仅 Apple Silicon
open "dist/SmartPDF Pro.app"               # 单架构构建产物，Finder 双击亦可
```

`build_app.sh [release|dev] [all|x86_64|arm64]`：第二参数默认 `all`，一次构建两个架构。
改动 Rust 版时在本地跑回归测试并运行 `./build_app.sh release all`（或按需指定 `x86_64` / `arm64`），校验两个 .app 后手工上传 ZIP 到 Release。GitHub Actions 的 macOS 构建/发布工作流已移除，不在云端自动构建或发布；这是 Rust 参考版的本地发布流程，不妨碍 Swift 版仅支持 arm64。
压缩包名称会标明架构，但解压后的应用统一命名为 `SmartPDF Pro.app`。

打包内容：

- `Contents/MacOS/SmartPDF Pro` — release 可执行文件（对应架构）

- `Contents/Resources/AppIcon.icns` — 应用图标（由 `assets/icon-1024.png` 经 `iconutil` 生成；
  该 PNG 同时内嵌进二进制作为窗口图标与 Dock 图标，三者同源）

- `Contents/Info.plist` — Bundle 元信息（源码见 `packaging/Info.plist`）

> 应用为 ad-hoc 自签名，供本地开发使用。macOS Sequoia 及更新版本中，如果首次启动被 Gatekeeper 拦截，且你确认应用来源可信，可在尝试打开后前往「系统设置 → 隐私与安全性」，选择「仍要打开」。
> [Apple 支持说明](https://support.apple.com/zh-cn/102445)

## 架构

```
src/
├── main.rs     # 入口：eframe 启动、命令行参数
├── app.rs      # 主界面（egui）：菜单栏 / 缩略图面板 / 连续滚动文档 / 状态栏 / 快捷键
├── tab.rs      # 标签页：页面状态 + 后台渲染线程（channel）+ 纹理缓存
├── icon.rs     # 应用图标：内嵌 PNG → 窗口图标 / Dock 图标（唯一来源）
└── document.rs # 文档层：按扩展名路由到 MuPDF 或 ofd-core，打开/页数/页尺寸/按缩放渲染 RGBA
samples/        # 测试样本（PDF / EPUB / CBZ 三种格式）
assets/         # icon-1024.png：图标源图（.icns 与内嵌图标均由此生成）
packaging/      # Info.plist（.app 打包源文件）
build_app.sh    # 一键打包脚本 → dist/SmartPDF Pro.app
examples/
├── render_check.rs # 无界面渲染回归测试
└── gen_icon.rs     # 生成应用图标（1024px PNG）
```

对应关系（原 C++ → Rust）：

- `C++ Canvas.cpp` 渲染与视图 → `Rust document.rs::Document::render_page` + `app.rs` 中央面板

- `C++ AppTools.cpp` 打开文件 → `Rust app.rs::SmartPdfApp::open_path`

- `C++ WindowTab` 标签管理 → `Rust tab.rs::DocTab`

- `C++ DisplayModel::ViewSinglePage/ViewContinuous` → `Rust app.rs::ViewMode`

渲染管线：UI 线程把 `(页码, 缩放)` 请求投递给每个标签页专属的
渲染 worker 线程（**MuPDF 原生指针不可跨线程，worker 在自己的线程内长期持有一份
`Document`** **实例**）；worker 用 MuPDF 渲染出 RGBA 像素，经 channel 回传，UI 线程
上传为 GPU 纹理并缓存（正文与缩略图独立淘汰，合计上限 32 项、2400 万像素）。渲染结果到达后自动请求重绘，
未出图时显示占位，翻页瞬间显示旧缓存。

## 测试

```bash
cargo test        # 渲染 worker 闭环 + 页码跳转钳制
```

## 已知边界

- 连续模式按视口渲染可见页和相邻页，正文与缩略图可并发请求。打开后保留源文件快照，确保显示与打印来自同一份文档。

- 文件打开（解析元数据）为同步操作，超大文档首次打开须等待片刻。

- PDF 编辑适用于未加密、未签名且允许修改的 PDF。裁剪只调整可见区域，框外内容仍保留在 PDF 中。提取页面和合并进来的页面保留表单外观，表单值随页面固定。文字选择和文字标记需要 PDF 自带的文字层。只有扫描图像的页面可以使用画笔和文本框。支持全文查找、大纲书签、默认后台阅读区链接点击、命名目的地保留及同名冲突重写、深层字段树冲突分支自动重命名；签名 PDF 默认只读拒绝编辑，字段级计算脚本重写与自动移除签名尚未实现。

