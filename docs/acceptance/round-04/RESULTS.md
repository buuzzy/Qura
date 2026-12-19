# round-04 自动回归（无语音驱动，真实 Gemini Live / TextEdit / Holo / Swift）

## AUTO-01 打开文本编辑 → 新建空白文稿 → 写入“春天的花园”（不按回车）

- **方式**：应用以 `QURA_AUTOMATION=1` 启动，由本机测试脚本经 stdin 发送 `say <指令>`；指令走应用既有 `realtimeInput.text` 路径进入 Gemini Live，其余（截图、工具调用、Swift 执行、Holo 定位、TextEdit）全部为真实链路。脚本：/tmp/qura_e2e.py（未入库）。
- **结果：PASS，连续 2 次通过**。最终 TextEdit 新文稿窗口正文为单行“春天的花园”，无回车换行。
- 最后一次日志：`AUTO-01.trace.jsonl`（21:57:14–21:57:22，13.9 秒）。
  1. `open_app 文本编辑` → `posted / focused`（21:57:16.053）
  2. `press_keys cmd+n` → 新文档窗口出现，前台窗口自动跟随 → `posted / focused`（21:57:19.563）
  3. `type_text 文档正文 春天的花园` → AX 命中并核对内容 → `posted / entered`（21:57:21.121）
  4. `finish` → `core.page_end completed=true`（21:57:22.326）
- **本轮修复的问题**：
  - R04-01 工具调用结果在模型本轮 `turnComplete` 之前发送会被服务端丢弃，任务静默 18 秒后被超时终止。改为在调用轮内暂存 `toolResponse`，`turnComplete` 到达后释放（`core/realtime.py`）。
  - R04-02 同应用菜单/快捷键打开新窗口（如 ⌘N 新建文档）时窗口校验抛错，被当作“原窗口已变化”终止任务。改为 `checkWaitingWindow`/`syncBinding` 跟随同应用新的前台窗口（重试至 0.7 秒）；`open_app` 后等待窗口由 5 秒放宽到 10 秒。
  - R04-03 首步只允许原生动作（`first_native`），新指令直接“点击/输入”被拒。改为首步亦可为手势/输入，自动绑定当前前台窗口（无逐项确认）。
  - R04-04 按键仅少量白名单，模型无法用 ⌘N/⌘W 等常用菜单快捷键。改为支持 `cmd+字母`、`cmd+shift+字母`（排除 ⌘Q/⇧⌘Q）。
- **残留**：测试在 TextEdit 留下多个“未命名”自动恢复文稿；下次冷启动打开文本编辑可能直接聚焦恢复的文稿（流程仍可完成）。
