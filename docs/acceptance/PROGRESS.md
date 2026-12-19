# round-01 验收进度与问题汇总

> 更新：2026-12-19 10:55（macOS 27.2.1 · arm64 · Gemini Live `gemini-live-1` · 外放扬声器）
> 应用基线：v0.4（PR #1 合并后），逐次修复见下表 commit
> 详细过程见 `round-01/Txx-*.md` 与对应 `*.trace.jsonl`；问题详情见 `ISSUES.md`；产品方向见 `../PRODUCT_DIRECTION.md`。

## 一、用例进度

| 用例 | 场景 | 结果 | 关键记录 |
|---|---|---|---|
| T01 | 普通麦克风模式 · 外放长回答（回声/打断/完整度） | **PASS** | `T01.trace.jsonl`（39 行）；回声消除 `vp=true` 生效，回答期间 0 次播放中打断 |
| T02 | 授权应用模式 · 打开计算器并点击数字 7 | **PASS**（用户判定） | `T02.trace.jsonl`（90 行）；确认框/时间轴/取消/停止均触发；用户反馈逐次确认问题 → Q-01 |
| T03 | 授权应用模式 · 取消任务确认，不执行任何操作 | **PASS** | `T03.trace.jsonl`（129 行）；附带验证确认超时保护、正常执行对照；远距离识别失败 → Q-10 |
| T04 | 授权应用模式 · TextEdit 空白文档写入「春天的花园」 | **BLOCKED（未通过，待重构）** | 8 次尝试，见下节；当前阻塞 Q-17（Holo 落点越界），另有 Q-18 |
| T05+ | 框选本地网页（page 模式）/ 拒绝与超时 / 设备切换等 | **未开始** | 待 T04 或重构后推进 |

## 二、T04 八次尝试一览

| 尝试 | 日志 | 卡点 | 归属 | 状态 |
|---|---|---|---|---|
| 1 | `T04-attempt1.trace.jsonl` | TextEdit 未运行时启动停在「新建文稿」面板，第 2 步被本机 `hint step` 停止 | Q-11 | 待修（重测前需先手动建空白文档） |
| 2 | `T04-attempt2.trace.jsonl` | 定位等待期间语音打断清任务；一次实时连接断线；一次第 2 步被引擎拒绝且无原因日志 | Q-02 / Q-13 / Q-12 | Q-12 已修 |
| 3 | `T04-attempt3.trace.jsonl` | 弹出「核对桌面任务」0.73 秒后「待发送数据积压，已停止共享」 | Q-14 | 已修 `c178e8a` |
| 4 | `T04-attempt4.trace.jsonl` | 10:31:06 再次积压（另一处 overload）；10:31:39 第 2 步被拒 | Q-15 / Q-12 | Q-15 已修 `ec2fefc` |
| 5 | `T04-attempt5.trace.jsonl` | `why` 显示第 2 步 `type_text` 多带 `app` 被拒 | Q-12 | 已修 `0207a9d` |
| 6 | `T04-attempt6.trace.jsonl` | 进入 Holo 定位并得到落点；本机 `FieldEntry` 拒收 TextEdit 正文区（无 `AXEnabled`、无标签） | Q-16 | 已修 `a46780c` |
| 7 | `T04-attempt7.trace.jsonl` | `FieldEntry` 通过；`Desktop.uncovered` 判 `blocked` | Q-17 | 已定位，用户指示暂不改；诊断 `2758108` |
| 8 | `T04-attempt8.trace.jsonl` | `blocked` 证据：落点 `(512,292)` 在 TextEdit 窗口 `[612..1198]` 外；另两次首步多带 `target` 被拒 | Q-17 / Q-18 | Q-17 暂缓；Q-18 待修 |

**T04 当前结论**：写入链路尚未验证成功；功能层的前置修复（参数容错、控件校验、流式背压）已完成并有测试覆盖，剩下的阻塞是定位越界（Q-17），计划随「无前置框定 + 窗口约束定位」重构一并解决（见 `../PRODUCT_DIRECTION.md` R-1/R-5）。

## 三、问题台账状态

| 编号 | 问题 | 状态 | 说明 / commit |
|---|---|---|---|
| Q-01 | 任务级确认缺失，后续点击仍逐次确认 | 待修 | 用户重点反馈；产品核心价值 |
| Q-02 | 语音打断无差别取消整个任务 | 待修 | 与 Q-01 强耦合 |
| Q-03 | 取消后旧 key 触发 `bad_tool`，提示不友好 | 待修 | |
| Q-04 | 点按数字 7 成功但本机观测 `unchanged` | 待修 | 局部像素窗口过窄 |
| Q-05 | 应用选择器易误选（Home.app） | 待修 | 重构后选择器不再是前置入口 |
| Q-06 | `core.interrupt` 来源不可观测；空队列打断仍清播放 | 待修 | |
| Q-07 | 验收日志空闲 `halt(reset)` 噪声 | 待修 | |
| Q-08 | 长回答与 120 秒积压 / 10 分钟上限边界未覆盖 | 待验证 | 需补用例 |
| Q-09 | 音频配置变化重启时播放连续性 | 待验证 | 需外放↔耳机切换用例 |
| Q-10 | 远距离识别失败无反馈，模型给出误导性拒绝 | 待修 | T03 附带观察 |
| Q-11 | 启动 TextEdit 停在新建/打开面板 | 待修 | |
| Q-12 | 后续 `desktop_step` 参数被拒（多带 `app`） | **已修复** `0207a9d` | 90 项测试通过；待 T04 重构后回归 |
| Q-13 | 实时连接中途断开无法分类 | 待修 | 需记录错误分类并支持恢复 |
| Q-14 | CorePipe 24 条上限误杀正常流式会话 | **已修复** `c178e8a` | 已加 `core.overload` 诊断；待回归 |
| Q-15 | LiveLink.Outbox 20 条上限误杀会话 | **已修复** `ec2fefc` | mic 可丢、控制包上限 64；待回归 |
| Q-16 | TextEdit 正文区被 `FieldEntry` 拒绝 | **已修复** `a46780c` | 缺 `AXEnabled` + 无标签；已过 `MacChecks` |
| Q-17 | Holo 落点越出 TextEdit 窗口，被 `uncovered` 判 `blocked` | **已定位·暂不改** | 用户指示先记录；诊断提交 `2758108` |
| Q-18 | 首步 native `desktop_step` 多带 `target` 被拒 | **待修** | 与 Q-12 同类；日志已带 `why` |

## 四、代码与文档提交索引（round-01）

| commit | 内容 |
|---|---|
| `5fd45df` → `abd7ba0` | PR #1 修复两处 Swift 6.4/macOS 27 SDK 编译错误后合并 main |
| `616db88` | 回声消除/单声道 tap/配置变更恢复/120 秒播放上限；`app_action` 仅授权模式暴露；`dev.sh` 清理 stage |
| `1e7f596` | 验收日志基础设施（`mac/Trace.swift`、`Controller`/`Audio` 埋点、`docs/acceptance/`） |
| `c02c3d2` / `10d6b4b` / `3929c67` | 记录 T01 / T02 / T03 验收结果与日志 |
| `c178e8a` | 修复 Q-14（CorePipe 固定上限） |
| `ec2fefc` | 修复 Q-15（Outbox 固定上限）；`core.hint.why` 诊断 |
| `0207a9d` | 修复 Q-12（非 native 步骤多带 `app`）；T04 attempt 5 |
| `a46780c` | 修复 Q-16（`FieldEntry` 接受无标签纯 `AXTextArea`、缺失 `AXEnabled`）；T04 attempt 6 |
| `2758108` | 落点坐标与 `guard.blocked` 顶层窗口诊断；T04 attempt 7 |
| `eb742ad` | 记录 T04 attempt 8；Q-17 证据与 Q-18 |

## 五、下一步

1. 按 `docs/PRODUCT_DIRECTION.md` 第 5 节实施重构（无前置框定 → 动作时授权 → 任务级确认一次 → 窗口约束定位 → 文案区分 → 打断语义）。
2. 重构完成后回归：T02（一次确认完成打开+点击）、T03（取消不执行）、T04（自动进 TextEdit 写入并读回 `entered`）、T01（回声不回归）。
3. 继续 T05+：框选本地网页、拒绝/超时路径、外放↔耳机切换（Q-09）、长回答（Q-08）。
4. 本轮验收记录与代码一起交 GPT 6.3 Astra 做二次优化评审。
