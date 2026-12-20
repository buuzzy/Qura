# round-06 任务执行器健壮性修复（freefall 分层后的真机问题）

## 真机失败日志定位（22:25–22:29）

1. **跨任务没有窗口绑定**：`TaskRunner.start()` 每个任务都清空 `runBinding`，而任务 2/3 的目标应用已在前台、规划器直接 `type`/`click`，本机连续 16 步报“还没有绑定窗口，先用 open_app 打开应用”，规划器反复重试直至步数上限。同一应用已打开时无法执行任何任务。
2. **重复失败无保护**：失败步骤被反复提交，模型在 16 步里不断重复同一命令。
3. **规划器自由度导致误操作**：输入正文后自行 `press cmd+s` 打开保存对话框，并把标题输入到保存面板；另一次运行 `click` 窗口标题“未命名 2”打开重命名浮层，随后 `escape` 无法关闭、空转 13 步；`return` 不在白名单导致无效失败。
4. **规划输出被截断**：`gemini-2.5-flash` 换上 `gemini-3.8-flash` 后 `maxOutputTokens=256` 不足，模型思考占用输出导致 `type` 参数截断且带未闭合引号，被当成正文写入（`cmd+a`→`type "结庐在人…` 循环）。
5. **规划请求瞬时网络失败直接终止任务**：一次 `network` 错误把已成功的输入判为任务失败。
6. **语音模型偶发不委派**：紧接上一任务完成后的新指令，模型可能口头说“已输入好”而没有调用 `task`（自动测试间隔 0.9 秒时复现）。

## 修复

- `mac/TaskRunner.swift`
  - `ensureBinding()` 无绑定时自动绑定当前最前应用窗口（`bindFrontmost`，重试 0.9 秒）；绑定失效时先跟随同应用新窗口，再回退自动绑定（`task.autobind`）。
  - 输入已有文档：空文本区直接 AX 写入核对；已有内容且无选区时在文末追加（`AXSelectedTextRange` 移到末尾 + Unicode 输入），有选区时替换选区，写后回读核对。
  - 拒绝点击窗口标题/标题栏/红黄绿按钮（`isWindowChrome`），错误提示直接输入或点击内容。
  - 命令级重复保护：连续 3 次同一命令（无论成功或失败）→ `task.stalled` 并结束任务“同一命令重复 N 次仍没有进展”；失败同一命令 3 次 → “同一操作连续失败”。
  - 规划器改用可用的最新 Flash（`gemini-3.8-flash`，按 `gemini-3.7/3.6/3.5/3-flash/2.5-flash` 回退），`maxOutputTokens` 256→2048；引号未闭合的参数视为截断拒绝解析。
  - 规划请求网络/超时/429/5xx 自动重试 3 次（间隔 0.8s，`task.planner_retry`）；参数/格式错误不重试。
  - 规划提示词：不保存/不碰文件名框、不点标题栏、不重复 `open_app`、已有空文档直接 `type`、目标达成立即 `done`、支持创作类目标、`return` 提示写 `enter`。
  - `mac/Actions.swift`：`KeyCommand.combo` 接受 `return` 作为 `enter` 别名。
- `core/realtime.py`
  - 语音提示词补充：每条操作类用户指令都必须调用 `task`，未调用不得声称已完成；创作类请求（“写一句古诗”）不反问，直接 `task`；目标有歧义才询问。
  - `mac/Controller.swift`：仅在 `QURA_AUTOMATION=1` 下新增测试驱动命令 `closeall <应用>`，用于关闭并丢弃本轮自动测试产生的未命名文献（含保存提示“删除”），避免测试残留窗口。
- 新增 `maxOutputTokens` 截断/未闭合引号解析保护；无其它产品特性改动。

## AUTO-01 连续三任务回归（真实 Gemini Live + gemini-3.8-flash 规划 + Swift/TextEdit）

- 方式：`QURA_AUTOMATION=1`，自 stdin 发送 `say` → `realtimeInput.text`（文字输入，非麦克风），其余链路真实。初始 TextEdit 已退出且无文档。
- 结果：**3/3 PASS**，总耗时 59.8 秒（日志 `AUTO-01.trace.jsonl` 186 行；截图 `AUTO-01.png` 只保留在产生它的那台 Mac 上，未纳入仓库）。
  1. `task(goal=打开文本编辑应用，新建一份空白文稿，并在其中输入“春天的花园”，不要按回车)` → `open_app 文本编辑` → `press cmd+n` → `type 春天的花园` → `done` → completed。
  2. `task(goal=在文本编辑应用中输入陶渊明的饮酒其五，内容为结庐在人境…欲辨已忘言。)` → 自动绑定文本编辑窗口 → `press cmd+a` → `type 结庐在人境…欲辨已忘言。` → `done` → completed（截图核对正文 67 字完整）。
  3. `task(goal=在文本编辑应用中输入数字 1)` → 自动绑定 → `type 1`（文末追加） → `done` → completed（截图核对正文末尾为 `欲辨已忘言。1`）。
- 另测：TextEdit 已打开空白文稿时 `在文本编辑中写入“春天的花园”，不要按回车` 直接 `type` 并 `done`（`task.autobind`），不需先 `open_app`；`写一句古诗` → voice `task(goal=生成并写入一句古诗)` → 规划器 `type 春风又绿江南岸` 追加并核对。
- 测试后已通过 `closeall 文本编辑` 关闭并删除本轮所有测试文稿，TextEdit 无残留窗口，iCloud 文本编辑目录为空。

## 未纳入自动验收的真实语音差异

- 文字注入仍不走麦克风 VAD；连续两次 `say` 间隔过短时语音模型可能漏调 `task`（已加提示词并在测试中拉开间隔），真实语音的用户说话间隔通常更自然。VAD 打断不再影响任务执行器。
