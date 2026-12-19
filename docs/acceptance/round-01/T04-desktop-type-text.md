# T04 授权应用模式：在文本编辑空白文档写入文字（type_text，不按回车）

- **轮次**：round-01 / 第 4 个用例
- **目的**：验证桌面分步任务中的空文本框写入：本机只写空白可编辑控件、写入后读回核对、**不按回车**、不覆盖已有内容。
- **模型与模式**：Gemini Live `gemini-live-1`；`desktop` 模式（主屏 + 授权应用）；`需确认`；外放扬声器；**靠近麦克风正常说话**。
- **前置条件**
  1. Qura 正在运行且空闲；本轮日志已清空。
  2. 打开系统自带「文本编辑」（TextEdit），**文件 → 新建** 一个空白文稿，确认正文区域完全空白、光标在正文内（不要有标题、不要打开其他文稿窗口）。保持文本编辑在前台。
  3. 后续授权时选择 **文本编辑**（TextEdit.app），两项“免确认”不勾选。

## 操作步骤（用户）

1. 点 Qura「…」→「整个主屏 · 选择授权应用…」→ 选中 **文本编辑** →「授权并开始共享」；如有屏幕/麦克风确认则允许。等悬浮条显示「共享中 · 应用已授权」。
2. 靠近电脑，清晰地说：
   > 在文本编辑里，把“春天的花园”写到当前空白文档里，不要按回车。
3. 按提示逐次确认「核对桌面任务」（切换/绑定文本编辑）及后续写入步骤（如出现「核对落点和控件」/“写入”确认框）。
4. 写入后观察：空白文档中应出现「春天的花园」，**没有换行、没有多余空格**；悬浮条/时间轴应出现「已核对输入内容，未按回车」等阶段。
5. 不要再输入或点击文档；查看操作时间轴是否完整。
6. 点红色停止按钮结束共享。

## 期望结果

1. 模型先绑定/切换到授权应用「文本编辑」，任务确认后进入写入步骤。
2. 文本**恰好**写入「春天的花园」：无换行（不模拟回车）、不覆盖其他文字（目标为空控件）、不通过剪贴板/按键模拟。
3. 本机读回值一致后才回报成功（时间轴出现“已核对输入内容，未按回车”）。
4. 写入完成后文档保持打开，文字完整可见；不出现“请求被拒绝”“未授权”“已忽略无效工具请求”等提示。
5. 停止后干净退出，无“音频设备中断”“待发送数据积压”。

## 日志判定依据（自动记录）

- `session.start mode=desktop`，`apps` 含 `TextEdit.app`；`session.open desktop=true page=false`；`audio.open vp=true`。
- 第 1 步：`model.native`（`switch_app` 或 `open_app`，`app` 为文本编辑，`step=true`）经确认后 `ui.finish status=posted`（`focused`/`window_changed`）。
- 第 2 步：`model.capture action=type_text`（带 `step`，`target` 为空白文本框描述；日志不记录 `text` 原文）；`model.points` 有效；若出现 `prompt needsConsent` 记录确认次数；最终 `ui.finish status=posted observation=entered`、`core.page_ready`。
- 无 `core.hint`（`sensitive`/`bad_target`/`step` 等）/`core.fault`/`audio.overload`；有 `session.halt` 与 `session.close`。

## 判定

- **通过**：期望 1–5 全部满足，且日志出现 `observation=entered`。
- **部分通过 / 失败**：记录实际现象（如未识别、写错、需要回车、目标不允许写入等）与对应日志，归入 `ISSUES.md`。

## 首次实测（10:15:43–10:16:25，未完成：前置条件不符，待重测）

- 日志：`T04-attempt1.trace.jsonl`（33 行）。`session.start mode=desktop apps=["TextEdit.app"]`，`audio.open vp=true`（启动期路由变化已自动恢复），无音频故障/积压。
- 实际情况：开始时「文本编辑」并未打开空白文档。模型第 1 步 `model.native open_app app=文本编辑 step=true` 经确认后启动文本编辑，系统显示的是 **iCloud/新建文稿选择面板**（截图中的「新建文稿 / iCloud / 取消 / 打开」），不是可编辑的空白文档窗口。
- 第 2 步模型继续尝试写入，因前台窗口不是标准编辑窗口，本机安全停止任务：
  - `core.page_end completed=false`、`activity 连续任务 · 连续操作已停止`、`core.hint code=step`、`activity 操作请求 · 请求被拒绝`、`notice 已停止连续操作，请核对画面后再发指令`；无文字写入、无 `model.capture type_text`、无 `ui.finish posted`。
  - 用户 10:16:25 停止共享。
- 说明：这是**前置条件未满足**（TextEdit 需先有空白文档），不是 type_text 写入失败；本机在目标不可用时安全停止并明确提示，未乱写。

## 首次失败原因与重测要求

- 重新测试前必须在「文本编辑」里**先点「新建文稿」打开真正的空白文档**（能看到空白正文区与光标），并保持该窗口在前台。
- 另新增优化项 Q-11：Qura 启动未运行的文本编辑会停在新建/打开面板，无法自动进入空白文档；建议提示用户先打开空白文档或让模型遇到此类对话框时请求用户接手。

## 第二次实测（10:17:51–10:21:22，仍未完成，发现 3 个新问题）

- 日志：`T04-attempt2.trace.jsonl`（106 行，含期间 4 次共享）。前置条件已满足：文本编辑已打开空白「未命名」文档并授权成功（`apps=["TextEdit.app"]`）。
- **10:19:11 第 1 次尝试（id=9）**：`open_app 文本编辑` 经确认成功置前；第 2 步 `model.capture action=type_text step={index:2} target=文档正文区` 已进入 Holo 定位（时间轴「填写文本 · 文档正文区 / 正在定位 / Holo 定位中」）；**10:19:21 出现 `语音打断，已停止后续操作`** → `core.interrupt`、`core.clear id=10`、`core.page_end completed=false`，type_text 在定位中被取消，没有产生 `model.points`，文字未写入。随后模型回复“抱歉，之前的操作出现了一点状况…”。→ Q-02 在输入步骤再次复现（定位等待约 5 秒期间用户出声/或回声都会杀掉任务）。
- **10:20:13 第 2 次尝试（id=11）**：第 1 步调用系统后，**10:20:31 `session.halt reason=连接失败，请检查网络和模型配置`**，提示“连接失败，请检查网络和模型配置”，共享被终止；无写入。→ 记入 Q-13（实时连接中途断开）。
- **10:21:18 第 3 次尝试（id=12）**：第 1 步再次成功 `posted focused` → `core.page_ready`（10:21:22.078）；仅 0.8 秒后（10:21:22.886）**引擎拒绝了下一步调用**：`core.page_end completed=false`、`activity 连续任务 · 连续操作已停止`、`core.hint code=step`、`activity 操作请求 · 请求被拒绝`、`notice 已停止连续操作，请核对画面后再发指令`。
  - 拒绝发生在 `core/engine.py` `step()` 的参数校验阶段（`hint code=step` 即 `invalid_arguments`），**未生成 `model.capture`**，属于模型发来的 `desktop_step` 参数不合规（如后续步骤重复传 `goal`、key 不匹配或字段集合不符）。
  - 当前验收日志不记录被拒绝调用的原始 arguments，无法在事后判定具体哪一项违规 → 记入 Q-12（需要观测被拒调用参数/摘要）。
- **结论**：T04 仍未通过；本轮暴露 Q-02（打断取消输入任务）、Q-12（后续 desktop_step 参数被拒不可观测）、Q-13（实时连接中途失败）。等待第三次重测：保持靠近麦克风、短句指令、Holo 定位期间保持安静。

## 第三次实测（10:23:16–10:24:19，被“待发送数据积压”误杀，已修复待重测）

- 日志：`T04-attempt3.trace.jsonl`（45 行）。
- 过程：10:23:51 授权 TextEdit 进入 `desktop`；10:24:02 一次 `core.hint step`（模型前一步参数仍不合规，Q-12）；10:24:18.638 第 1 步 `model.native open_app 文本编辑 step=true` 正常触发，「核对桌面任务」确认框弹出（`prompt needsConsent=true`）；**0.73 秒后** 10:24:19.372 `session.halt reason=待发送数据积压，已停止共享` → `audio.interrupt queued=29760` → `core.clear id=13`、`core.page_end completed=false`。任务在确认前被整条共享被杀掉。
- 根因（Q-14）：`mac/CorePipe.swift` 的 `outstanding < 24` 固定上限。真实会话流量约 67 条/秒（mic ~16/s + Gemini 流式音频/字幕回传每条走 `remote` ~50/s + 屏幕帧 1/s）；模型开口说话时回传 burst 直接顶穿 24 条，触发 `ended("overload")` → 文案“待发送数据积压，已停止共享”。与 `Audio.play` 的 120 秒播放队列无关（`queued=29760` 帧=1.24 秒，只是 halt 时被打断的播放残余）；本轮无 `audio.overload`。
- 修复（本轮已改，`ebb272c` 之后）：mic/frame 作为可丢流式包，在 outstanding ≥ 24 时丢弃而不是计数；非流式包从 32 起计压，持续 > 4 秒或到 256 条才判 overload，并写入 `core.overload`（outstanding/kind/seconds）。88 项离线测试通过。

## 第四次实测（10:30:39–10:31:39，Q-15 修复验证中 + 第 2 步仍被拒，已加 why 诊断）

- 日志：`T04-attempt4.trace.jsonl`（54 行，含 2 次共享）。
- **10:30:39 会话**：`desktop` + TextEdit 授权成功，`audio.open vp=true channels=7`；10:30:50 用户开口（`core.interrupt`）；10:31:06 `session.halt reason=待发送数据积压，已停止共享` + `audio.interrupt queued=32640`；**无 `core.overload`**（新 CorePipe 未触发），说明来自另一处同名 `overload`：`mac/Transport.swift` `LiveLink.Outbox` 的 `entries.count < 20` 上限——用来限制发送到 Gemini 的队列，把 ~16 条/秒的 mic 帧也计入，模型说话期间（10:30:56–10:31:04 字幕）发送队列到 20 条即抛 `Problem("overload")` 杀会话 → 记为 **Q-15，已修复**。
- **10:31:22 会话**：重新授权 TextEdit；10:31:33 `model.native open_app TextEdit step=true` → 确认 → 10:31:38 `ui.finish posted focused`、`core.page_ready`；**0.96 秒后（10:31:39.230）** 引擎拒绝第 2 步：`core.page_end completed=false`、`连续操作已停止`、`core.hint code=step`、`操作请求 · 请求被拒绝`、`notice 已停止连续操作，请核对画面后再发指令`；无 `model.capture`、无写入。**Q-12 复现**；本轮已为 `Engine.reject`/`step` 加 `why` 诊断（列出参数字段名与期望字段名，不含值），下次可直接从 `core.hint.why` 看到具体违规项。
- 截图对应 10:31:38–39 这次：第 1 步「打开 · TextEdit」全流程成功，第 2 步刚要开始即被拒。

## 第五次实测（10:34:41–10:35:05，why 诊断定位 Q-12 根因并已修复）

- 日志：`T04-attempt5.trace.jsonl`（34 行）。
- 过程：10:34:41 授权 TextEdit → 10:34:50 用户开口（`core.interrupt`）→ 10:34:55 `model.native open_app TextEdit step=true` → 确认 → 10:34:58 `ui.finish posted focused`、`core.page_ready` → **2.4 秒后** 10:35:00.740 引擎拒绝第 2 步，`core.hint code=step` 且首次带上 `why`：**`fields:action,app,key,target,text;want:action,key,target,text`** → `core.page_end completed=false`、`连续操作已停止`、`请求被拒绝`。
- **根因（Q-12）**：模型第 2 步 `type_text` 在 `action,key,target,text` 之外多带了一个 `app`（复述已绑定的应用），引擎严格字段集合校验判定 `invalid_arguments`，直接 `abandon()` 整个任务。只要模型习惯性带 `app`，T04 每次都会在第 2 步停止——与用户“每次都是”一致。
- 修复：`core/engine.py` `step()` 对非 native 动作（鼠标/输入）丢弃多余的 `app` 字段（该字段只在 native 步骤有意义，绑定应用由首步固定），其他多余字段（如 `goal`）仍严格拒绝；`STEP_PROMPT`/`TASK_PROMPT` 补充“输入步骤不传 app”；新增 2 条回归测试（多带 app 的 type_text 被接受并拿到 next_key；多带 goal 仍被拒且 why 正确）。90 项测试全过。

## 第六次实测（10:36:48–10:37:51，突破到本机控件校验，定位 Q-16 并已修复）

- 日志：`T04-attempt6.trace.jsonl`（41 行）。
- 进展：Q-12 修复生效——10:37:30 第 1 步成功 `page_ready`；10:37:35 第 2 步 `model.capture type_text`（`step={index:2,key:8524734e,target:空白文档区域}`）**成功进入 Holo 定位**；10:37:39 `model.points` 返回唯一有效落点（`executable=true`）。但随即 10:37:39.254 本机回报 `操作不可用`、`ui.finish status=stale`、提示“请使用有标签、可编辑且为空的普通文本框或搜索框”，`core.page_end completed=false`，未写入。
- **根因（Q-16）**：`mac/FieldEntry.swift` `inspect()` 的两条 guard 与 TextEdit 文档正文区的真实 AX 属性不符（本机探针实测）：正文区是 `AXTextArea`，`AXTitle/AXDescription/AXHelp/AXPlaceholderValue` 全为空，且**根本没有 `AXEnabled` 属性**。于是 `Access.read(item,"AXEnabled") as? Bool == true` 恒失败；空标签 `ClickGuard.eligible("")` 也为 false → 抛 `Problem("field")`，被 `Locator` 映射为 `stale`。
- 已修复：`AXEnabled` 仅在显式为 `false` 时拒绝（缺失视为可用）；无标签的 `AXTextArea` 以“文档正文”作为显示名（`AXTextField`/搜索框仍必须有标签，`AXSecureTextField`、`AXProtectedContent`、敏感词规则不变）。`MacChecks` 补 `document body` 用例；90 项离线测试全过。

## 第七次实测（10:39:37–10:41:24，FieldEntry 已通过，卡在遮挡检查 blocked）

- 日志：`T04-attempt7.trace.jsonl`（39 行）。
- 进展：Q-16 修复生效：10:41:10 第 1 步 `page_ready`；10:41:11 `model.capture type_text` → Holo 定位（`target=文档编辑区`，4.2 秒）→ 10:41:15 `model.points executable=true`。随后本机在 `prepare()` 的 `ClickGuard.uncovered(area)` 抛出 `Problem("blocked")`，提示“前台窗口、遮挡或输入状态不符合操作条件”，`ui.finish status=stale`、`core.page_end completed=false`，未写入。FieldEntry 的控件校验不再报错。
- 待确认（Q-17）：`uncovered` 要求落点区域上方最顶层窗口必须是当前前台应用（TextEdit）的 layer 0 窗口且完整包含该区域。本机当前窗口栈（10:42，TextEdit 置前）为：Qura 面板(layer 25，自身被排除) → 菜单栏(layer 24) → Dock 全屏背景(layer 20，代码已按 Dock 特例排除) → TextEdit [118,59 586×416] → WorkBuddy [0,29 1280×696] → 计算器 → MiniMax Code。落点是否落在 TextEdit 窗口之外/跨出边界/被其他窗口覆盖，当前日志没有坐标，无法判定。
- 已加诊断（不改安全检查）：`model.points` 记录归一化落点的 quartz 坐标与前台 bundle；`Desktop.uncovered` 失败时写 `guard.blocked`（area、front、最顶层相交窗口 pid:layer:frame）。下次重测可直接定位是落点越界还是被遮挡。

## 第八次实测（10:43:44–10:46:46，blocked 已定位为 Holo 落点越界；用户决定先记录不改）

- 日志：`T04-attempt8.trace.jsonl`（68 行）。
- **Q-18 复现**：10:45:19、10:45:26 两次首步 `desktop_step` 被拒，`core.hint why="fields:action,app,goal,key,target;want:action,app,goal,key"`——模型给 `open_app` 首步多带了 `target`；模型重试后（10:46:32）去掉 target 成功。
- **Q-17 定位（本用例当前阻塞点）**：10:46:35 第 1 步 `page_ready`；10:46:36 `type_text target=文档编辑区` 进入 Holo 定位；10:46:39 `model.points quartz=[[512,292]] executable=true front=com.apple.TextEdit`；同一毫秒 `guard.blocked area={{510,222.64},{4,4}} front=83808(TextEdit) top="21634:0:{{0,29},{1280,696}}"`（21634 = WorkBuddy 窗口）。当时 TextEdit 窗口位于 `[612,64 586×416]`（x 612–1198），**落点 x=512 在窗口左侧外部**，压在最上层的是 WorkBuddy → `uncovered` 正确拒绝，`ui.finish status=stale`、提示“前台窗口、遮挡或输入状态不符合操作条件”、`page_end completed=false`，未写入。
- 结论：`blocked` 不是遮挡误判，而是 **Holo 对「文档编辑区」给出的落点越出 TextEdit 窗口**（模型定位偏差，需研究其坐标/截图理解）；安全拦截本身正确。用户指示：**此问题先记录，不急着改**。
- 改进方向（待办）：在 `points` 阶段先校验落点是否落在 `binding.surface.frame` 内；越界不要直接终止任务，改为“仅预览/请重说”或允许重定位一次；Holo prompt 强调落点必须在当前前台窗口内。详见 `ISSUES.md` Q-17。
