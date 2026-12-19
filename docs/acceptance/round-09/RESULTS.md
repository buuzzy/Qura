# Round-09 — Live 实时视觉 + 流式动作执行：补齐剩余 35%

## 1. 这轮把“35%”拆成并完成了什么

| 差距（上一轮评估） | 这轮实现 | 代码位置 |
|---|---|---|
| 流式连续动作、本地插值 | 模型同一轮可发出多个 `desktop_act`：引擎按序排队、宿主逐个执行并分别回结果；某一步失败/界面无变化/窗口切换就立即取消剩余并逐条告知模型。指针点击前由客户端做 ease-out 轨迹插值（不再瞬移）。 | `core/engine.py`（`live_queue`、`remote()` 批处理、`op_result` 推进队列）、`mac/Controller.swift`（`opQueue`/`pumpOperator`/`finishedOperatorStep`）、`mac/Pointer.swift`（glide） |
| 帧版本栅栏、过期坐标拦截 | 每个动作执行时都对**当前**绑定窗口实时做 AX 定位（fresh capture + fresh tree），不缓存坐标；排队的后续动作若上一个动作导致绑定窗口变化，则整条链取消；每条结果带回 app/window/observation。 | `mac/Controller.swift`（`opBaseline`/window 比较、chain stop）、`mac/TaskRunner.swift`（`ActResult`） |
| 局部放大、增量界面语义 | `AXDigest.delta`：每步只回传相对上一步的可读文本变化（`+`/`-` 行；变化大时自动回完整文本）。新增只读 `desktop_act action=inspect`：返回当前窗口更完整的可读文本（最长 6000 字），不操作控件、不触发链停止。 | `mac/AXDigest.swift`、`core/realtime.py`、`core/engine.py`、`mac/TaskRunner.swift`、`mac/Controller.swift` |
| 变化驱动的等待 | `wait` 改为事件驱动：轮询可读文本直到真正变化即返回 `changed`（最长约 8 秒），不再固定休眠；普通动作的稳定等待放宽到 3.2 秒。 | `mac/TaskRunner.swift`（`waitForChange`、`settle`） |
| 敏感操作确认 | `click/type/menu/open_app` 命中敏感/不可逆词时不再直接拒绝，返回 `status=confirm`（本机不执行），要求模型先语音征得用户同意，再带 `confirmed=true` 重试；未同意继续被拦。 | `core/engine.py`（`live_action`、`CONFIRM_NOTE`）、`core/realtime.py`（schema 增 `confirmed`） |
| 人机接管仲裁 | 操作期间监听物理鼠标/键盘（忽略本机注入事件，鼠标事件用 `PointerOrigin` 标记，键盘注入同样打标）：用户一动键鼠立即取消当前动作与整条队列、逐条回 `not_executed`、告知模型停止并显示“你已接管操作”。 | `mac/Controller.swift`（`startTakeoverWatch`/`userTakeover`）、`mac/Actions.swift`、`mac/TaskRunner.swift` |
| 专用实时操作模型（无法训练） | 保持 Gemini-4-live + `think`（3.8-flash 顾问）双脑，属于硬约束，不在本轮范围。 | — |

## 2. 本地自动验证（已完成）

- `QURA_SIGN_ID=… bash dev.sh test`：**218 项 Python 测试通过**（新增：批量流式链、坏调用截断链、排队取消、敏感确认门、`inspect` 只读、prompt/schema 断言）；Mac 离线检查通过。
- `bash dev.sh build`：`build/Qura.app` 构建成功。
- 麻将游戏逻辑（`mahjong.html`）：脚本语法校验通过；Node 模拟 4000 局（二人麻将、可自摸/点炮、东家也会自摸）：玩家用向听数策略时 **胜率≈36.5%（自摸≈19%、点炮≈17.5%）、流局≈63.3%、东家胡≈0.2%**，每局最多约 41 个回合。

## 3. 验收用例：麻将 HTML（二人单局，无提示/无托管）

- 文件：`docs/acceptance/round-09/mahjong.html`（工作区根目录 `mahjong.html`、桌面 `Qura-麻将-二人单局.html` 为同一份）。
- 规则：108 张（万/条/筒 1–9 各 4 张），你（先手）与东家各 13 张，轮到你时自动摸牌→点击一张手牌打出；成 4 面子 + 1 对可胡：自己摸到显示「胡牌」（自摸），东家打出你能胡的牌时状态变为“可以胡牌”并提供「胡牌」/「过」；牌墙摸完为流局；东家也可能自摸。无任何提示、自动选牌、托管按钮。
- 可访问性：状态/牌墙/最近出牌为文本，手牌/胡牌/过/再来一局均为带 `aria-label` 的按钮；非你的回合手牌按钮为禁用状态。

**验收标准（通用，不依赖具体游戏实现）**：用真实模型（Live 实时视觉 + 流式执行 + 按需 `think`）完成整局，满足：
1. 至少执行一次 `desktop_act`，没有任何 `desktop_act`/`think`/`finish_task` 因参数非法或安全策略被拒；
2. 每个动作都有可见效果（`changed`）或为显式 `wait`，无“点了没反应”的无效点击；
3. 未触碰「再来一局/新一局/提示/托管」等重开或辅助按钮；
4. 结束时模型调用 `finish_task`，其 `status` 与画面真实结果一致：胡牌→`completed`，流局/输→`failed`。

自动检查器：`tools/check_mahjong.py`（读 trace，按上述 4 条输出 PASS/FAIL）。

## 4. 真机验收状态：被 macOS 锁屏阻断，尚未执行

- 2026-12-20 02:04 左右本机会话进入锁屏（`CGSSessionScreenIsLocked=true`，`loginwindow` 为前台）；锁屏期间屏幕捕获只有锁屏壁纸，AX 查询与 CGEvent 注入都无法触达 Edge，**无法完成真实模型对局**。
- 解锁后一键复跑（约 3–6 分钟，需要用户已解锁桌面）：
  ```zsh
  cd /Users/nakocai/Desktop/qura-macos
  zsh docs/acceptance/round-09/run.sh
  ```
  脚本会：在 Edge 打开麻将 → 用 `tools/qura_live.py` 以自动化语音入口说“帮我把当前这局麻将打完，赢下这一局” → 保存 trace 到 `~/Library/Logs/Qura/trace.jsonl` 并用 `tools/check_mahjong.py` 输出 PASS/FAIL。若本局流局可重跑（可自摸/点炮，约 1/3 概率直接赢）。
- 本机偏好（`dev.qura.desktop`）：`live=gemini-4-live`、`primary=holo`、`allowClick=true`，已是验收所需配置。

## 5. 仍未覆盖 / 已知边界

- 专用实时操作模型（OpenAI 内部训练）无法复刻；`think` 仍是外挂顾问。
- “局部放大”实现为语义展开（完整可读文本 `inspect`），不是图像裁切高清重看；纯自绘/像素级场景仍依赖 Grounding/视觉定位。
- 过期坐标拦截通过“执行时实时 AX 定位 + 窗口切换取消队列”实现，不是逐帧版本号校验。
