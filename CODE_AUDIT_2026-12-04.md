# SmartPDF Pro 全量代码审核报告

- **审核日期**：2026-12-04
- **代码版本**：v0.3.6（HEAD `301de7f`，工作区干净）
- **审核范围**：`src/` 全部 14 个源文件，约 11,545 行 Rust
- **审核方式**：三路并行逐文件深审 + 独立交叉验证 + `cargo check` + `cargo test`（dev/release 双模式）

---

## 〇、修复状态（2026-12-04 当日更新）

**审核发现的问题已全部处理完毕**（1 项经评估保持现状，见下）。改动 5 个源文件，+181 / -22 行；`cargo check` 零告警；`cargo test` 与 `cargo test --release` **均 83 通过 / 0 失败**（原为 79/1）。CI 阻断已解除。

| 编号 | 问题 | 状态 | 实际改动 |
|---|---|---|---|
| P1-1 | 中文 FreeText 文字丢失 | ✅ 已修 | `annotations.rs` 注册系统 CJK 字体加载器（`+41` 行） |
| P2-1 | 0 页演示 | ✅ 已修 | `app.rs` 演示面板增加空文档/越界页退出判断 |
| P2-2 | 字体枚举 panic | ✅ 已修 | `app.rs` 改用底层 `CTFontCreateWithName` 自行判空 |
| P2-3 | 窗口还原 frame | ✅ 已修 | `sysmenu.rs` 先只读判断再取用 |
| P2-4 | openFile 无条件 YES | ✅ 已修 | `sysmenu.rs` 校验路径存在性与扩展名，附单元测试 |
| P2-5 | Mutex 中毒 panic | ✅ 已修 | `sysmenu.rs` 统一 `recover_lock` 从中毒状态恢复 |
| P2-6 | RTL/竖排 caret | ⚠️ 保持现状 | 纯逻辑推演、无复现案例；强改高风险、可能回归现有 3 个选区测试 |
| P2-7 | 草稿静默丢弃 | ✅ 已修 | `annotation_ui.rs` 找不到 tab 时用 `restore_draft` 放回 |
| P2-8 | page_count 负值 | ✅ 已修 | `document.rs` 用 `try_from` + `render_page` 前置校验 |
| P2-9 | 多入口重复投递 | ✅ 已修 | `sysmenu.rs` 按规范化路径 + 1 秒时间窗去重 |

**P1 根因（实验确认）**：`mupdf-sys 0.8` 构建时无条件启用 `TOFU_CJK`，内置 CJK 字体未编入库。含汉字的 FreeText 合成外观时 `fz_new_cjk_font` 失败，异常被 `fz_catch` 静默吞掉（仅 warning），批注没有 `/AP`，另存后文字不可见。修复方式是注册 `FontLoader` 从系统字体（实际命中 `STHeiti Light.ttc`）提供 CJK 字形；中英混排正常（中文走 `/Song` CID、Latin 走 `/Helv`）。

**未做 git commit / push**（四毛的规则：不明确要求就不提交）。工作区改动可直接测试验证。

---

## 一、总体结论（审核当时）

**没有 P0（必崩/数据丢失）问题。** 核心渲染层（`document.rs`/`tab.rs`/`page_edit.rs`）质量高，边界保护、坐标变换、缓存失效机制都经过仔细处理，并配有较完整的单元测试。

审核时发现 **1 个 P1**（已被仓库自带测试证实的真实缺陷）和 **9 个 P2**（其中 4 个为存疑项）。

| 严重度 | 数量 | 说明 |
|---|---|---|
| P0 | 0 | 无 |
| P1 | 1 | 中文 FreeText 另存后文字丢失，测试稳定失败 |
| P2（确定） | 5 | 0 页演示、字体枚举 panic、Window 还原 frame、openFile 返回值、Mutex 中毒 |
| P2（存疑） | 4 | RTL 选区、草稿丢弃、page_count 负值、多入口重复投递 |

**审核当时的提示**：`cargo test` 为 79 通过 / 1 失败，CI 会阻断——该问题现已修复（见第〇节）。

---

## 二、P1 — 必须处理

### P1-1 中文 FreeText 批注另存后文字不可见

- **位置**：`src/annotations.rs:794`（`add_free_text_annotation` 调用），配合 `src/annotations.rs:811-829`（未设置字体即 `update()`）
- **现象**：添加含中文的 FreeText 文本框，保存/重开 PDF 后，外观流中没有文字；`to_text()` 提取结果为空字符串。
- **证据**：仓库自带测试 `annotations::tests::chinese_free_text_remains_visible_after_reopening`（`src/annotations.rs:1608-1652`）在本机 **dev 和 release 双模式均稳定失败**，panic 于 `src/annotations.rs:1640`，断言 `displayed.contains("中文文本框")` 不成立，`displayed` 为 `""`。
- **触发条件**：添加 FreeText 批注且文本含非 Latin 字符（中文等）。
- **根因判断**：`add_free_text_annotation` 只设置矩形与 contents，未指定字体；MuPDF 生成 appearance stream 时需要一个含 CJK 字形的字体。已核实 `mupdf-sys 0.8.0` 源码包含 `DroidSansFallback` CJK 字体资源（`mupdf/Makefile:207-208`），因此**倾向于代码未正确设置字体**，而非构建资源缺失（存疑度：中）。
- **修复方向**：在 `object.update()` 前，用 `set_text_font` / `set_default_appearance` 指定嵌入了 CJK 字形的字体；或显式调用 MuPDF 的 CJK fallback 字体加载路径。
- **附带风险**：CI 会跑该测试，当前状态下每次 push/tag 的 CI 都是红的。

---

## 三、P2 — 确定性问题

### P2-1 空文档进入演示模式显示"渲染失败"而非退出
- **位置**：`src/app.rs:1391-1393`（`presentation_panel`）
- **现象**：0 页文档（`page_count == 0`）进入演示后，`lo = 0.saturating_sub(1) = 0`，`hi = (0+1).min(0) = 0`，循环 `0..=0` 对空文档请求渲染第 0 页；`texture_exact` 取不到纹理，界面显示"页面渲染失败"。
- **为何绕过现有保护**：`app.rs:1369` 只检查活动标签存在；`app.rs:1377` 检查页尺寸，但 0 页时 `page_size_pt` 返回 A4 兜底 `(612,792)` 恒大于 0，两道保护都失效。
- **触发条件**：打开 0 页 PDF/EPUB/CBZ 后按 ⌘Return / F5 进入演示。
- **修复方向**：`presentation_panel` 开头判断 `page_count == 0 || page >= page_count` 即调用 `exit_presentation` 并 return；渲染前增加 `lo <= hi` 裁剪。
- **说明**：经独立验证，此路径为渲染报错而非崩溃，故定 P2。

### P2-2 字体设置窗口可因单个字体名解析失败而 panic
- **位置**：`src/app.rs:1707`（`family_path` 中的 `CTFont::with_name`），调用源 `src/app.rs:1693`（`list_system_fonts` 对每个家族名调用）
- **现象**：`CTFont::with_name` 在 `objc2-core-text 0.3.2` 内部实现为 `ret.expect("function was marked as returning non-null, but actually returned NULL")`（已核对生成源码 `CTFont.rs:248-249`），失败即 panic。系统枚举出的任一字体家族名无法解析，点开「字体设置」窗口即崩溃。
- **触发条件**：系统字体列表存在 `CTFontCreateWithName` 无法解析的家族名（第三方/损坏字体、特殊本地化名）。用户机器上装有 Kingsoft 等第三方字体，风险实在。
- **修复方向**：改用 `CTFontDescriptor::with_name_and_size` + `CTFont::new_with_descriptor`（返回 `Option`）判空；或调用底层 C 函数自行判空。

### P2-3 窗口缩放还原 frame 可能永久丢失
- **位置**：`src/sysmenu.rs:592`（`ZOOM_RESTORE.take()`）
- **现象**：`take()` 先把保存的还原 frame 取走；若后续逻辑提前 return，保存值已丢，下次双击会把"已放大"的 frame 当作还原目标，窗口再也回不到原尺寸。
- **需修正的误判**：初次审查认为 `screen == None` 的 return 会丢值；经独立核对 `src/sysmenu.rs:593-603`，`take()` 的返回值只在 `Some(saved)` 分支使用，该分支不检查 screen；只有 `target == None`（本就无值）时才走到 screen 检查。**因此该 return 路径不成立。** 但 `take()` 先于其他潜在提前退出（如 `NSAnimationContext` 相关失败）的模式仍有风险，且语义上应先确认可继续再取走，故保留为 P2。
- **触发条件**：还原过程中出现任何提前退出。
- **修复方向**：确认动画可启动后再 `take()`；或提前 return 前把值写回。

### P2-4 `application:openFile:` 无条件返回 YES
- **位置**：`src/sysmenu.rs:359-370`
- **现象**：仅当路径文本非空时入队，但无论路径是否为空、文件是否存在、扩展名是否受支持，都返回 `Bool::YES`。Apple 文档约定该返回值表示"文件已成功打开"，返回 YES 会让 LaunchServices 认为交付成功，不再尝试其它处理器或回退路径。
- **触发条件**：通过文件关联打开已失效（被删除/移动）或不受支持的文件。
- **修复方向**：校验路径存在性与扩展名后再决定 `YES/NO`，至少在空路径时返回 `NO`。

### P2-5 命令通道 Mutex 中毒后大规模 panic
- **位置**：`src/sysmenu.rs:101-115`（`send()` 与 `take()`）
- **现象**：对全局 `TX/RX` 直接 `.lock().unwrap()`。一旦持锁期间发生 panic（OOM、下游 `request_repaint` 恐慌等），此后每次菜单点击、每帧取命令都会 panic。
- **触发条件**：低内存或原生回调异常路径。
- **修复方向**：改用 `.lock().unwrap_or_else(|e| e.into_inner())`。

---

## 四、P2 — 存疑项

### P2-6 RTL/竖排文字的 caret 间隙可能落在错误一侧
- **位置**：`src/text_selection.rs:136-156`
- **现象**：`caret` 用字形自身 `ul→ur` 的 advance 与相邻字形相对方向判断"是否插到字形之后"；对 RTL/竖排文本，端点落在首字/末字外侧时，可能把间隙算到行内而非行首/行尾，导致漏选或误选首/末字符。
- **存疑原因**：未用真实 RTL/竖排 PDF 复现，为逻辑推演。常见中文横排不受影响。
- **修复方向**：结合相邻字形推进方向单独处理行首/行尾端点。

### P2-7 草稿所属 tab 找不到时被静默丢弃
- **位置**：`src/app/annotation_ui.rs:993-998`
- **现象**：先 `take()` 草稿再按 path 查 tab，查不到时直接 `return`，草稿连同用户输入文字丢失且无提示。
- **存疑原因**：正常 UI 流程有 `close_annotation_dialog` 保护，异常路径才可触发。
- **修复方向**：查找失败时把草稿放回或提示用户。

### P2-8 `page_count` 负值转 usize 导致巨量分配
- **位置**：`src/document.rs:161`、`src/document.rs:171`
- **现象**：`inner.page_count()` 返回 `i32`，直接 `as usize` 未校验符号；若为负值会变成极大 usize，`Vec::with_capacity` 触发不可捕获的分配失败；`render_page` 侧 `page_idx as i32` 超大索引会回绕为负数。
- **存疑原因**：MuPDF 的 `fz_count_pages` 语义恒非负，需 fuzz 才能构造负值；应用内调用方已做钳制。
- **修复方向**：`usize::try_from(inner.page_count()?)`；渲染前校验 `page_idx < page_count`。

### P2-9 三个文件打开入口同时安装，理论重复投递
- **位置**：`src/sysmenu.rs:359-410`（`application:openURLs:` / `openFiles:` / `openFile:`）
- **现象**：三个回调都走 `enqueue_open_paths`；若同一次打开触发两个入口，会排队两个 `SysCmd::OpenFiles`。
- **缓解事实**：`app.rs:455` 的 `open_path()` 用 `canonicalize()` 去重，不会开出重复标签，仅状态栏消息被覆盖。
- **存疑原因**：AppKit 实现 `openURLs:` 后优先走它，实际重复概率低。
- **修复方向**：`enqueue_open_paths` 或 App 侧按规范化路径做短时间窗去重。

---

## 五、已排除的误报（交叉验证确认非 BUG）

| 项 | 排除理由 |
|---|---|
| `src/document.rs:294` pixmap stride 越界 | 核对 mupdf 0.8 `pixmap.rs:159-160`：`width * n == stride`，`to_pixmap(alpha=true)` ⇒ n=4，`x*4` 索引安全 |
| `src/annotations.rs:452` undo 索引越界 | 调用方 `apply()` 有 `cursor > 0` / `cursor < len` 保护（`annotations.rs:248-252`） |
| zoom NaN | `app.rs` 所有 zoom 写入点均 `.clamp(0.05, 8.0)` |
| `page_edit.rs` 重排/旋转/裁剪 | 置换校验、`rem_euclid` 归一化、CTM 逆变换均正确，8 个专项测试通过 |
| 页面删除 xref 清理（`delete.rs`） | 删除前完成索引校验，`visited` 防环，draft 副本操作不污染主文档 |
| 打印模块（`printing.rs`） | NSData 拷贝内存、Pixmap 长度一致、窗口生命周期与 observer 移除正确 |
| 文件关联首帧竞态 | `init_channel()` 在 AppKit 事件循环前调用，时机正确 |

---

## 六、编译与测试实测

- `cargo check`：**通过，零警告**（耗时 2m04s）
- `cargo test`：dev 模式 **79 passed / 1 failed**（失败项：中文 FreeText）
- `cargo test --release` 单测重跑：同样失败，排除优化级别差异

---

## 七、处理顺序（均已完成）

1. ✅ **P1-1**：中文 FreeText 字体问题（CI 红灯已解除）
2. ✅ **P2-2**：字体枚举 panic
3. ✅ **P2-1**：0 页演示边界
4. ✅ **P2-4 / P2-5**：文件关联与命令通道健壮性
5. ✅ **P2-3**：窗口还原 frame
6. ✅ **P2-7 / P2-8 / P2-9**：存疑项中的健壮性改进
7. ⚠️ **P2-6**：RTL/竖排 caret — 评估后保持现状（见第〇节）

---

*审核阶段未修改源码；后续修复改动 5 个源文件，均已通过 dev/release 双模式全量测试。未执行任何 git 提交或推送操作。*
