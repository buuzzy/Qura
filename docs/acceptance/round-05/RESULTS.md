# round-05 架构调整：freefall 式分层（语音只委派，宿主执行任务）

## 改动

- **语音模型（Gemini Live）不再驱动多步操作**：桌面模式工具由 `desktop_step`/`app_action` 改为单一 `task(goal)`；提示词要求模型把用户目标（应用名、要输入的文字原文等）一句话交给本机，自己只负责对话与转告结果。`cancel_target` 用于显式取消。
- **宿主任务执行器（`mac/TaskRunner.swift`）**：拿到 goal 后自己循环：最新截图 → 纯文本规划模型（Gemini REST，`gemini-2.5-flash`）输出一条命令 → Swift 原语执行 → 新截图。命令集仅 `open_app / menu / press / click / double_click / type / wait / done / fail`，无模型可见的 key、next_key、paused、控件编号。
- **定位**：点击先走 AX 控件匹配（`NativeTarget.find`），未命中再调 Holo 定位坐标；输入优先 AX 空文本区写入并回读核对。
- **取消/完成**：用户按键停止或语音 `cancel_target` 取消执行器；任务结束经 `task_done` 回传引擎，引擎以【系统通知】文本告知语音模型，由模型简短播报结果（不再是模型说话结束/暂停任务）。
- 旧的 `desktop_step`/`app_action` 代码路径保留但不再向 Gemini 桌面会话声明；非 Gemini 文本规划路径（ChatCodec）保持不变。

## AUTO-01 自动回归（真实 Gemini Live + 真实 Gemini 规划 + 真实 Swift/TextEdit）

- 方式同 round-04：`QURA_AUTOMATION=1`，脚本经 `realtimeInput.text` 发送指令；**连续 2 次 PASS**。
- 第 1 次（19.9s）：模型 `task(goal="打开文本编辑，新建一份空白文稿，并输入“春天的花园”，不要按回车。")` → 规划器 `open_app 文本编辑` → `press cmd+n` → `type 春天的花园`（AX 写入并核对）→ `done` → UI「任务完成」→ 模型语音播报「好，已经为你打开文本编辑并写…」。
- 第 2 次（17.5s，日志 `AUTO-01.trace.jsonl`）：同一流程 PASS；截图核对 TextEdit 新文稿正文为单行「春天的花园」，无回车换行。
