# 验收问题台账（round-01）

> 规则：每个问题记录「现象与日志证据、背景原因（代码位置）、预期改法、验收标准」。
> 原定「全部用例跑完后统一修复」；实测中危及会话/阻塞验证的问题（Q-12、Q-14、Q-15、Q-16）已先行修复并补测试，其余仍按台账在重构阶段处理（Q-17 经用户确认暂缓）。
> 进度与提交索引见 `PROGRESS.md`；产品目的与重构方向见 `../PRODUCT_DIRECTION.md`。

## Q-01 任务级确认缺失：同一任务后续点击仍逐次确认（用户重点反馈）

- **来源**：T02（用户明确反馈：“觉得应该直接点击无需用户确认。如果每次点击任务都要用户确认，软件没有太大价值”）
- **优先级**：高（直接影响产品价值）
- **现象与日志**：T02 中打开计算器后，点击「数字 7」弹出「核对落点和控件（控件：7 / 数字7按键）」要求二次确认（`prompt needsConsent=true`，`activity 等待你确认`）。T03 正常步进流程（10:13:26）同样在第 2 步 `desktop_step click` 弹出 `prompt 核对落点和控件（任务：…·第 2 步 / 应用：计算器 / 控件：7）needsConsent=true`，确认后才发出点击。用户期望任务确认一次后，同一授权任务内后续点击直接执行。
- **背景原因**：
  1. `mac/Locator.swift` 的单步鼠标路径（`capture` → `locateReview` → `Approval`）对每次 `locate_target` 点击都弹确认，这是安全设计（普通单步请求需确认）。
  2. 正常 `desktop_step`/`page_step` 任务的后续步骤本应免逐次确认，但 T02 中任务在 10:03:30 被语音打断清空（见 Q-02），模型退回单步 `locate_target click`，于是又触发单步确认。
  3. 产品层缺少“任务级确认一次，覆盖授权应用/授权页面内的后续鼠标与输入步骤（危险动作除外）”的明确策略实现。
- **预期改法**：
  - 在首次确认 `page_task`/`desktop_step` 任务时，把确认范围明确为“本次任务（≤8 步/90 秒）内、对已授权应用/框选页面、使用既有鼠标与输入能力的步骤”；后续普通 `click / double_click / right_click / hover / scroll / drag / type_text / search` 不再逐次弹确认（或提供“本任务不再确认”选项）。
  - 保留高风险确认：`close_tab`（除非授权时勾选免确认）、`close_window`、导航（`go_back/go_forward`，除非勾选 quick）、非授权应用、越出框选区域、敏感文本。
  - 单步（无任务）路径仍保持逐次落点确认，避免安全回退。
- **验收标准**：授权计算器后一个任务“打开计算器，点击数字 7”只需首次「确认开始」一次；点击 7 直接执行不再弹确认；`activity` 中第 2 步无 `等待你确认`，日志无二次 `prompt needsConsent`；关闭标签/窗口仍会要求确认。

## Q-02 语音打断无差别取消整个进行中任务

- **来源**：T02（日志 10:03:30）
- **优先级**：高
- **现象与日志**：T02 第 1 步完成后（`core.page_ready`），用户开口触发 `core.interrupt`，引擎 `abandon()` 同时清掉 `page_task`，时间轴「语音打断，已停止后续操作」、`core.page_end completed=false`；模型退化为单步 `locate_target click`（不再带 `step`），Q-01 二次确认随之出现，并出现 Q-03。T03（10:13:39）第 2 步完成后也再次复现「语音打断，已停止后续操作」+ `page_end completed=false`（尽管此时任务本应正常收尾），说明打断清任务不是偶发。
- **背景原因**：
  - `core/realtime.py` `_ali`：`input_audio_buffer.speech_started` 一律返回 `interrupt`/`turn_cancelled`；`_google`：`voiceActivity ACTIVITY_START` 与 `content.interrupted` 都返回 `interrupt`，**不区分“用户刚开始说话/补充指令”还是“明确打断当前播放”**。
  - `core/engine.py` `remote()`：`elif kind == 'interrupt': out += [info] + self.abandon()`，`abandon()` 无条件把 `pending` 与 `page_task` 一起清零；`step()`/`complete()` 的每步 `next_key` 依赖 `page_task`，清掉后任务不可恢复。
  - `mac/Controller.swift` 收到 `interrupt` 固定执行 `audio.interrupt(); bar.answers.hide(); locator.reset(); restore()`，同样不区分任务是否进行中。
- **预期改法**：
  - 打断语义分层：`voiceActivity` 起音仅用于音频/VAD 层（停掉当前播放或标记用户说话），不应直接 `abandon()` 一个正在等待确认/执行的多步任务；真正取消任务只由 `cancel_target`、停止按钮、紧急快捷键 `Ctrl+Opt+Q`、超时/步数上限、窗口或作用域校验失败触发。
  - 若用户在任务进行中说出新指令，应让模型基于当前任务上下文处理（继续、修改或显式 `finish`/`cancel_target`），而不是静默销毁任务。
  - 保留“播放中被用户真实插话打断”的体验：仅当有音频在播或单步任务时可即时 flush 播放。
- **验收标准**：执行“打开计算器，点击数字 7”第 1 步后，用户开口补充“点一下七”不会出现 `page_end completed=false` / 「语音打断，已停止后续操作」；任务继续进入第 2 步；而明确说“取消/停”或按停止/快捷键时任务被取消且不再执行。

## Q-03 任务取消后的旧 key 触发 `bad_tool`，提示不友好

- **来源**：T02（日志 10:03:41 `core.hint code=bad_tool`、`activity 操作请求 请求被拒绝`、`notice 已忽略无效工具请求`）
- **优先级**：中
- **现象与日志**：任务被取消后，模型携带旧上下文发起 `desktop_step`，引擎按 `step` 校验/`bad_tool` 拒绝；用户看到“请求被拒绝 / 已忽略无效工具请求”，模型也得不到可解释的失败原因去修正。
- **背景原因**：
  - `core/engine.py` `remote()` 对 `hint(code='bad_tool')` 会 `self.abandon() + [info]`；`realtime.py` `_google` 等对无法归属当前回合的工具调用/hint 返回 `bad_tool`。`step()` 依赖 `page_task.key` 一次性校验，任务被取消后任何旧 `desktop_step` 都落入拒绝路径。
  - 拒绝回复使用 `resume=False`（`reject()` / `abandon()`），模型没有机会解释或改正。
- **预期改法**：
  - `desktop_step` 在无活动 `page_task` 或 key 过期时，回传结构化失败结果（如 `status=rejected`, `reason=task_ended/stale_key`）而不是只发通用 `hint bad_tool`；Prompt 明确“无 next_key 即结束，不自行重试”。
  - 对已取消任务的迟到调用静默忽略或仅记内部日志，不向用户弹“请求被拒绝”干扰文案。
- **验收标准**：取消任务后不再出现 `core.hint bad_tool` 与“已忽略无效工具请求”；模型回复自然结束（说明已取消），不再尝试续跑旧步骤。

## Q-04 点击成功后本机观测为 `unchanged`（局部像素窗口过窄）

- **来源**：T02（10:03:40 `ui.finish status=posted observation=unchanged`、`notice 已发出操作 · 落点附近无明显变化`）
- **优先级**：中
- **现象与日志**：计算器点击数字 7 后界面确实显示 7，但落点附近的像素对比窗口（`Screen.swift` `Still.patch(around spot)`，96 pt 方形）没有覆盖远处显示区，本机返回 `unchanged`；提示可能让模型与用户误以为未生效，模型可能回答“不确定/没变化”。
- **背景原因**：`mac/Screen.swift` `Still.observation(after:spots:)` 只在落点周边做未压缩像素比较；`core/engine.py` `finish()` 将 `observation` 传给模型与字幕状态。对于“点按数字键 → 顶部显示区更新”这类合理交互，变化在窗口其他区域。T03（10:13:30）在 `desktop_step` 任务路径下同一动作返回了 `window_changed`（“窗口其他区域有变化”），说明任务路径能给出窗口级线索，而单步路径返回 `unchanged`，两条路径观测口径不一致。
- **预期改法**：
  - 观测分两层：保留落点局部变化判定（用于快速确认点击位置正确），增加窗口级/全屏级的轻量差异摘要（例如分块差分数或“其他区域有变化”）并在结果里提供 `window_changed` 或区域提示，由模型结合任务语义判断。
  - 调整文案：`unchanged` 改为“落点附近未见变化，其他区域可能有变化”，避免误导为失败；同时保证 `changed` 仍只作为“附近变化”证据、不宣称业务成功。
  - 为计算器点击、表单输入等场景补离线快照/像素单测。
- **验收标准**：计算器点击 7 后本机观测不再只给 `unchanged`（或模型能收到“显示区/其他区域变化”线索），模型能正确描述结果；安全语义不放松（无变化不重试、不自动改目标）。

## Q-05 应用选择器易误选（Home.app），授权对象展示不够醒目

- **来源**：T02（10:02:06 `session.start apps=["Home.app"]`，7 秒后手动停止；随后改为 `Calculator.app`）
- **优先级**：低
- **背景原因**：`mac/AppScope.swift` `choose(clicks:)` 使用 `NSOpenPanel`，允许多选 `.app` 且只显示面板列表；开始共享后状态栏只显示“应用已授权”，不展示已选应用名称；易误选同名/相邻应用。
- **预期改法**：授权前弹二次确认列出选中的应用名称与图标（或至少在悬浮条/菜单显著展示已授权应用）；提供快速重新编辑授权应用列表的入口（无需停止共享）。
- **验收标准**：选错应用时能在开始前从确认摘要发现并改正；开始后可见当前授权应用名。

## Q-06 `core.interrupt` 来源不可观测；空队列打断仍清播放/隐藏字幕

- **来源**：T01（2 次 `core.interrupt` 均为开口起音，未播放音频，见 `T01.trace.jsonl`）
- **优先级**：低（可观测性/体验细节）
- **背景原因**：`core/realtime.py` `_google` 将 `voiceActivity ACTIVITY_START` 与 `content.interrupted` 都映射为不带字段的 `interrupt`；`mac/Controller.swift` 收到后无论是否有播放/任务都执行 `audio.interrupt()`、`bar.answers.hide()`、`locator.reset()`。`audio.interrupt()` 在队列为 0 时不产生日志，难以判断是否真正截断。
- **预期改法**：事件携带 `source`（`activity`/`interrupted`）与当时 `queued` 帧数（或由音频层回传是否实际有播放）；仅在播放非空时 flush 音频与隐藏字幕；`locator.reset()` 仅在有活动单步任务时执行。
- **验收标准**：`trace.jsonl` 能直接区分起音与真实打断；Qura 未说话时用户开口不触发多余的播放清理与字幕隐藏。

## Q-07 验收日志空闲噪声

- **来源**：T01 / T02 日志（启动与每次空闲点击麦克风前出现 `session.halt(reason=reset, phase=idle)` + `session.close`）
- **优先级**：低
- **背景原因**：`Controller.halt()` 不判断当前是否真有会话即记录日志；`start()` 第一行 `halt()`、启动导航等路径都会调用。
- **预期改法**：`phase == .idle` 且无活动 source/locator 任务时跳过 `session.halt/close` 记录；或把 `reset` 与真实停止区分（debug 级别）。
- **验收标准**：trace 中每次用例只有一次 `session.halt`（停止共享）与对应 `session.close`。

## Q-08 长回答与上限边界未被覆盖

- **来源**：T01 观察（最长单段约 16 秒，未触发 120 秒积压上限与 10 分钟共享上限）；代码 `Audio.swift` 上限 120 秒、`Controller` watchdog 600 秒
- **优先级**：中（待补测试用例）
- **预期改法/后续测试**：追加用例覆盖 25–40 秒连续回答、超时停止、积压边界（模拟或真机）；评估 120 秒上限的提示是否应更温和（如自动降速/暂停而非直接停共享）。
- **验收标准**：长回答不触发误停，真正失控时提示明确且停止干净。

## Q-09 音频配置变化后重启引擎的播放连续性（代码审查观察）

- **来源**：T02 日志（10:02:08 `audio.config_change running=false age=0.27` → 10:02:10 `audio.config_restarted`）与 T02 后续会话（10:03:55 同样发生）；功能测试正常但存在理论风险
- **优先级**：低（待真机设备切换用例验证）
- **背景原因**：`mac/Audio.swift` 在启动 2.5 秒内收到 `AVAudioEngineConfigurationChange` 时等待后调用 `audio.start()` 重启引擎；`AVAudioPlayerNode` 已调度但未播放的 buffer 在引擎重启后可能需要重新 `play()`，本次因启动早期尚无播放所以未暴露。
- **预期改法**：重启成功后确保 `player.play()` 重新启动，并核对播放队列计数与实际播放状态；若在播放中发生真实设备切换则按既有策略停止并提示重开。
- **验收标准**：启动阶段路由抖动后音频立即正常（已通过）；耳机↔外放切换用例中无静音/重复播放。

## Q-10 语音距离远/识别失败时无明确反馈，模型给出误导性拒绝

- **来源**：T03 首轮（`T03-attempt1.trace.jsonl`）+ 用户复测反馈（“距离电脑太远，导致识别失败；靠近后成功”）
- **优先级**：中（体验/可诊断性）
- **现象与日志**：用户离麦克风较远时，Gemini 收到无效/截断语音，两轮只回复“抱歉，我无法操作桌面或执行查找本地项目的操作。”“抱歉，我无法操作应用或执行点击操作。”；既未调用工具，也没有“没听清/请靠近”的提示，用户与验收者都误以为权限或功能失效。
- **背景原因**：应用无本地 VAD/输入电平阈值提示与“未识别到语音/未听清”的反馈动作；模型在未听清时输出泛化拒绝；验收日志也未记录输入音量或用户话语转写（Gemini setup 未开启 `inputAudioTranscription`）。
- **预期改法**：
  - UI 侧利用已有 `MicConverter` 峰值（`level`）驱动悬浮条电平：长时间低信噪比/无有效语音时提示“请靠近麦克风再说一次”；对识别失败的请求给出轻提示而非沉默。
  - 模型提示词约束：未听清/指令含糊时只请求重复或确认，不要输出“我无法操作…”的泛化拒绝。
  - 可选：在验收模式记录输入电平摘要（不录原始音频）与输入转写摘要，便于判定识别问题。
- **验收标准**：远距离说话不再出现“我无法操作应用/桌面”的误导性回复；应用提示重说或靠近麦克风；正常距离（如 T01）不受影响。

## Q-11 启动带新建/打开面板的应用（文本编辑）无法进入可编辑文档

- **来源**：T04 首次实测（`T04-attempt1.trace.jsonl`，10:15:55–10:16:01）
- **优先级**：中
- **现象与日志**：文本编辑未运行时，`desktop_step open_app 文本编辑` 启动后停在「新建文稿/iCloud」选择面板；模型下一步继续尝试写入被本机以 `core.hint code=step` + “连续操作已停止”安全拒绝。任务失败并非不安全，但用户需要手动操作后再重试。
- **背景原因**：`mac/AppScope.swift` `open_app` 只负责启动/激活应用并确认前台窗口；`Locator` 后续要求标准可编辑窗口；文本编辑等应用启动后先弹新建/打开面板（AX 角色/子窗口与普通编辑窗口不同），当前没有识别并处理这类启动对话框。
- **预期改法**：
  - Prompt/文档层面提示：涉及文本编辑等应用时，先由用户打开空白文档，再由 Qura 用 `switch_app` 绑定；或模型识别到前台是打开/新建面板时用 `finish` 结束并请求用户处理。
  - 可选：应用启动后若检测到 `AXSheet`/打开面板，提示“请先新建空白文稿后再说一次”。
- **验收标准**：不会再出现面板状态下硬写入；用户能得到明确“请先新建空白文档”的指引，或应用能自动完成新建空白文稿。

## Q-12 【已修复·待重测】后续 `desktop_step` 参数被引擎拒绝（`code=step`）

- **来源**：T04 第二次实测（`T04-attempt2.trace.jsonl`，10:21:04 与 10:21:22）
- **优先级**：高（直接阻塞 type_text 写入任务）
- **现象与日志**：第 1 步打开/绑定文本编辑成功进入 `page_ready` 后 0.8 秒内，引擎即拒绝下一步：`core.page_end completed=false`、`activity 连续任务 · 连续操作已停止`、`core.hint code=step`、`notice 已停止连续操作，请核对画面后再发指令`；全程没有 `model.capture`，说明在 `Engine.step()` 参数校验即被拒（`reject(call, 'step', 'invalid_arguments')`），type_text 从未开始。
- **背景原因**：
  - `core/engine.py` `step()` 对每步参数集合有严格白名单：`fields = {action, key, target}` + `text`（输入时）+ `app`（原生动作时）；`goal` 只允许首步；`key` 必须等于上一步 `next_key`；任一不符即 `invalid_arguments` 并 `abandon()` 整个 `page_task`。
  - Gemini 在多步任务中容易在后续步骤继续携带 `goal`、或把目标/动作写成其它字段，一次不合规就使整项任务终止（过于严格且无重试机会）。
  - 验收日志只在 `model.capture` 阶段记录，被拒调用无任何字段摘要，无法诊断具体违规项。
- **预期改法**：
  1. 日志：在 `Engine.reject`/`step` 拒绝时记录被拒 `name`、`action` 与参数键集合（不记录敏感文本），包括 `reason`（如 `goal_not_allowed`/`stale_key`/`bad_field`）与当前 `step.index/key`，归档后可直接定位。**（已实施：`reject(..., why=...)`，`hint` 带 `why`；`Controller.traceEvent` 记入 `core.hint.why`，含 `fields:...;want:...` 等符号原因。）**
  2. 容错：对后续步骤误带 `goal`（内容与任务 goal 相同）做忽略而非直接整任务失败；`key` 允许仅一次 N-1 容错或明确回传 `invalid_arguments` 让模型在同一任务内纠正一次，而不是 `abandon()`。
  3. Prompt：在 STEP_PROMPT 用更强约束/示例强调“后续步骤仅 `{action,key,target,text}`，不带 goal/app”。
- **验收标准**：type_text 第 2 步能被正常接受并生成 `model.capture`；若模型真发错参数，日志能给出具体违规字段；不因可纠正的小错终止整个任务。

- **根因确认（T04 第五次实测，`T04-attempt5.trace.jsonl`）**：新加的 `core.hint.why` 给出 `fields:action,app,key,target,text;want:action,key,target,text`——模型第 2 步 `type_text` 多带了 `app`（复述已绑定应用），被 `set(args) != fields` 拒为 `invalid_arguments` 并 `abandon()` 整个任务。**已修复**：非 native 动作忽略多余的 `app` 字段（绑定应用由首步固定，`app` 只对 native 步骤有意义），其余多余字段（如 `goal`）仍拒绝；prompt 补充“输入步骤不传 app”；回归测试 `test_followup_field_ignores_stray_app` / `test_followup_still_rejects_extra_goal`。

## Q-13 实时连接中途断开（“连接失败，请检查网络和模型配置”）

- **来源**：T04 第二次实测（10:20:31 `session.halt reason=连接失败，请检查网络和模型配置`）
- **优先级**：中（稳定性）
- **现象与日志**：任务第 1 步执行中，模型连接中断，共享被终止并提示该文案；随后手动重开可恢复（10:20:46 新会话正常）。日志仅记录 `session.halt` 与 `notice`，没有区分底层原因（网络、HTTP 429/5xx、provider GoAway/expired、token 过期等）。
- **背景原因**：`mac/Controller.swift` `link.receive` 遇到 `error`/`fault` 统一映射为 halt 文案；`core/engine.py` 对 `fault` 会置 `codec=None`；缺少错误码/原因分类记录。
- **预期改法**：在 `session.halt`/`core.fault` 日志中保留结构化 `code`（如 `network`/`http429`/`expired`/`protocol`）；对可重连错误提供“一键恢复当前共享（重新握手）”的轻量路径；文案区分“网络中断”与“配置/密钥问题”。
- **验收标准**：断线原因可从日志判断；短暂网络抖动后能一键恢复且不影响已授权作用域。

## Q-14 【已修复·待重测】“待发送数据积压，已停止共享”误杀正常会话（CorePipe 24 条固定上限）

- **来源**：T04 第三次实测（`T04-attempt3.trace.jsonl`，10:24:19）+ 用户反馈
- **优先级**：最高（会直接杀掉进行中的共享与已弹确认框的任务）
- **现象与日志**：弹出「核对桌面任务」确认框 0.73 秒后 `session.halt reason=待发送数据积压，已停止共享`，日志仅 `audio.interrupt queued=29760`，无 `audio.overload`、无 `core.fault`；随后 `core.clear`/`core.page_end completed=false`。
- **背景原因**：`mac/CorePipe.swift:68` `guard outstanding < 24 else { stop(); ended("overload"); return }` 是早期单请求-回执时代的保护，不适合现在持续流式链路：mic 约 16 条/秒、Gemini 流式音频/字幕每条经 `remote` 回传约 50 条/秒、屏幕帧 1 条/秒，合计约 67 条/秒；模型说话时瞬间 burst 顶到 24 即触发 `Problem("overload")`，文案映射为“待发送数据积压，已停止共享”。UI 上的“确认框弹出=成功”与 0.7 秒后的积压提示因此完全矛盾。
- **预期改法（已实施）**：`mic`/`frame` 视为可丢流式包，outstanding ≥ 24 时直接丢弃；非流式包从 32 条开始计时，持续超过 4 秒或达 256 条才停止会话，并写 `core.overload` 日志（outstanding/kind/seconds）便于事后判定。
- **验收标准**：模型说话 burst 期间不再出现“待发送数据积压，已停止共享”；若 core 真卡死 > 4 秒仍会安全停止并有日志；重测 T04 能顺利走到写入步骤。

## Q-15 【已修复·待重测】第二处“待发送数据积压，已停止共享”：LiveLink.Outbox 20 条上限误杀

- **来源**：T04 第四次实测（`T04-attempt4.trace.jsonl`，10:31:06）
- **优先级**：最高（用户说话+模型回话期间即触发停共享）
- **现象与日志**：`session.halt reason=待发送数据积压，已停止共享` + `audio.interrupt queued=32640`，无 `core.overload`、无 `audio.overload`、无 `core.fault`；用户 10:30:50 开口后约 16 秒发生。日志只有一处没记录的 overload 来源：`mac/Transport.swift:163` `LiveLink.Outbox.append`，`guard entries.count < 20 ... else throw Problem("overload")`。
- **背景原因**：Outbox 是发给 Gemini 的发送队列（串行 `ws.send`），上限 20 条。mic 帧约 16 条/秒也占位；模型说话/网络波动时发送短暂跟不上，1.2 秒的 mic 就能顶满 20 条，直接把共享 halt，文案与 CorePipe 的“积压”相同。
- **预期改法（已实施）**：`Outbox.append` 区分 mic 帧与控制包：`entries.count >= 20` 时 mic 帧直接丢弃（丢一帧语音可接受）；控制包上限提高到 64，只有控制包也堆到 64 才报 overload。
- **验收标准**：用户说话/模型回话并发期间不再出现“待发送数据积压，已停止共享”；`MacChecks` 覆盖 mic 丢帧与控制包 64 上限。

## Q-16 【已修复·待重测】TextEdit 文档正文区被本机 FieldEntry 拒绝（`AXEnabled` 缺失 + 正文区无标签）

- **来源**：T04 第六次实测（`T04-attempt6.trace.jsonl`，10:37:39）
- **优先级**：高（阻塞 type_text 写入验证；任何以 `AXTextArea` 承载正文的应用都会中）
- **现象与日志**：`model.capture type_text` → Holo 定位 4 秒 → `model.points executable=true` → 立即 `操作不可用`、`ui.finish status=stale`、提示“请使用有标签、可编辑且为空的普通文本框或搜索框”、`core.page_end completed=false`。全程无鼠标/键盘事件，未写入。
- **背景原因（本机 AX 探针实测 TextEdit `未命名` 窗口）**：正文区 `AXTextArea`：`subrole=""`、`title=""`、`desc=""`、`help=""`、`placeholder=""`、`value=""`（空）、`setValue=true`、`AXEnabled` 属性不存在。而 `mac/FieldEntry.swift` 的 `inspect()`：
  1. `Access.read(item, "AXEnabled") as? Bool == true` 对缺失属性恒为 false → 直接拒绝；
  2. `labels` 为空时 `label=""`，`permits` 内 `ClickGuard.eligible("")` 为 false → 拒绝。
- **预期改法（已实施）**：`AXEnabled` 仅在显式为 `false` 时拒绝（缺失视为可用）；无标签的纯 `AXTextArea`（非搜索、非安全、非保护内容）以“文档正文”作为显示名并照常走 `permits`（角色、子角色、敏感词、可写、空值、均满足）；`AXTextField`/搜索框仍必须有标签，安全边界不变。`MacChecks` 增 `FieldEntry.permits(role:"AXTextArea", subrole:"", labels:"文档正文", search:false)` 用例。
- **验收标准**：对 TextEdit 空白文档执行 type_text 能通过 `inspect()`，写后读回 `observation=entered`，文档中出现且仅出现指定文字；密码框、带敏感词的控件仍被拒绝。

## Q-17 【已定位·暂不改（用户指示先记录）】type_text 的 Holo 落点越出前台窗口，被 `Desktop.uncovered` 判 blocked

- **来源**：T04 第七次实测（`T04-attempt7.trace.jsonl`，10:41:15）
- **优先级**：高（阻塞 type_text 写入）
- **现象与日志**：FieldEntry 校验已通过（不再报 field）；`prepare()` 中 `ClickGuard.uncovered(area)` 抛 `blocked` → 提示“前台窗口、遮挡或输入状态不符合操作条件” → `ui.finish status=stale`、`page_end completed=false`。
- **背景原因（待确认）**：`Desktop.uncovered`（`mac/ClickGuard.swift`）取窗口栈中第一个与落点外扩 2pt 的 `area` 相交的窗口，要求 `pid == 前台应用`、`layer == 0` 且完整包含 `area`。本机 10:42 窗口栈（TextEdit 置前时）：Qura 面板(layer 25, 自身排除) → Menubar(24) → Dock 全屏 backdrop(20, 已排除) → TextEdit [118,59 586×416] → WorkBuddy [0,29 1280×696] → 计算器 → MiniMax Code。若 Holo 落点落在 TextEdit 窗口外/边界上，或与其它 layer 0 窗口相交，即 blocked。当前日志未记坐标，无法区分“坐标错误”与“真实遮挡”。
- **已实施诊断**：`Controller.traceEvent` 的 `model.points` 增加 `quartz`（落点坐标）与 `front`（前台 bundle）；`Desktop.uncovered` 失败时写 `guard.blocked`（area/front/frontApp/最顶层相交窗口 `pid:layer:frame`）。
- **实测证据（T04 第八次，`T04-attempt8.trace.jsonl`，10:46:39）**：`model.points quartz=[[512,292]] front=com.apple.TextEdit`；`guard.blocked area={{510,222.64},{4,4}} top="21634:0:{{0,29},{1280,696}}"`（WorkBuddy 窗口）。TextEdit 窗口当时位于 `[612,64 586×416]`，落点 x=512 在窗口左外侧。→ **不是遮挡误判，是 Holo 把“文档编辑区”定位到了窗口外**；`uncovered` 拒绝正确。
- **预期改法（待办，用户决定暂不改）**：
  1. 在 `points` 阶段先判断落点是否在 `binding.surface.frame` 内；越界时不终止任务，改为“仅预览 + 可重说/重定位一次”，避免每次 T04 都被 Model 偏差打断。
  2. Holo 定位 prompt 强化：坐标必须落在当前前台窗口的可见区域内；`type_text` 的目标是文档正文区（窗口内较大的文本区域）。
  3. 保留 `uncovered` 安全检查本身不动。
- **验收标准**：日志能判定落点是否在 TextEdit 窗口内；合法落点可完成写入，越界落点不再以难懂文案终止任务而是给出可重试提示。

## Q-18 【待修】首步 `desktop_step`（native）多带 `target` 被拒

- **来源**：T04 第八次实测（`T04-attempt8.trace.jsonl`，10:45:19、10:45:26）
- **优先级**：中
- **现象与日志**：两次 `core.hint code=step why="fields:action,app,goal,key,target;want:action,app,goal,key"`，随后模型重试去掉 `target` 才成功（10:46:32 `open_app TextEdit step=true`）。任务被拒会 `page_end completed=false`，用户看到“已停止连续操作”。
- **背景原因**：`core/realtime.py` `functions()` 的 `desktop_step` schema 把所有属性都列为 properties 且只 `required: ['action','key']`；Gemini 有时会把不相关字段也带上（`app` 之外又带 `target`）。`core/engine.py` `step()` 用 `set(args) != fields` 严格拒绝，与 Q-12（多带 app）同类。
- **预期改法**：对 native 动作（open_app/switch_app/select_window/restore_window/close_*/go_back/go_forward 等）忽略与动作无关的多余字段（`target/destination/text`，值不参与执行），类似 Q-12 对非 native 步骤忽略 `app`；仍严格校验有效字段与敏感内容。可同时在 schema 描述里注明“只填与 action 相关的字段”。
- **验收标准**：首步 native 带无关字段不再终止任务；真正非法字段（如错误 action 值、敏感 goal）仍拒绝并写 `why`。

## 当前处理顺序（2026-12-19 修订）

前置：先做产品方向重构（`../PRODUCT_DIRECTION.md` 第 5 节）——去掉「先选择授权应用」，改为整屏共享 + 模型自识别窗口、动作时授权、任务级确认一次、定位加窗口约束、失败文案分类。

1. **R-1/R-3/R-4**：无前置框定 + 任务级确认（Q-01）；顺带消除 Q-05 的前置选择器路径。
2. **R-5/R-6**：定位窗口约束与越界恢复（Q-17）+ 文案区分；Q-18 首步多带字段容错（与 Q-12 同类）。
3. **R-7**：打断语义分层（Q-02、Q-06）+ 取消后静默处理旧 key（Q-03）。
4. 观测与体验：Q-04（观测策略）、Q-07（日志噪声）、Q-10（识别失败反馈）、Q-11（启动面板）、Q-13（断线分类）。
5. 边界验证：Q-08（长回答/上限）、Q-09（音频配置切换）。
6. 回归：T01 / T02 / T03 / T04，然后继续 T05+。
7. **已先行修复待回归**：Q-12（`0207a9d`）、Q-14（`c178e8a`）、Q-15（`ec2fefc`）、Q-16（`a46780c`）。
