# round-07 分步任务与“应用未授权”问题

## 现象一：分步指令第二步失败（"规划模型不可用：没有可用的规划模型"）

- 日志 23:04:25 任务 `在文本编辑器中点击新建文稿` 在 `TaskRunner` 启动后 15 秒失败：`task.planner_failed why=没有可用的规划模型`；而 23:04:02 的“打开文本编辑器应用”与 23:05:11 的完整指令都成功。
- 根因：`TaskRunner.start()` 每个任务都 `planner = PlannerClient()` 新建实例，`resolveModel()` 里“列出可用模型”的 GET 请求是唯一一次能力探测且无重试/无缓存；该次列表请求瞬时失败（网络/限流）时 `available` 为空，直接抛“没有可用的规划模型”。完整指令只需一次规划探测，所以更容易成功；分步指令每次都要重新探测，第二步撞上就失败。
- 修复（`mac/TaskRunner.swift`）：规划器实例在任务间复用，模型名成功解析后跨任务保留；列表探测失败时不再抛错，回退到已知可用模型 `gemini-3.8-flash` 并记 `task.planner_model fallback=true`，由真正请求的 3 次重试兜底。
- 复测：`打开文本编辑应用`（task 1，completed）→ `新建一份空白文稿`（task 2，completed，自动绑定 + `press cmd+n`），两步均成功。

## 现象二：第二个对话“应用不在已授权范围”

- 日志 23:06:37 / 23:06:57：语音模型没有调用 `task`，而是两次调用旧工具 `locate_target`，`action:"click"`，target 为“狮子头像的对话列表项”“微信聊天列表中的第二项对话”；Swift `Locator` 走旧授权路径，此时会话 `apps: []` 未授权任何应用，所以立即拒绝并提示“应用不在已授权范围，请指定应用发起任务”。
- 这不是应用授权丢失：新架构下权限只在 `TaskRunner` 任务内授予；`locate_target` 仍是旧“直接指出/点击”工具，且它的 schema 在 Gemini 桌面模式下仍允许 `click` 等手势，模型看到“点击第二个对话”就误用了它，而不是 `task`。
- 修复（`core/realtime.py`、`core/engine.py`）：
  - Gemini 桌面语音会话的 `locate_target` 声明只保留 `action: point`（仅用于“在哪里”的标记，不再暴露 click 等手势，也不再有 destination）。
  - 引擎侧兜底：Gemini 桌面会话若仍传来 `locate_target` 非 point 动作，直接返回 `rejected / reason=use_task`，不再进入旧 Locator 授权链，也就不会再出现“应用未授权”的误导提示。
  - 提示词明确：`locate_target` 只能指出位置；任何点击、切换对话、输入、发送都必须调用 `task`。
- 复测：`打开微信，点击左侧第二个对话` → 语音模型调用 `task(goal=打开微信，并点击微信左侧列表的第二个对话)` → `open_app 微信` → `click 文件传输...`（AX/定位命中）→ `done`，completed；微信停在文件传输助手对话，无“应用未授权”提示，未发送任何消息。日志 `B01-wechat-second-click.trace.jsonl`。

## 参考：用户原日志证据

- 23:04:25 `task.start` → 23:04:40 `task.planner_failed("没有可用的规划模型")` → `task.done failed`；前后任务均 `task.planner_model listed=39 model=gemini-3.8-flash`。
- 23:06:37/57：`model.in toolCall locate_target {target:"狮子头像的对话列表项",action:"click"}` / `{target:"微信聊天列表中的第二项对话",action:"click"}` → `activity 请求被拒绝` → `notice 应用不在已授权范围，请指定应用发起任务`；期间没有任何 `task.start`。
