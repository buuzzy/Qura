# round-08 Live 实时视觉 + 流式动作执行（双脑）验收

## 目标与验收

- 方向：把桌面操作从「截图 → REST 规划 → 执行 → 再截图」改成「Gemini Live 持续看实时画面 + 每步一个动作 + 动作后立刻回报最新可读文本 → 需要动脑时请决策模型介入」。
- 验收场景：Edge 中打开本地 `斗地主-可访问.html` 的新一局，语音说「帮我把当前这局斗地主打完，赢下这一局」。要求用该模式完整打完一局、点击全部准确、不使用「提示 / 托管」等辅助、不在结束后自行开新局。
- 本轮结果：**通过**。农民获胜，你赢了；Qura 调用 `finish_task(completed, "成功赢下这局斗地主。")` 后停止，没有点「再来一局」。

## 实现

- `core/realtime.py` / `core/engine.py`：Gemini 桌面实时会话不再只暴露 `task` 委派；改为直接提供
  - `desktop_act`：click / double_click / type / press / menu / open_app / wait，每轮只做一步，立即返回结果；
  - `think`：把「当前要决定什么」交给决策顾问，本机自动附上最新可读文本与最近 10 条操作；
  - `finish_task`：目标达成/最终结果出现/无法继续时结束并上报 `operator_done`；
  - `locate_target` 仍只做 point 标记；`cancel_target` 取消并清理挂起调用。
- `mac/TaskRunner.swift`：
  - `act`：执行一步；click 等沿用 `NativeTarget.find` 在辅助功能树里按标签定位控件并点击中心点（holo 仅作 AX 缺失兜底，本轮 34 次点击全部 AX 命中）；动作后 `settle` 轮询可读文本，界面变化并稳定后立即返回新摘要；
  - `think`：`PlannerClient.advise` 调用 `gemini-3.8-flash`（纯文本、`advisorSystem`）给出简短下一步建议；
  - 动作结果附带最新 `screen` 摘要（约 1100–1300 字，含阶段、轮到谁、牌桌、手牌、已选、可点、提示行）。
- `mac/Controller.swift`：
  - `live_act` / `live_think` 事件串行执行并回传 `op_result` / `think_result`；运行期间实时帧上传间隔从 1s 降到 0.32s；
  - 操作中若 Live 模型只用语音结束回合、没有调用工具，4.5s 后自动提醒「继续调用工具或 finish_task」；连续 6 次仍无动作则以失败结束并记 `task.done`；
  - 取消/打断/停止共享时清理挂起动作与顾问调用。
- `mac/Screen.swift`：`FrameGate.minInterval` 可调（默认 1s）。
- `mac/AXDigest.swift`（此前未提交）随本轮一并入库。

## 验收运行（2026-12-20 01:37–01:40）

- 配置：Live = `gemini-4-live`，顾问 = `gemini-3.8-flash`，主屏共享 + 自动测试驱动（`QURA_AUTOMATION=1`，stdin `say`）。
- 结果：`task.done completed "成功赢下这局斗地主。"`，耗时 137.5s。
- 过程：51 个桌面动作（34 次点击 + 17 次等待）+ 6 次 `think`；全部动作成功；`unchanged` 只出现在 `wait`；未出现「打不过上家 / 请先选牌」等无效操作；所用目标只有「不叫 / 不出 / 出牌 / 手牌标签」，无「提示 / 再来一局 / 重新发牌」。
- 顾问示例：首步建议「不叫」（单牌过多）；「红桃J 无法压过梅花J，选梅花Q」；「选三张6带两张4」。
- 最终画面：农民获胜，你赢了；战绩 `胜 1 负 0`，轮次「结束」，`actions` 区只显示「再来一局」（未被点击）。
- 证据：截图 `win.png` 只保留在产生它的那台 Mac 上，未纳入仓库；本地完整日志 `win.trace.jsonl`（`*.jsonl` 被 `.gitignore` 忽略，需用 `~/Library/Logs/Qura/trace.jsonl` 复制）。

## 迭代记录

1. `gemini-live-1` 单 Live 模型：44 个动作约 2 分半打完，全 AX 命中、未用提示，但输掉且看到结果后只说话、未调用结束工具。
2. `gemini-4-live` 单 Live 模型（加强提示词后）：15 个动作 25s 打完，正确调用 `finish_task(failed)`；输。
3. 双脑首次：中盘模型只用语音说「正在继续为您打牌」后停住 → 加空闲提醒（nudge）；随后一局 55 个动作约 3 分钟，合法出牌、输；再次一局 51 个动作 137.5s 赢。
4. 测试：`QURA_SIGN_ID=... bash dev.sh test` → Python 214 项通过 + Mac 离线检查通过（含 `test_live_operator_*`、`test_live_think_*`）。

## 备注

- 本机偏好中 Live 模型已切到 `gemini-4-live`（原为 `gemini-live-1`）；代码默认值未改。
- 仍受限于 Live 模型自身的即时规划能力：`think` 只在需要时介入，关键仍是模型是否愿意在正确时刻调用它。

## 成片

- 录制：2026-12-20 01:47–01:49 再次用同一双脑模式实跑，`gemini-4-live` 约 2 分钟获胜（`task.done completed "当前局斗地主已打完并取得胜利。"`，61 个动作、多次 `think`）；ffmpeg 整屏录屏（含鼠标指针、Edge 斗地主、Qura HUD 逐步状态/顾问建议/完成提示）。
- 剪辑：前段 4.5× 加速、结尾约 3 秒放慢到 1.2×，成片 30.0s、1440×936、H.264，输出到 `~/Desktop/Qura-Live-斗地主-30s.mp4`。
- HUD：`Controller` 在操作中显示「第 N 步 · 点击/等待/思考」「✓ 已点击控件」「顾问：建议」「任务完成：…」。
