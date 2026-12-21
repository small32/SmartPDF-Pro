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

## 为什么这么做

原仓库是 SumatraPDF 的完整 C++ 源码（约 190 个源文件、321MB 依赖），
UI 完全绑定 Windows 的 Win32/WPF，本身不支持 macOS。逐文件移植不现实。

因此本项目以 **Rust 从零重写阅读器外壳**，复用互联网上成熟的引擎：

| 层         | 选型                                                       | 说明                                                |
| --------- | -------------------------------------------------------- | ------------------------------------------------- |
| 文档内核      | [`mupdf`](https://crates.io/crates/mupdf)（MuPDF 官方安全绑定）  | 与 SumatraPDF 同源——SumatraPDF 本身深度定制了 MuPDF，天然覆盖多格式 |
| 文档内核（OFD） | [`ofd-core`](https://github.com/ofd-utility/ofd-utility) | MuPDF 不支持 OFD，由纯 Rust 的 ofd-core 负责解析与渲染页面像素      |
| GUI       | [`eframe/egui`](https://crates.io/crates/eframe) 0.36    | 纯 Rust 即时模式 GUI，跨平台，macOS 原生运行                    |
| 文件对话框     | [`rfd`](https://crates.io/crates/rfd)                    | 调用 macOS 系统原生面板                                   |

MuPDF 内置解析器：**PDF、EPUB、MOBI/AZW3、FB2、CBZ、XPS、SVG** ——
与 SumatraPDF 的多格式卖点一一对应。**OFD（GB/T 33190—2016）** 不在 MuPDF 之列，
由项目依赖的 `ofd-core` 渲染。

## 在线更新

在 macOS 菜单 **SmartPDF Pro → 检查更新…** 中查看版本、更新说明和更新设置。默认每次启动仅向 GitHub 查询一次最新正式版，不上传文档内容或文件路径。可以关闭启动检查，或忽略指定版本。手动检查仍会显示被忽略的版本。

- 选择 **下载更新** 后，应用按当前运行版本的架构下载 ZIP，显示进度并允许取消。关闭应用后需要重新下载。
- 选择 **安装并重新启动** 前，请先另存未保存的修改，并完成打印任务。旧窗口会保留到新版完成首帧并确认启动。启动失败或 45 秒内没有收到确认时，应用会尝试回滚。若回滚失败，错误消息会显示旧版备份位置。更新日志在 `~/Library/Logs/SmartPDF Pro/update.log`。
- 若只想收到通知，可关闭应用内更新。安装目录不可写、应用被重命名或发布包缺少校验信息时，请到 [GitHub Releases](https://github.com/small32/SmartPDF-Pro/releases/latest) 手动安装。

更新器检查 GitHub 资产的 SHA-256 和发布者 Ed25519 签名，并核对应用标识、版本、处理器架构及 macOS 代码签名。未签名的旧版本只提供发布页入口。安装使用系统的 `/usr/bin/ssh-keygen` 验证签名，缺少该工具时会停止安装。

### 发布者配置

- 首次发布前，在 GitHub Actions 中设置 `SMARTPDF_UPDATE_KEY`，内容为与 `packaging/update-signers` 公钥配对的 OpenSSH Ed25519 专用私钥。私钥应单独备份，禁止提交到仓库。限制版本标签及发布工作流的写入权限。
- 标签发布会为两种架构的 ZIP 生成并验证同名 `.zip.sig` 文件。签名身份为 `smartpdf`，命名空间为 `smartpdf-update`。缺少密钥或签名不匹配会中止发布。普通分支构建和测试不需要私钥。
- 标签、Cargo 版本和 Info.plist 版本需一致。密钥轮换前，先用旧密钥签发信任新公钥的过渡版本，并更新签名回归样本 `packaging/update-test.sig`。

## 功能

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

依赖：macOS 13+、Xcode 15+（含 Swift 5.9）、Xcode Command Line Tools。

```bash
# 直接用 SwiftPM 构建并运行
swift build --package-path swift
swift run --package-path swift

# 运行单元测试
swift test --package-path swift

# 打包为 .app（默认 release，两个架构）
./swift/build_app.sh
./swift/build_app.sh release arm64
open "dist/swift/arm64/SmartPDF Pro.app"
```

`.github/workflows/swift-build.yml` 会在 macOS runner 上执行 `swift test`、双架构打包、
`plutil` 与 `codesign --verify --strict` 校验，并上传 `SmartPDF-Pro-Swift-macOS-<arch>.zip` 构建产物。
该工作流只做构建验证，不发布 Release，也不改动 Rust 版更新包。

Swift 版当前实现：PDF 阅读/连续与单页视图/缩略图/统一页宽/缩放、批注工具与面板、Skim 批注导入、
页面旋转/删除/提取/合并/裁剪、撤销重做、保存副本、打印与预览、最近文件、检查更新与签名包验证。
EPUB/CBZ/图片可打开；OFD/XPS/MOBI 等格式通过系统快速查看尽力预览，仍需原生解析器才能达到 Rust 版完整度。

Swift 版相对 Rust 版尚未覆盖：MuPDF/ofd-core 的多格式原生渲染与页尺寸契约、完整后台渲染线程与双层 LRU 纹理缓存、
带回滚和启动确认的在线安装、Swift 版 CI 签名发布、字体设置、复杂 PDF 合并中的链接/图层/表单保真。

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
CI（GitHub Actions）运行回归测试后构建两个架构。在打 `v*` tag 时，将两个 zip 发布到 Release。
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

- PDF 编辑适用于未加密、未签名且允许修改的 PDF。裁剪只调整可见区域，框外内容仍保留在 PDF 中。提取页面和合并进来的页面保留表单外观，表单值随页面固定。文字选择和文字标记需要 PDF 自带的文字层。只有扫描图像的页面可以使用画笔和文本框。书签和搜索尚未实现。

