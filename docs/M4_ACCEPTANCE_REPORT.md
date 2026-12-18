# Qura 0.1.0 · M4 实机验收报告

验收分支 `handoff/m4-v0.1.0`，提交 `e8838f4a6cefb6e77ca762bd8b1aa85e2402449b`，树 `d67fdbb271b15fc0d820b6778d2bd3795008ac5f`，与交付消息一致。本报告记录 Apple M4 实机上的编译、离线验收、真实模型联调与单击验收结果，以及过程中发现并修复的两个问题。修复位于本地分支 `fix/m4-acceptance-fixes`，未合并、未推送。

## 环境

- macOS 27.2.1，arm64（Apple M4），SDK 27.2，Swift 6.4.2，Python 3.13.12。
- 应用签名由临时签名切换为固定本机身份 `Developer ID Application: YIYANG CAI (QB576QUT2S)`，构建脚本记录于 `build/last-sign-id`；此后重编不再触发权限重新授权。
- 屏幕录制、麦克风、辅助功能均已授权。

## 离线验收

`bash dev.sh doctor`、`bash dev.sh test`、`bash dev.sh lab demo` 全部通过。Python 58 项用例通过，Swift 类型检查与 `tests/MacChecks.swift` 离线自检通过，无编译告警。悬浮栏启动正常，核心就绪后显示模型与模式；重载核心、悬浮窗归位、三点自检（最大指针偏差 0.2 pt）、定位测试与设置弹窗均验证通过。

## 模型联调

- Holo：目录查询三个型号均就绪；`holo3-1-35b-a3b` 合成图两次命中，偏差分别 20.1 px 与 5.0 px，耗时约 2 至 3 秒。Holo4 付费型号未测，需充值后在设置切换型号。
- Qwen VL：`qwen3-vl-plus` 修复后命中，距中心 5.0 px，1570 ms。百炼账户欠费期间返回 400（错误码 Arrearage），充值后恢复。
- Gemini：Key 目录查询 200；Live WebSocket 握手 `setupComplete`。首次连接失败为网络出口问题，开启 VPN 后恢复，非代码问题。

## 实时与单击

实时对话首句理解、圈选定位、打断与停止共享按计划通过。可逆单击全链路通过：确认前复核显示控件标签，确认后页面状态正确变化；过期拒绝、取消、窗口变化拒绝三个安全用例均符合预期，页面无副作用。测试页为一个本地无副作用按钮。

## 修复的问题

1. DashScope `qwen3-vl-plus` 在兼容接口上，用对象格式提示词或附加 `response_format`、`enable_thinking`、`vl_high_resolution_images` 时，稳定返回缺少 `"y"` 键的畸形 JSON。修复：只发送标准接口字段，提示词改为返回 `[x, y]` 两整数数组，解析器对 Qwen 严格校验数组，Holo 路径不变（提交 `2db7fa1`）。
2. Qwen VL 单次响应实测 6 至 13 秒，原 10 秒请求超时导致正常请求被误判超时。修复：放宽到 15 秒，仍在 16 秒定位预算内（同一提交）。
3. macOS 27 的「程序坞」进程常驻一个铺满主屏、层级 20 的窗口，排在普通应用窗口之前，单击覆盖窗口校验将其误判为遮挡，所有单击请求被拒。修复：仅忽略该全屏程序坞窗口，其他浮窗、对话框、菜单仍照常拦截（提交 `ef36c32`）。

## 未测项

`compare --suite` 六目标全套对比、`holo4-27b` 与 `holo4-35b-a3b` 付费型号、多屏与缩放变化场景。需要时按 `docs/MAC_HANDOFF.md` 第 3 节执行。
