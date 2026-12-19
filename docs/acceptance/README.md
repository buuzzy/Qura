# Qura 真机验收流程与日志说明

- 当前进度与问题汇总：`PROGRESS.md`
- 问题台账（Q-01～Q-18）：`ISSUES.md`
- 产品目的、需求与重构方向：`../PRODUCT_DIRECTION.md`

本项目每轮验收遵循「一次对话 = 一个测试用例」：先准备并布置用例，用户按步骤真机操作，应用在后台静默记录操作与模型反应，随后由助手解析日志、记录结果与代码改动，最终汇总交给 **GPT 6.3 Astra** 做二次代码优化。

## 日志开关与位置

- 验收日志已内置于应用（`mac/Trace.swift`），**启动后自动开启**，无界面打扰。
- 输出文件：`~/Library/Logs/Qura/trace.jsonl`（JSON Lines，一行一个事件，追加写入）。
- 清空日志：退出或停止共享后 `rm -f ~/Library/Logs/Qura/trace.jsonl`；下一事件会自动重建文件。
- 隐私：日志只写本机。记录模型字幕文本、目标/操作描述、应用名、阶段与状态；**不记录**密钥、原始麦克风音频、JPEG 画面。日志文件含对话内容，不要提交到公共仓库或发给无关方。

## 事件字典（JSONL）

| event | 主要字段 | 含义 |
|---|---|---|
| `user.action` | `name` | 用户点击麦克风（`mic`）或准星定位（`probe`） |
| `user.consent` | `approved`, `remember` | 首次共享的屏幕/麦克风确认结果 |
| `user.cancel` | `reason`, `stage` | 用户取消当前定位/任务 |
| `session.start` | `mode` (`plain`/`page`/`desktop`), `model`, `apps`, `quick`, `closeTabs` | 一次共享开始（含模式与授权应用） |
| `session.open` | `model`, `page`, `desktop` | 发给核心的会话范围 |
| `session.online` | `model` | 模型握手完成、音频启动 |
| `session.halt` | `reason`, `phase` | 共享停止（含原因文案） |
| `session.close` | — | 核心会话关闭 |
| `notice` | `text` | 悬浮条提示文案（报错/状态） |
| `prompt` | `title`, `detail`, `needsConsent` | 确认框或进度提示弹出 |
| `activity` | `step`, `action`, `stage` | 操作时间轴阶段（中文阶段名） |
| `ui.finish` | `id`, `status`, `observation` | 本机回传核心的最终状态 |
| `model.capture` | `id`, `action`, `target`, `origin`, `step` | 模型请求定位/动作 |
| `model.points` | `id`, `action`, `rows`, `codes`, `executable`, `click` | 模型返回的落点/行结果 |
| `model.native` | `id`, `app`, `action`, `step` | 模型发起应用/窗口命令 |
| `model.caption` | `reply`, `delta` | 模型回答字幕增量（完整回答由 deltas 拼接） |
| `core.hint` / `core.fault` | `code` | 核心拒绝/故障码 |
| `core.interrupt` / `core.turn_cancelled` | — | 被打断/回合取消（回声或用户插话） |
| `core.page_ready` / `core.page_end` | `id` / `completed` | 分步任务推进/结束 |
| `audio.open` | `vp`, `rate`, `channels`, `tap` | 音频引擎启动成功（`vp`=是否启用回声消除） |
| `audio.vp_failed` | `error` | 回声消除启用失败并回退原始麦克风 |
| `audio.start_failed` | `vp`, `error` | 引擎启动失败 |
| `audio.config_change` | `running`, `age` | 音频路由/格式变化通知 |
| `audio.config_restarted` / `audio.config_restart_failed` | `error` | 启动期路由变化后的自动重启结果 |
| `audio.device_lost` | — | 运行中音频设备丢失 |
| `audio.interrupt` | `queued` | 播放队列被清空（打断/停止） |
| `audio.overload` | `queued`, `n` | 播放积压超过上限 |

## 每轮记录结构

每个用例在 `docs/acceptance/round-XX/<用例编号>.md` 中留档，模板：

```markdown
# Txx 用例标题
- 日期 / 应用版本（git 短哈希） / 模型与模式
## 前置条件
## 操作步骤（用户）
## 期望结果
## 实际过程与日志证据
（关键事件时间线、计数、字幕拼接、音频/打断记录）
## 判定：PASS / FAIL / 部分通过
## 发现与代码修改
（commit、文件、原因）
## 交给 GPT 6.3 Astra 的二次优化点
```

每轮结束后：
1. 助手读取 `~/Library/Logs/Qura/trace.jsonl`，按测试开始时间截取本轮事件，填入记录并归档为 `docs/acceptance/round-XX/Txx.trace.jsonl`。
2. 汇总本轮代码修改，与验收文档一起交给 GPT 6.3 Astra 做二次优化。
