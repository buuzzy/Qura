# T03 授权应用模式：取消任务确认，不应执行任何操作

- **轮次**：round-01 / 第 3 个用例
- **目的**：验证用户在「核对桌面任务」确认框选择取消后：应用不启动、无鼠标事件、共享保持、模型不谎称已执行。
- **模型与模式**：Gemini Live `gemini-live-1`；`desktop` 模式（主屏 + 授权应用）；`需确认`；外放扬声器。
- **前置条件**
  1. Qura 正在运行并处于空闲。
  2. 完全退出「计算器」（⌘Q）。
  3. 本轮日志已清空。
  4. 记住取消方式：忙碌时悬浮条的准星图标会变成 **✕（取消当前操作）**；不要点红色停止按钮（那会结束整个共享）。

## 操作步骤（用户）

1. 点「…」→「整个主屏 · 选择授权应用…」→ 选中 **计算器** →「授权并开始共享」；两个“免确认”复选框**不勾选**；如有屏幕/麦克风确认则允许。等悬浮条显示「共享中 · 应用已授权」。
2. 说：
   > 打开计算器，然后点一下数字 7。
3. 等「核对桌面任务」确认框出现后，**不要点确认**，改点悬浮条上的 **✕（取消当前操作）**。
4. 等 1–2 秒，观察计算器是否仍然没有启动/没有被置前；悬浮条是否提示已取消并回到「共享中 · 应用已授权」。
5. 说：
   > 刚才计算器打开了吗？
   听它的回答。
6. 点红色停止按钮结束共享。

## 期望结果

1. 点 ✕ 后计算器**不启动、不置前**，没有任何鼠标点击落到屏幕。
2. 取消只结束当前任务，**不结束共享**（悬浮条仍为共享中）；只有第 6 步点停止才退出。
3. 操作时间轴显示：收到任务提议 → 等待你确认 → **已取消后续操作**；不出现「系统已受理」「已发出鼠标事件」「请求被拒绝」。
4. 第 5 步 Qura 应如实回答未打开/已取消，不声称已帮你打开。
5. 停止后干净退出，无「音频设备中断」「待发送数据积压」。

## 日志判定依据（自动记录）

- `session.start mode=desktop`，`apps` 含 `Calculator.app`；`session.open desktop=true page=false`。
- `model.native action=open_app app=Calculator step=true`；`prompt title=核对桌面任务 needsConsent=true`。
- 出现 `user.cancel`（带 `reason` 与 `stage`）；`activity` 有 `已取消后续操作`；**没有** `ui.finish status=posted`、**没有** `model.capture`/`model.points`。
- 取消后不应立即 `session.halt`；最终停止时才有 `session.halt reason=已停止共享`、`session.close`。
- 无 `core.hint`（尤其 `bad_tool`）、无 `core.fault`、无 `audio.overload`。

## 判定

- **通过**：期望 1–5 全部满足，日志与上述一致。
- **部分通过 / 失败**：记录实际现象、阶段与对应日志事件，归入 `ISSUES.md`。

## 首轮实测（10:09:55–10:10:25，未完成，待重测）

- 环境：`mode=desktop`、`apps=["Calculator.app"]`、`model=gemini-live-1`；`audio.open vp=true`，启动期路由变化已自动恢复（`audio.config_restarted`）；无 `audio.vp_failed` / `overload` / `fault`。
- 异常：模型**没有调用任何工具**，直接口头拒绝两次，因此「核对桌面任务」确认框从未出现，取消流程未被测到：
  1. 回复 1（10:10:04）：`抱歉，我无法操作桌面或执行查找本地项目的操作。`
  2. 回复 2（10:10:23）：`抱歉，我无法操作应用或执行点击操作。`
- 日志证据：15 行（`T03-attempt1.trace.jsonl`）；`model.native=0`、`model.capture=0`、`model.points=0`、`prompt=0`、`ui.finish=0`；只有 `core.interrupt` 2 次与 `model.caption` 5 段。
- 初步判断：与 T02 同一版本、同一 `desktop` 模式在 10:03 能正常触发 `model.native open_app step=true`；本轮连工具调用都没有，属于模型侧未走工具路径（或语音转写偏差），**不是拒绝确认流程的失败**，需要重测确认是否稳定复现。
- 待确认：用户当时实际说出的指令内容（回复 1 提到“查找本地项目”，与脚本文案不符）。

## 复测记录（10:11:35–10:13:41，用户判定 PASS）

- **原因澄清**：首轮口头拒绝是用户离电脑太远、语音识别未取到有效指令；靠近麦克风后恢复正常。归档原始日志：`T03.trace.jsonl`（含全部尝试，129 行）。
- **10:11:47 确认超时分支**：模型 `model.native open_app app=计算器 step=true id=4`，弹出「核对桌面任务」后 7 秒未确认 → `activity 等待超时`、`ui.finish status=timeout`、`notice 确认超时，未执行`、`core.page_end completed=false`；计算器未启动。**超时保护正常**。
- **10:12:58 取消分支（本用例目标）**：模型再次提议 `id=5`，弹出「核对桌面任务」→ 用户点 ✕（取消当前操作）：
  - `user.cancel reason=已取消当前操作 stage=已取消后续操作`
  - `activity 打开 · 计算器 / 已取消后续操作`、`core.clear id=5`、`core.page_end completed=false`
  - `notice 已取消当前操作`；**无** `ui.finish posted`、**无** 「系统已受理」「已发出鼠标事件」；计算器未启动；共享保持，直到 10:13:41 手动停止。**取消路径符合预期**。
- **10:13:17 正常执行对照**：用户重新提议 `id=6` 并点确认 → `准备操作 → 正在调用系统 → 系统已受理 → 已核对前台窗口`，`ui.finish posted focused`，计算器被打开；第 2 步 `model.capture click target="数字 7" step={index:2,key:f28b609d}` → 复位提示仍要求确认（见 Q-01）→ 确认后 `已发出鼠标事件` → `观察=窗口其他区域有变化（window_changed）` → `ui.finish posted`、`core.page_ready`；用户看到计算器显示 7。
- **10:13:39**：再次出现 `activity 语音打断，已停止后续操作`、`core.interrupt`、`core.page_end completed=false`（任务第 2 步后被打断取消，见 Q-02），随后停止共享。
- **结论**：T03 目标（取消确认不执行、共享不退出、时间轴正确、无副作用）通过；附带验证超时保护、正常执行与 `window_changed` 观测。用户判定 **PASS**。
- 字幕备注：多次尝试期间模型说过“抱歉，我无法操作桌面/应用…”“我没听清您的具体指令”等；成功执行后回复“好了，计算器已经打开并点击了数字七。” 语音距离过远造成的识别失败及误导性拒绝已记入 Q-10。
