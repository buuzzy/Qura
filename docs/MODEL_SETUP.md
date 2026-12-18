# Qura · Holo4 申请、充值与模型配置

Qura 不需要同时开通三家服务。想先低成本验证链路，用已有的百炼 Key 选择 Qwen VL，或用 Holo3.1 免费层测一张合成图。想测 **Holo4**，则需要 H Company 的 **Models API 推理额度**。不需要购买托管智能体套餐，也不用下载模型权重。

| 用途 | 实时视听 | 默认定位 | 需要填写 |
| --- | --- | --- | --- |
| 只测 Holo 合成图或文字定位 | 无需启动 | Holo | Holo Key |
| 只用已有百炼账户 | Qwen Omni Realtime | Qwen VL | 百炼 Key、对应地域、业务空间 ID（3.8 必填） |
| 已有 Gemini 和百炼 Key | Gemini Live | Qwen VL | Gemini Key、百炼 Key 及百炼地域配置 |
| 默认组合 | `gemini-live-1` | `holo4-35b-a3b` | Gemini Key、Holo Key 和 Holo4 付费额度 |
| 同图对比 | 不用实时服务 | Holo 与 Qwen VL 同时调用 | Holo Key、百炼 Key 及各自模型权限 |

单独做对比时没有必要启动麦克风。实时服务没有配置定位服务时，可以先测对话；请求定位会提示缺少对应密钥。若暂时没有业务空间且只测定位，实时下拉框保留 Gemini 默认值即可，不必先填 Gemini Key。

## 一、从零接入 H Company

### 1. 注册并选对产品

1. 从 [H Company Models API](https://hcompany.ai/models-api) 进入 **Get API key**，或直接打开 [H Platform 的 Models API 入口](https://platform.hcompany.ai/?product=modelsapi&source=docs)。未登录时按页面指引注册、验证并登录。
2. 如果账户下有多个组织或项目，确认准备创建密钥、充值和看用量的是同一计费主体。选择 **Models API**，不是 **Agents API**。前者按模型推理计费，后者提供托管环境与会话，Qura 不用后者。
3. 在平台的 API Key 管理入口生成一把用于这台 Mac 的密钥。如果允许命名，可用 `Qura-M4`。具体按钮文字可能随控制台版本变化，以官方入口为准。
4. 只在自己的 Mac 上复制密钥。不要把它发给 Agent 或贴到对话、仓库、终端历史、截图、`.env` 或测试报告。无需在 Qura 中填 API 域名，也无需按官方 SDK 示例安装 Python 包。

### 2. 先决定是免费验证还是充值

[官方价格](https://hcompany.ai/pricing)及[额度说明](https://hub.hcompany.ai/models-api/overview#rate-limits-and-credits)核对日期：2026-12-18。下列为美元 / 100 万 Token，**不是每张图价格**。最终以账户显示、当次用量和最新条款为准。

| 设置里的模型 ID | 输入 | 缓存输入 | 输出 | 适合用途 |
| --- | ---: | ---: | ---: | --- |
| `holo3-1-35b-a3b` | $0.25 | $0.025 | $1.80 | 官方提供免信用卡免费层，10 请求/分钟；表中是付费单价 |
| `holo4-35b-a3b` | $0.30 | $0.03 | $2.00 | 付费；Qura 初始选择，优先考虑成本与响应速度 |
| `holo4-27b` | $0.40 | $0.04 | $3.00 | 付费；用同一目标独立比较，不预设会更准 |

**不想充值**：在 Qura 中主动选择 `holo3-1-35b-a3b`，按第 4、5 步验证。默认 Holo4 并不是免费型号。程序不会在余额不足时自行切换模型或重复请求。

### 3. 需要 Holo4 时，由账户持有人充值

1. 打开 [Models API 充值入口](https://platform.hcompany.ai/settings/billing?product=modelsapi&source=docs)，选择 **Inference credits**，核对账户、产品和现有余额。不要把 Agents API 的会话额度当作推理余额。
2. 选择添加推理额度的入口，按页面提供的金额与付款方式操作。首轮只需验证单图，建议先选择自己能接受的小额选项。确认币种、实际应付金额、税费及是否有自动续充，再由账户持有人本人完成付款。不要把支付信息交给程序或 Agent。
3. 回到 [Billing → Inference credits](https://platform.hcompany.ai/settings/billing) 查看余额和用量。官方提示到账可能需要约 15 分钟。已扣费但余额没变时不要重复支付，先核对订单、账户和支付结果；仍有疑问可联系 `support@hcompany.ai`。
4. 额度检查发生在请求开始前，低余额下单次大请求可能产生小额超出。官方说明未用额度可能在购买一年后过期，默认不退款，受地区规定和[条款](https://hcompany.ai/terms-of-use)约束。Qura 的时长与次数限制不是金额封顶。

### 4. 把密钥填入本机 Qura

1. 先按 [Mac 验收说明](MAC_HANDOFF.md) 跑完离线部分，执行 `bash dev.sh run`。
2. 选择悬浮栏「更多 → 打开设置」。将「默认定位」设为 **Holo**，在「Holo 型号」选你有权使用的型号。
3. 在 **Holo Key** 输入框粘贴密钥本身，不带 `Bearer `、引号或换行。保持「允许请求单击」关闭，按「保存」。如果只更换型号，其余密钥框留空即可，留空不会清除旧值。
4. 模型与地域偏好保存在本机用户偏好中；密钥由原生端存入 macOS 钥匙串。若系统询问钥匙串访问，核对发起应用后自行决定。请关闭密钥页面、清理剪贴板中的敏感内容，再开始任何真实桌面共享。
5. 换机需要在新 Mac 重新配置。要移除本机副本，选「更多 → 移除本机密钥」。要真正停用一把密钥，仍需到发放平台撤销。怀疑泄漏时先在发行方撤销，再生成新密钥。

### 5. 只用虚构界面做第一次验证

在仓库根目录操作。以下命令会连接官方服务，须在目标 Mac 上由用户确认后运行。

```bash
bash dev.sh lab models --online
```

此命令使用本机 Holo Key 向 `https://api.hcompany.ai/v1/models` 发目录请求，不发图、不做推理。看到「已就绪」只说明目录报告服务状态，不证明本账号有 Holo4 付费调用权限。出现「未列出」或下线计划，先查[模型目录文档](https://hub.hcompany.ai/models-api/list-models)。

确认所选型号、用量后，单独运行：

```bash
bash dev.sh lab holo --online
```

这会向 `https://api.hcompany.ai/v1/chat/completions` 发送一张内存绘制的文件列表图，要求找出右上角 **New folder**。不会录制真实桌面、打开麦克风或操作鼠标。看输出中的实际型号、是否命中、偏差与毫秒数。若返回坐标但偏离，说明接口已返回可解析的结果，不能算定位命中。

Qura 按[官方元素定位示例](https://hub.hcompany.ai/models-api/element-localization)构造单图、无历史、低温度的请求，关闭思考，约束 JSON 坐标格式。两轴为 `0…1000` 的整数，左上角为原点；`(0,0)` 是本项目约定的「未找到」。请求由 Swift 直接发送，无第三方转发服务。

## 二、Gemini Live 与百炼

### Gemini

- 使用可调用 Gemini Developer API 的现有 Key。可在 [Google AI Studio](https://aistudio.google.com/) 核对所属项目、模型权限和账单；见 [API Key 文档](https://ai.google.dev/gemini-api/docs/api-key)。无需把 Key 写入源码。
- 「实时视听」可选 `gemini-live-1` 或 `gemini-4-live`。把 Key 填到 **Gemini Key**，按「保存」。模型列表是代码支持范围，实际可用性取决于账号和服务商。
- 当前适配 [Live API WebSocket](https://ai.google.dev/api/live) 的 `BidiGenerateContent`，包含音频、视频帧、输出字幕与[非阻塞工具](https://ai.google.dev/gemini-api/docs/live-api/tools)。未适配 Live Interactions 的全双工接口。不要复制完整 WebSocket URL 进日志，鉴权信息可能在查询参数里。

### 阿里云百炼

1. 在[百炼控制台](https://bailian.console.aliyun.com/)切换到准备测试的地域，再进入对应业务空间。用该地域和空间的可用 [API Key](https://help.aliyun.com/zh/model-studio/get-api-key)。若同一把 Key 用于实时和定位，需分别确认 Omni Realtime 与 Qwen VL 权限。
2. 取业务空间详情或推理 API Host 中的 **Workspace ID**。例如示意域名 `example-123.cn-beijing.maas.aliyuncs.com` 在 Qura 只填 `example-123`，不是完整 URL、显示名称、账号 ID、项目 ID 或 Key。请勿照填示例值。
3. 在设置选「百炼地域」：北京 `cn-beijing` 或新加坡 `ap-southeast-1`。填「业务空间」和 **百炼 Key**。程序不自动跨地域重试；端点可构造不表示该地域一定提供某个模型。
4. 实时选 `qwen3.8-omni-flash-realtime` 时必须填写空间 ID。也可选择 `qwen3.5-omni-plus-realtime` 或 `qwen3.5-omni-flash-realtime`。对于 3.5 或独立 VL，留空时程序尝试所选地域的兼容共享端点；新账户优先用控制台提供的专属空间。参考 [Omni WebSocket](https://help.aliyun.com/zh/model-studio/omni-realtime-websocket-access) 和 [实时多模态](https://help.aliyun.com/zh/model-studio/realtime)。
5. 只测定位可将「默认定位」选为 **Qwen VL**，在「Qwen 视觉」选 `qwen3-vl-plus` 或 `qwen3-vl-flash`，保存后用 `bash dev.sh lab qwen --online` 单测。请求只使用标准接口字段，不附加 `response_format`、`enable_thinking` 或 `vl_high_resolution_images` 等选项；模型返回固定的 `[x, y]` 两个整数，仍按严格规则校验。参见[视觉理解](https://help.aliyun.com/zh/model-studio/qwen-vl-compatible-with-openai)与[请求参数](https://help.aliyun.com/zh/model-studio/qwen-api-via-openai-chat-completions)。

## 三、哪些信息会离开 Mac

- **离线**：`doctor`、`test`、`lab demo`、三点自检不调用模型。真实对话或定位不能离线完成。
- **合成图在线实验**：只发送虚构界面及目标给所选服务，不发送真实桌面。`compare` 会分别计费，开始前要求两把定位 Key 都可用。
- **主屏定位**：每次重新采集单张高清主屏 JPEG，长边最多 3456 px、面积最多约 700 万像素；对比模式中同一份 JPEG 发往两家。复核单击时另取的检查画面只在本机比较；若还在实时共享，常规实时帧仍会继续发送。
- **实时共享**：麦克风和约每秒一帧的主屏画面持续发往当前实时服务，收到定位请求时可能额外上传高清图。停止共享只能阻止后续采集，不能撤回已发送内容。先隐藏敏感窗口及通知，再按「开始共享」。
- H Company 在[数据留存说明](https://hub.hcompany.ai/models-api/overview#data-retention)中称默认不保存提示词和响应，会记录调用时间、模型和 Token 数。这不等于画面留在本地，也不适用于其他供应商。请按账户条款和所在组织要求决定是否上传。

## 四、快速排错

| 表现 | 下一步 |
| --- | --- |
| 提示缺 Key / 钥匙串不可用 | 核对当前选择和本机钥匙串访问，不把密钥粘贴到命令行或报告 |
| 400 / 422 | 核对型号、实时协议版本、接口参数与地域。先重现单个请求 |
| 401 / 403 | 先核对是否填错服务商、附带 `Bearer`、地域/空间不一致或无模型权限 |
| Holo 402 | 看 Inference credits 与账户层级；免费层可手动改选 Holo3.1。不要自动充值或重试 |
| 404 / 未列出 | 检查对应产品与模型目录、地域开通范围、下线状态 |
| 429 | 先停，检查额度与速率限制，遵守服务商给出的等待时间。不要循环跑整套 |
| 连接超时、5xx | 记录错误码和服务名，确认网络可达与服务状态；不要通过未知中转传送 Key 或画面 |
| 未找到 / 坐标无效 | 用单个、唯一的可见控件，区分服务返回无目标与格式错误。不要把像素值直接当千分坐标 |

更多：[H Company 错误码](https://hub.hcompany.ai/models-api/errors) · [Mac 验收与评分](MAC_HANDOFF.md) · [返回项目首页](../README.md)
