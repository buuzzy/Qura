<div align="center">

# Qura

**你说，我做** —— macOS 原生实时视听桌面助手

看着屏幕听你说话，直接操作电脑：点击、输入、拖动、长按、调滑杆，直到任务真正完成。

<p>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-0ea5e9?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Live-实时视觉%20%2B%20流式执行-7c3aed?style=flat-square" alt="Live 实时视觉 + 流式执行" />
  <img src="https://img.shields.io/badge/Model-Gemini%20Live%20%2F%20Qwen%20Omni-334155?style=flat-square" alt="Gemini Live / Qwen Omni" />
  <img src="https://img.shields.io/badge/License-Apache%202.0-475569?style=flat-square" alt="Apache-2.0" />
</p>

<p>
  <strong>简体中文</strong> &nbsp;|&nbsp; <a href="README.en.md">English</a>
</p>

</div>

<br />

## 这是什么

Qura 是一个跑在 Mac 上的语音桌面助手。点悬浮栏开始共享后，它会：

1. **持续看屏幕**（约每秒一帧）并听你说话；
2. **边看边做** —— 不走"截图 → 规划 → 再执行"的回合制，一轮里可以连续发出多个动作；
3. **如实汇报** —— 每个动作都带观测结果，失败就说失败，不允许谎报完成。

它不是聊天机器人加一个"帮我点一下"的按钮，而是一个**通用**的桌面操作者：不针对任何具体应用写规则，斗地主、麻将、浏览器表单、邮件客户端走的是同一套动作与校验逻辑。

> ⚠️ Qura 会真实操作你的电脑。发送、删除、保存、提交、购买、退出等操作**直接执行，没有二次确认**。请在可承受的范围内使用，不要在含敏感信息的窗口上开启共享。

<br />

## 核心能力

| 能力 | 说明 |
| :--- | :--- |
| **实时视觉 + 流式执行** | 实时模型（Gemini Live / Qwen Omni）持续接收主屏画面与麦克风，同一轮可给出多个 `desktop_act`，本机按顺序执行并逐条回结果；任何一步失败、界面无变化或窗口切换，立即取消剩余动作。 |
| **精确点击，不猜坐标** | 目标只写名称（如"出牌""发送"）。本机先用辅助功能树（AX）精确定位；AX 找不到时才把截图交给定位模型（Holo / Qwen VL）兜底。拖动**起点**必须来自 AX 控件 —— 猜测的起点会误抓别的控件。 |
| **双脑协作** | 遇到需要推理的局面（规则博弈、复杂取舍），实时模型调用 `think`，本机把当前屏幕截图 + 可读文本 + 最近操作一起交给顾问模型（Gemini flash 系列）推算下一步。 |
| **动作诚实性** | 每个动作返回 `changed` / `unchanged` / `failed` / `focused` / `satisfied` / `visual`；同一动作连续两次无效，第三次直接拒绝；最近一步失败时 `finish_task(completed)` 会被本机驳回。 |
| **通用控件** | 点击、双击、输入、按键、菜单、打开应用、等待、读取文本、**拖动**、**长按**、**滑杆**。 |
| **人机接管** | 操作期间你一动物理键鼠，立即取消当前动作与整条队列，并告知模型停止。 |
| **全量诊断** | 一次运行一个目录：每个动作前后的截图、完整可读文本、模型原文与参数、送给定位/顾问的画面。失败可以直接从日志定位。 |

<br />

## 架构

```mermaid
flowchart LR
  subgraph 宿主["macOS 原生宿主（Swift · AppKit）"]
    A[Controller<br/>会话 / 动作队列 / HUD]
    B[TaskRunner<br/>定位 · 执行 · 观测]
    C[NativeTarget<br/>AX 精确解析]
    D[Pointer / Actions<br/>鼠标轨迹 · 键盘]
    E[AXDigest<br/>可读文本 / 增量]
    F[Screen / Audio<br/>采集 · 播放]
    G[Trace<br/>摘要 + 全量诊断]
  end
  subgraph 核心["Python 核心（core/）"]
    H[realtime<br/>协议适配 · 提示词]
    I[engine<br/>参数校验 · 流式队列 · 完成校验]
    J[ground<br/>定位模型请求]
  end
  subgraph 服务["模型服务"]
    K[(实时模型<br/>Gemini Live / Qwen Omni)]
    L[(定位模型<br/>Holo / Qwen VL)]
    M[(顾问模型<br/>Gemini flash)]
  end

  F -->|每秒一帧 + 麦克风| A --> H --> I --> K
  K -->|desktop_act / think / finish_task| I --> A --> B
  B --> C
  B --> D
  B --> E
  B -->|AX 找不到时| J --> L
  B -->|think| M
  B --> G
  H --> G
```

- **宿主**负责"手"和"眼"：采集、AX 解析、指针轨迹、动作队列、观测与诊断。
- **核心**负责协议层：提示词、工具 schema、参数校验、流式队列、完成校验。
- 模型只提供**意图**（做什么、对谁做），坐标与落点永远由本机解析。

<br />

## 快速开始

### 环境要求

- **macOS 14+**，Apple Silicon，**原生 arm64 终端**（不要在 Rosetta 下构建）
- Xcode Command Line Tools（`xcode-select --install`），macOS 14+ SDK
- Python 3.9+（**无需**安装任何第三方依赖）
- 自备模型密钥（见下一节）

### 构建与运行

```bash
git clone https://github.com/buuzzy/qura-macos.git
cd qura-macos

bash dev.sh doctor   # 环境检查（不读密钥、不申请权限）
bash dev.sh test     # 220 项离线测试 + 原生离线自检
bash dev.sh run      # 构建或复用 build/Qura.app 并打开
```

| 命令 | 作用 |
| :--- | :--- |
| `bash dev.sh run` | 首次构建或复用同一路径的应用并打开；只改 `core/` 时可在菜单选「开发者工具 → 重载核心」 |
| `bash dev.sh build` | 仅在本机原生源码或签名选项变动时构建（改动前先退出正在运行的 Qura） |
| `bash dev.sh test` | 离线 Python 测试；Apple Silicon 上同时编译原生代码并执行离线自测 |
| `bash dev.sh doctor` | 检查环境，不读密钥、不申请系统权限 |
| `bash dev.sh lab demo` | 离线合成界面演练，不使用真实桌面或密钥 |
| `bash dev.sh lab holo\|qwen\|compare --online` | 只发送**合成图**给定位服务做对比（会计费） |

可选环境变量：`QURA_PYTHON` 指定 Python 绝对路径；`QURA_SIGN_ID` 指定本机签名身份（`-` 表示临时签名）。

### 首次授权

在 **系统设置 → 隐私与安全性** 中授予 Qura：

- **麦克风**（实时语音）
- **辅助功能**（读取控件、注入鼠标键盘）
- **屏幕录制**（采集主屏）

临时签名的构建在重编译后可能需要重新授权。

<br />

## 模型配置

Qura 不绑定单一服务商，密钥由原生端存入 **macOS 钥匙串**，不写进源码或配置文件。

| 用途 | 可选模型 | 需要填写 |
| :--- | :--- | :--- |
| **实时视听**（看屏幕 + 听 + 操作） | `gemini-live-1`、`gemini-4-live`、`qwen3.8-omni-flash-realtime`、`qwen3.5-omni-plus-realtime`、`qwen3.5-omni-flash-realtime` | Gemini Key，或百炼 Key + 地域 + 业务空间 ID |
| **定位兜底**（AX 找不到目标时给坐标） | Holo：`holo4-35b-a3b`、`holo4-27b`、`holo3-1-35b-a3b`；Qwen VL：`qwen3-vl-plus`、`qwen3-vl-flash` | Holo Key 或百炼 Key |
| **顾问**（`think`） | Gemini flash 系列（自动选择可用型号） | Gemini Key |

配置入口：悬浮栏「更多 → 打开设置」。完整说明（申请、计费、地域、排错）见 **[docs/MODEL_SETUP.md](docs/MODEL_SETUP.md)**。

<br />

## Live 动作与观测语义

模型可调用的动作（`desktop_act`）：

| 动作 | 参数 | 说明 |
| :--- | :--- | :--- |
| `click` / `double_click` | `target`、可选 `nth` | 目标写名称；同名多个时用 `nth`（从 1 开始） |
| `type` | `target`、`text` | 1–300 个可打印字符（邮箱、网址、数字、换行均可）；写入后轮询控件自身值核对 |
| `press` | `keys` | `enter` `tab` `escape` `backspace` 方向键，以及 `cmd+字母`（`cmd+q` 被排除） |
| `menu` | `menu` | 形如 `文件>新建` |
| `open_app` | `app` | 未运行则启动，已运行则切到前台 |
| `drag` | `target`、`destination` | 起点必须是可访问控件；终点可由定位模型兜底 |
| `long_press` | `target`、可选 `ms` | 默认 700 ms，最长 5000 ms |
| `slide` | `target`、`value` | 按滑杆范围换算拖动位置，拖不到位再点轨道 |
| `wait` | — | 事件驱动：可读文本真正变化就立即返回，最长约 8 秒 |
| `inspect` | — | 只读，返回更完整的可读文本（最长约 6000 字） |

另有 `think`（向顾问提问，附带当前截图）与 `finish_task`（结束任务）。

每个动作的观测结果：

| observation | 含义 | 模型应如何理解 |
| :--- | :--- | :--- |
| `changed` | 可读文本发生变化 | 动作生效 |
| `focused` | 界面文本未变，但焦点已进入控件 | 生效（例如点进输入框），**不要重复点击** |
| `satisfied` | 目标状态本来就已满足 | 成功，**不要重做** |
| `visual` | 手势已发出，但读数无法证明结果 | **以画面为准**确认 |
| `unchanged` | 什么都没变 | 可能没生效，换方法 |
| `failed` | 动作未发出或被拒绝 | 读原因后换方法 |

<br />

## 诊断与排错

默认只有摘要日志（`~/Library/Logs/Qura/trace.jsonl`）。要定位"点偏了 / 模型看错屏幕 / 谎报完成"，打开**全量诊断**：

```bash
touch ~/Library/Logs/Qura/diagnostics.on     # 之后每次启动都记录；删除该文件即关闭
# 或单次：QURA_DIAG=1 open build/Qura.app
```

每次启动生成 `~/Library/Logs/Qura/sessions/<时间戳>/`：

| 文件 | 内容 |
| :--- | :--- |
| `session.json` | 模型、协议、定位模型、地域、系统版本、pid |
| `trace.jsonl` | 每个动作的完整请求与结果、每步前后的可读文本全文、目标解析（AX 命中的角色+标签，或定位模型的截图+坐标）、顾问问答、结束时屏幕全文 |
| `core.jsonl` | 系统提示词、模型每条消息（完整参数、文本、语音转写）、回给模型的每个工具结果、宿主事件与核心应答 |
| `shots/` | 每个动作**前后**的截图、送给定位/顾问的截图、模型每秒看到的画面采样 |

诊断只旁路记录，不改变任何行为。

<br />

## 测试与实测

**离线**：`bash dev.sh test` —— 220 项 Python 测试 + 原生离线自检；CI（`.github/workflows/qura-mac.yml`）在 `macos-15` 上跑 `doctor` / `test` / `lab demo`。离线测试不调用任何模型，不代表真实桌面操作通过。

**真机实测**（`gemini-4-live` + 顾问 `gemini-3.8-flash`，记录见 `docs/acceptance/`）：

| 轮次 | 任务 | 结果 |
| :--- | :--- | :--- |
| round-08 | 斗地主：打完一局并赢下 | **137.5 秒获胜**，未点「再来一局」，未用提示/托管 |
| round-09 | 二人麻将：打完一局 | **129.8 秒胡牌**，17 次操作中 15 次点击全部生效，0 次无效点击 |
| round-10 | 通用控件：输入 / 滑杆 / 长按 / 拖动 | **28.8 秒四项全部到位**，屏幕核对一致 |

每一轮的失败与修复都写在对应的 `RESULTS.md` 里，包括模型谎报完成、AX 读数滞后、定位服务限流等真实问题。

<br />

## 目录结构

```
qura-macos/
├── core/            Python 核心：协议适配、提示词、参数校验、流式队列、定位请求
│   ├── realtime.py    实时协议（Gemini Bidi / Qwen Omni）、提示词与工具 schema
│   ├── engine.py      动作校验、流式队列、完成校验、诊断记录
│   ├── ground.py      定位模型请求（Holo / Qwen VL）
│   ├── compatible.py  兼容协议适配
│   └── studio.py      本机作品操作（文本 / 媒体）
├── mac/             Swift 原生宿主
│   ├── Controller.swift  会话、动作队列、HUD、接管仲裁
│   ├── TaskRunner.swift  定位、执行、观测、顾问
│   ├── FieldEntry.swift  AX 控件解析与写入核对
│   ├── AXDigest.swift    可读文本与增量
│   ├── Pointer.swift     鼠标轨迹、拖动、长按
│   └── Trace.swift       摘要与全量诊断
├── tests/           离线测试（Python + MacChecks.swift）
├── tools/           验收脚本（qura_live.py 等）
├── docs/            模型配置、验收记录与证据
└── dev.sh           构建 / 测试 / 环境检查 / 离线演练
```

<br />

## 隐私与安全边界

**会离开这台 Mac 的内容**：

- 实时共享期间，**麦克风声音**与**约每秒一帧的主屏画面**持续发往所选实时服务；
- 定位请求时，额外发送一张高清主屏 JPEG 给定位服务；
- `think` 时，当前屏幕截图发给顾问模型。

停止共享只能阻止后续采集，**不能撤回已发送内容**。请先隐藏敏感窗口与通知再开始共享。

**本机侧边界**：

- 密码框与受保护内容（`AXSecureTextField` / `AXProtectedContent`）始终被跳过，不会被输入；
- `cmd+q`（退出）与 `cmd+shift+q`（注销）不可被模型发送；
- 密钥只存于 macOS 钥匙串，不写入源码、配置或日志。

**没有的机制**：发送、删除、保存、提交、购买、退出等操作**不设二次确认**。模型需要在执行前自行核对收件人、内容与时间；你只要求"填写 / 拟好"时不应点发送。

<br />

## 已知限制

- 部分应用（如微信）的辅助功能树读不到任何文本，模型只能靠画面判断目标，容易落空。
- 网页滑杆的 `AXValue` 可能不随指针操作刷新，宿主无法用读数证明结果，只能提示模型看画面。
- 定位服务会返回 429 限流，此时动作如实失败。
- 元素被拖到覆盖层上后 AX 可能解析不到，需要模型换名称或先 `inspect`。
- 实时模型不是为桌面操作专门训练的，复杂规则界面仍需要 `think` 顾问辅助。

<br />

## 致谢

本项目在实时视听 + 流式桌面操作的方向上受 OpenAI Skydive 与开源项目 [MiniSkydive](https://github.com/MiG-NJU/MiniSkydive) 启发。

<br />

## License

本项目基于 [Apache-2.0 License](LICENSE) 开源。
