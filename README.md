# hd2-intro-modder

> **工具版本 v1.4.2**｜ 变更历史见 [CHANGELOG.md](CHANGELOG.md)

把一段 MP4 打包成《绝地潜兵 2》开场动画替换 mod（一条命令）。

## 环境依赖

> **下载 RAD 前请保留可用的编码器。** 2025.05 和 2026.06 沿用原有流程。v1.4.2 支持实测的 **2026.11 和 2026.12** 构建。两版均已在《绝地潜兵 2》Steam Build 27243501 中正常播放开场并自然进入标题页。使用新版请先在「依赖检查」中确认显示「扩展格式」，并确保工具能找到游戏目录。

| 依赖 | 自动? | 获取 |
|---|---|---|
| RAD Video Tools (radvideo64.exe) | 仅检测，**`EXTENDED` 需要游戏 DLL** | https://www.radgametools.com/bnkdown.htm |
| Python 3.8+ | 仅检测，**可代下载** | https://www.python.org/downloads/ |
| **《绝地潜兵 2》本体**(提供 `bin\bink2w64.dll`,并用于重建原版告示视频) | **自动定位** | 你已经在玩这个游戏 :) |
| Wwise（默认流程必需；自备 `.wem` 可跳过） | 仅检测 | https://www.audiokinetic.com/download/ |
| ffmpeg/ffprobe（**必需**：保证任意分辨率都能出可用成品） | 仅检测，**可代下载** | https://ffmpeg.org/download.html |

> **首次运行**会打印完整依赖清单；之后只要没被阻断，就只提示一行（删掉 `deps\.deps-ok` 可强制重新列出）。
> 缺 **ffmpeg / Python** 时，打开 GUI 点「依赖检查」：程序会列出缺什么、逐条探测各下载源是否可达，并在你确认后下载解压到 `deps\`（若项目本身在系统盘，则改放到其他固定盘，避免占用 C 盘）。
> RAD Video Tools 与 Wwise 属于商业软件或需要账号，无法代下载，GUI 只给出官方地址。
> **构建校验**　无法适配画面、容器或 flags 不兼容、解码失败时会阻止打包。失败隔离只移动本次工作目录，保留最近 10 份。校验不能替代游戏内测试。

内置（无需安装）：binktest 工具、封装脚本、基底容器、Wwise Audio Conversion 项目（`wwise-project\`）；原版告示视频**不随包分发**，首次运行时从你的游戏重建（见上）。

> **游戏依赖**　打包前，工具用游戏自带的 bin\bink2w64.dll 检查视频是否能逐帧解码。默认从 Steam 注册表和库路径查找游戏，也可用 -GameDir 指定。DLL 仅在本次运行的临时目录中使用，不随包分发。
> 仅旧格式在已备好告示视频且传入 `-Wem` 时允许缺少 DLL，日志会标注 `[SKIP]`。请在安装前补齐游戏路径重新验证。`EXTENDED` 即使使用 `-Wem` 也必须提供本机游戏 DLL。
>
> **为什么首次运行会「重建告示视频」**：原版开场告示视频属于游戏数据，**本项目不分发**。首次运行时脚本会读取你游戏 `data\bundles.*.nxa` 里的包索引与数据块把它还原出来 —— 用**内置的纯 Python LZ4 解码器**，因此**不需要任何额外依赖、也不需要联网**。结果与游戏原版**逐字节相同**（SHA256 已实测一致）。默认复用已有告示。显式传入 `-GameDir` 时，脚本从指定安装的包文件临时提取告示，不覆盖原件。如果没有包文件，会提示并沿用已有告示。

## 安装依赖

### 下载校验与安装恢复

自动下载使用 [固定清单](tools/dependencies.json) 中的 Python 3.12.10 嵌入版和 Gyan FFmpeg 8.1.1 Essentials。需要 Windows 自带的 `curl.exe`。只能选清单内的 HTTPS 地址，解压前会核对整个 ZIP 的 SHA-256。校验失败请重新下载或改选清单内的其他来源。工具不会强制升级你已装好的可用版本。

若替换依赖时中断，请重新选择缺失的依赖并确认下载。工具会先检查本次安装记录，必要时从对应的 `.previous-*` 目录恢复。单独检查依赖不会修改安装。遇到记录异常时请保留原目录、备份和 `.install.pending`，避免手动合并。

如果界面已显示安装成功、无法重新勾选，但仍有待处理记录，请在工具目录运行以下命令。按实际情况把 `python` 换成 `ffmpeg`。已有可用版本时会跳过下载。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\deps.ps1 -Download -Which python
```

### 构建前检查

- 首次需要编码时，RAD 会先用三帧合成画面测试当前编码器和游戏解码器。预检通过记录可复用。选择强制重编会重新预检，`-NoCache` 会跳过记录的读写。旧格式使用外置 WEM 且缺少游戏 DLL 时，`HEADER_ONLY` 只表示文件头符合要求。
- 工具会检查工作盘、输出盘和中文路径编码所用的临时盘。压缩大小是估值，余量偏低会提示。低于已知所需空间和 16 MiB 预留时会停止。网络或重定向路径可能需要手动检查。

### RAD Video Tools（必需）

> **先检查依赖。** 只有 `radvideo64.exe` 的完整版本和 SHA-256 与实测的 2026.11 或 2026.12 构建完全匹配，依赖面板才会显示「扩展格式」（`EXTENDED`）。官网安装包可能变更。请保留现有可用版本，或使用自己的可信备份，避免非官方镜像。

1. [RAD 官方下载页](https://www.radgametools.com/bnkdown.htm) 未提供版本选择。若需 2025.05 或 2026.06，可向 [RAD 技术支持](https://www.radgametools.com/tech.htm) 询问官方获取方式。尚未找到这两版的官方公开下载链接。
2. 安装后运行「依赖检查」，核对实际选中的 `radvideo64.exe`。脚本依次搜索 `PATH`、项目根目录、项目内的 `RADVideo\` 和 `tools\`，再查 Program Files 下的 `RAD Video Tools\` 和 `RADVideo\`。有多个版本时，`PATH` 中的文件优先。
3. 请遵守 RAD 许可，勿随项目分发或上传到 GitHub。

### Wwise（仅换音频时需要，免费，需注册账号）

> 不想装 Wwise？直接用 `-Wem 音频.wem` 参数提供现成 wem 文件即可完全跳过（见下方「使用」）。

1. 注册免费 Audiokinetic 账号：https://www.audiokinetic.com/ （页面右上角 Sign Up）。
2. 下载并安装 **Wwise Launcher**：https://www.audiokinetic.com/download/ ，登录。
3. Launcher → 「Install」页 → 选择版本 **2025.1.2**（推荐：与随包工程同版本；**2025.1.2 或更高**均可，2026.1.3 (BETA) 也已实测可用）→ 点 Install。
4. 安装路径保持默认 `C:\Audiokinetic`（脚本会递归扫描该目录）。**装在别处也能用**：v1.3.3 起脚本还会扫各盘根下的 `Audiokinetic` 与 `Program Files (x86)\Audiokinetic`，并顺着桌面/开始菜单快捷方式的目标目录找（仅当该目录里就有 `WwiseConsole.exe` 时命中，Wwise Launcher 自己的快捷方式命不中）。仍找不到时用 `-Wwise <WwiseConsole.exe 路径>` 指定（会记到 `config.json`），或把该目录复制到项目根的 `Wwise\` 下。GUI 的「依赖检查」走同一套探测顺序。
5. 组件**只需勾选 Wwise Authoring**：SDK 和各平台组件都不需要——本工具只用命令行转换工具 `WwiseConsole.exe`，不装 SDK 更省磁盘。
6. 装完检查：`C:\Audiokinetic\Wwise<版本号>\Authoring\x64\Release\bin\WwiseConsole.exe` 存在即成功。

> **版本说明（已实测）**：项目自带**两套工程** —— `wwise-project\intro-convert\`（2025.1.2 创建，schema 132）与 `wwise-project\intro-convert-2026\`（2026.1.3 迁移，schema 139）。脚本按检测到的 Wwise 主版本**自动选用匹配的那套**，并且只对**输出目录里的工程副本**执行 `migrate`，所以仓库内的工程永远保持原样。
>
> 为什么必须这样：`migrate` 会把工程**就地**升级到当前 Wwise 的格式，且**不可回退** —— 实测 2026.1.3 把 schema 132 升到 139 后，2025.1.2 会拒绝加载（`Some files from the project have a schema version (139) more recent than the version supported by the application (132)` / `Error: Project contains errors and cannot be loaded`）；同版本调用则是空操作。你用自己的工程（`-Wproj`）时同样只在副本上被升级。
>
> 实测：2026.1.3 (BETA) 的 `migrate` 与 `convert-external-source` 都能正常跑完并产出可用的 wem（`Windows\audio.wem`，RIFF 头）。

## 使用

### 图形界面（推荐，双击即用）

双击项目根目录的 **`hd2-intro-modder.exe`** —— 选视频、点「开始生成」即可，全过程日志在窗口内实时显示，也可以直接把 MP4 拖进窗口。

> - 它不重新实现流程，而是调用同一份 `build-mod.ps1`，所以两条入口的行为永远一致。
> - 源码在 `gui\Hd2IntroModderGui.cs`；需要重新编译时：`powershell -ExecutionPolicy Bypass -File gui\build-gui.ps1`（用系统自带 .NET Framework 的 csc，**无需安装任何 SDK**）。

### 命令行 / 脚本入口

```powershell
powershell -ExecutionPolicy Bypass -File build-mod.ps1 -Video 视频.mp4
```

```powershell
# patch 编号 1，打包 zip
powershell -ExecutionPolicy Bypass -File build-mod.ps1 -Video 视频.mp4 -Num 1 -Zip

# 跳过 Wwise：直接提供现成 .wem
powershell -ExecutionPolicy Bypass -File build-mod.ps1 -Video 视频.mp4 -Wem 音频.wem
```

> 也可直接右键 `build-mod.ps1` → 「使用 PowerShell 运行」，会自动弹窗选视频。

### 重复构建

默认在 `output\.hd2-cache-v1\` 缓存 FFmpeg 预处理视频和通过全帧验证的 BK2。仅更换 `-Wem`、`-Out`、`-Num` 或 `-Zip` 时可以复用视频。查看日志中的 `[cache]` 判断各级是否命中。每次仍检查视频头并重新解码，缺少 DLL 时禁用 BK2 缓存。

主窗口分别显示 FFmpeg 和 BK2 缓存状态。无需转码时 FFmpeg 显示「跳过」。命中后仍要验证，请以最终构建结果为准。

- 点「管理缓存」可查看两级的条目数和占用，按级或全部清理。清理前会要求确认。
- 两级共用一个容量上限，范围 0–1024 GiB，默认 0 表示不限。保存正数上限时立即清理超额条目，此后每次启用缓存的构建成功后重新检查。优先删除写入时间较早的条目。
- 改过 RAD 窗口设置时勾选「本次强制重编」，或传入 `-ForceRebuild`。本次不读取旧缓存，打包成功后刷新可用的缓存。`-NoCache` 会跳过本次缓存读写，不能与强制重编同时使用。

缓存可能含源音视频。只分享最终补丁文件对或 ZIP。命令行也能管理缓存，在项目目录运行以下命令。清理命令直接生效，`-Stage` 可选 `FFmpeg`、`BK2` 或 `All`。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\cache-control.ps1 -Action Stats
powershell -NoProfile -ExecutionPolicy Bypass -File tools\cache-control.ps1 -Action SetLimit -LimitGiB 10
powershell -NoProfile -ExecutionPolicy Bypass -File tools\cache-control.ps1 -Action Clear -Stage FFmpeg
```

## 输出

`output\<视频名>\9ba626afa44a3aa3.patch_0` + `.patch_0.stream`

手动安装时，退出游戏后将两个文件一起放进 `Helldivers 2\data\`。patch 编号必须从 0 连续排列，避免覆盖已有文件。如果使用 Mod 管理器，先备份手动安装的补丁。管理器里的勾选状态和游戏目录中实际部署的文件可能不同，重新部署还可能移除手动安装的补丁。

### 检查部署状态

在主窗口点击 **部署检查**，核对 HD2MM 勾选的开场 Mod 和游戏目录里实际存在的补丁对。要核对某次构建，可以在命令行加上 `-Patch`。将示例路径换成你的安装和输出目录。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\check-deployment.ps1 -GameDir "D:\Steam\steamapps\common\Helldivers 2" -Patch "output\Example\9ba626afa44a3aa3.patch_0"
```

HD2MM 使用自定义存储目录时，可用 `-ManagerData` 指向包含 `enabled.json` 和 `Mods` 的目录。加 `-Json` 可获取结构化结果。检查只读，不会安装、重排或删除文件。若有多个开场来源、缺件或来源不明，请先核对文件并备份。文件匹配不能证明游戏实际加载了该补丁。

部署报告只检查 `9ba626afa44a3aa3` 包，查找每个 Mod 根目录或其直接下级 `data` 里的文件。纯文本补丁无需流文件。显示“未知”表示有部分信息无法确认。要读取自定义 HD2MM 配置，可用 `-ManagerDir` 指定其程序目录。字幕生成器还会单独核对游戏目录下其他包里的同表冲突。

### 回检成品

将以下示例中的补丁和游戏路径改为本机路径。`-Patch` 指向补丁本体，脚本自动读取同目录的 `.stream`。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\test-built-mod.ps1 -Patch "output\Example\9ba626afa44a3aa3.patch_0" -BinkDll "D:\Steam\steamapps\common\Helldivers 2\bin\bink2w64.dll"
```

脚本检查成品的偏移、长度、音视频头和开场 flags。提供游戏自带的 `-BinkDll` 时，会从成品中提取开场并逐帧解码。扩展格式必须传入 `-BinkDll`。只有旧格式允许省略此参数，仅做结构检查。回检不会安装补丁。确认实际播放时，请让开场自然结束，检查画面、声音和进入标题界面的过程。

### 可选的征兵字幕补丁（实验性）

如果原版征兵台词叠在片源字幕上，打开 **部署检查 → 实验性字幕补丁**，指定游戏根目录，按游戏的**字幕语言和地区**选择一项。切换语言时请重新生成对应的补丁。它会在 `output` 的新目录中单独生成 `9ba626afa44a3aa3.patch_1`，不需要配套的 `.stream`。普通视频构建默认保留原版字幕，也不改全局设置。

```powershell
python -B tools\intro-subtitles.py --game-dir "D:\Steam\steamapps\common\Helldivers 2" --language zh-CN --out-dir "output\intro-subtitles-zh"
```

- 只读诊断示例为 `python -B tools\intro-subtitles.py --diagnose --game-dir "D:\Steam\steamapps\common\Helldivers 2" --language zh-CN`。若索引、语言表或目标字幕发生变化，请停止使用旧字幕补丁并等待兼容性更新。
- 每次生成一张表。要只检查兼容性，可用 `--check-only` 替换 `--out-dir` 和路径。生成目录必须是新路径。
- 工具读取本机安装，核对游戏包索引、语言表和目标行的指纹，只清空一条征兵时间轴。当前覆盖 Steam Build 27243501 中全部 15 张征兵字幕表。游戏更新后如不匹配，请停止使用旧补丁。不要分发从本机生成的语言表。
- 退出游戏后，仅在本工具的视频补丁对位于 `.patch_0` 且槽位 1 空闲时，才把独立字幕补丁放在它们旁边。要恢复原版字幕，移出这份字幕补丁即可。不要覆盖其他文件，也不要留下跳号。
- 游戏按整张语言表加载补丁。其他 Mod 即使只改同表里的另一行也可能冲突。已有同表补丁时不要叠加使用。

<a id="subtitle-locales"></a>

#### 字幕语言代码 / Subtitle language codes

游戏资源把美式和英式英语分开存储。[Steam](https://store.steampowered.com/app/553850/Helldivers_2/?l=english) 的语言列表只显示一项英语。工具列出全部 15 张表，游戏菜单里的选项可能更少。

The game stores separate US and UK English tables. Steam lists English once. The 15 choices below refer to game resources and may differ from the in-game menu.

| `--language` | 字幕语言 | Subtitle language |
|---|---|---|
| `zh-CN` | 简体中文 | Simplified Chinese |
| `zh-TW` | 繁体中文 | Traditional Chinese |
| `en-US` | 英语（美国） | English (US) |
| `en-GB` | 英语（英国） | English (UK) |
| `es-ES` | 西班牙语（西班牙） | Spanish (Spain) |
| `es-419` | 西班牙语（拉丁美洲） | Spanish (Latin America) |
| `pt-PT` | 葡萄牙语（葡萄牙） | Portuguese (Portugal) |
| `pt-BR` | 葡萄牙语（巴西） | Portuguese (Brazil) |
| `de-DE` | 德语 | German |
| `fr-FR` | 法语 | French |
| `it-IT` | 意大利语 | Italian |
| `ja-JP` | 日语 | Japanese |
| `ko-KR` | 韩语 | Korean |
| `pl-PL` | 波兰语 | Polish |
| `ru-RU` | 俄语 | Russian |

## 注意

- 视频用 `bink2c /V6344` 编码，按编码器构建检查文件头，非 ASCII 路径已处理。
- 画面低于 720p 时等比缩放并补边到 1280×720，超过 2560×1440 时等比缩放并补边到 2560×1440。帧率超过 60 fps 时才限帧，保留常见小数帧率。需要重压时优先尝试 NVENC，失败则改用 libx264。
  - 参考：游戏原版开场动画是 `1280x720@30`，原版告示是 `3840x2160@30`。告示会沿用游戏原文件，不经过源视频转码流程。
  - 为什么要压：`bink2c` 编码耗时随「像素数 × 帧数」增长，且它**只能跑 CPU**（RAD 官方说明其压缩器为多线程 CPU 实现，无 GPU 通路）。4K/120fps 源会让编码时间放大到 30 分钟以上。
- FFmpeg 从原视频的默认音轨提取 48 kHz、16 位双声道 PCM，单声道复制到左右两边，再由 Wwise 转为 WEM。无音轨的视频需要提供 -Wem。
- 内置 Wwise 项目（`wwise-project\intro-convert`）可移植（零绝对路径），装 Wwise 即可用。
- `config.json` 记住非默认位置的 Wwise 路径。

## flags 校验失败（`flags=0x...`）怎么办

工具会检查 `.bk2` 的 `KB2n` 标记和完整 flags。`EXTENDED` 必须输出 `0x08040012`，其余构建（含未知构建）只接受 `0x40012`。不匹配时**不输出成品**（半成品移入 `output\failed\`）。

同一参数在不同构建上可能产生不同的 flags。下表列出实测组合，RAD 未公开各位的定义。

| flags（实测） | 对应 `/V` | 后果 |
|---|---|---|
| `0x40012` | `/V6344` | ✅ 旧格式（包括未知构建的预检要求） |
| `0x40010` | 不带 `/V`、`/V200`、`/V2248` | ❌ 游戏内崩溃（如手动用 RAD 图形界面编的、或 `/V6344` 没生效） |
| `0x40011` / `0x40013` | `/V4296` / `/V8392`（其它 slice 档） | ❌ 拒绝输出 |
| `0x40014` / `0x40016` | `/V270`（RAD 称 HDR）系列 | ❌ 拒绝输出 |
| `0x00000010` 等无 `0x40000` 位 | `/V201`（BA1.1，且容器变成 `KB2j`） | ❌ 拒绝输出 |
| **`0x08040012`**（也写作 `0x8040012`） | 2026.11、2026.12 在 `/V6344` 下的实测输出 | 仅限 `EXTENDED`，保留扩展头并用游戏 DLL 全帧解码 |

正式编码后发现 flags 异常时，工具会在 `log\` 下写一份 **`flags-mismatch-<时间>.txt`**，里面含：实际 encoder 路径 + 文件版本 + 完整 SHA256、容器魔数、源分辨率/fps、`decoded` 与 `expected` 位解析对照。

处理顺序：

1. **先看预检结果和编码器路径**。预检失败时可能还没有正式编码报告。依赖检测按 `radvideo64.exe` 的完整版本和 SHA-256 提示历史结果。同版本不同哈希仍属未知，以实际输出校验为准。
2. **若显示 `EXTENDED`，请核对游戏路径**，必要时用 `-GameDir` 指定。若需切回合法取得的 2025.05 或 2026.06，请确认编码器路径，勾选「本次强制重编」或传入 `-ForceRebuild` 重新预检。
3. 请用工具重新编码。不要手改文件头或把手动编码的文件放进 `output\`。改写 flags 无法修复位流，清除 bit 27 的安全性也未经验证。

## 故障反馈（报错怎么办）

点击「导出脱敏报告」，本机将生成 `output\diagnostics\hd2-diagnostics-*.json`。字幕问题请在字幕页选择对应语言后导出。报告只收集预设字段，包括依赖检测结果、清单版本、剩余空间、缓存、部署和字幕状态。清单版本仅指自动下载包。报告不会自动上传。

分享前请先检查报告，并补充复现步骤。避免粘贴完整日志、个人路径、原视频或游戏文件。诊断显示未知时，可以提供去除个人信息的报错片段。

## AI 协作声明

本项目由 XccQ114 维护。OpenAI Codex（包括 GPT-6.3 Astra）协助开发、测试和独立审查。GPT-6.2 Sol 参与了早期版本的开发。DeepSeek Harness（DeepSeek-V4.1-Flash，推理强度 Max）曾协助早期版本的批量核对和回归分析。

## 许可证

本项目采用 **CC BY-NC 4.0**（署名 — 非商业性使用），作者 **XccQ114**。它是作者自己的 [HD2-Mod 开发套件](https://github.com/XccQ114/hd2-mod-dev-kit) 的衍生工具。**任何再分发（含修改版）都必须保留署名**，不得冒充原创。

⚠️ **本仓库不分发任何游戏视频数据。** 原版开场告示视频由 `build-mod.ps1` 从你自己安装的游戏里重建（见上方「环境依赖」）。仓库里唯一与游戏数据相关的是 `assets\9ba626afa44a3aa3.patch_0` —— 一个约 1.1 MB 的补丁模板（第一个 SoundBank 的 `DATA` 区已清零，仍保留两个 SoundBank 的元数据和资源路径），版权归 **Arrowhead Game Studios / Sony Interactive Entertainment**，**不适用 CC 许可**，仅供个人在你自己拥有该游戏的机器上使用。

许可证全文见 [LICENSE](LICENSE)(CC BY-NC 4.0 官方文本);项目归属与署名要求、随包游戏数据说明、第三方组件清单与免责声明见 [NOTICE.md](NOTICE.md)。

## 文档

- [全流程详解（中文）](docs/HOW-IT-WORKS-cn.md)
- [How it works (English)](docs/HOW-IT-WORKS.md)

---

# hd2-intro-modder

> **Tool version v1.4.2** | see [CHANGELOG.md](CHANGELOG.md) for what changed

Turn a MP4 into a Helldivers 2 intro-replacement mod (one command).

## Requirements

> **Keep your working encoder before downloading RAD.** The workflow for 2025.05 and 2026.06 is unchanged. v1.4.2 supports the tested **2026.11 and 2026.12** builds. Both played their intros through to the title screen in Helldivers 2 (Steam build 27243501). Check for the extended format in the dependency panel and make sure the tool can find your game directory.

| Need | Auto? | Get it |
|---|---|---|
| RAD Video Tools (radvideo64.exe) | detect only, **`EXTENDED` requires the game DLL** | https://www.radgametools.com/bnkdown.htm |
| Python 3.8+ | detect only, **can be fetched for you** | https://www.python.org/downloads/ |
| **Helldivers 2 itself** (supplies `bin\bink2w64.dll`, and the source data for the notice video) | **auto-located** | you already own the game :) |
| Wwise (required by the default flow; skip it with a ready-made `.wem`) | detect only | https://www.audiokinetic.com/download/ |
| ffmpeg/ffprobe (**required** - guarantees a usable mod at any resolution) | detect only, **can be fetched for you** | https://ffmpeg.org/download.html |

> **The first run** prints the full dependency checklist; later runs only print one summary line as long as nothing was blocked (delete `deps\.deps-ok` to force the full list again).
> If **ffmpeg / Python** is missing, open the GUI and press "dependency check": it lists what is missing, probes every mirror, and - after you confirm - downloads and unpacks into `deps\` (or into another fixed drive when the project itself sits on the system drive).
> RAD Video Tools and Wwise are commercial / account-gated and cannot be fetched automatically; the GUI only points you at the official download pages.
> A failed resize, an incompatible Bink container or flags, or a failed decode blocks packaging. Quarantine is limited to the current work directory and retains the latest ten failures. These checks cannot guarantee in-game playback.

Built-in (no install): binktest tools, packager scripts, the base container template, and a Wwise Audio Conversion project (`wwise-project\`).

> **Game installation** — The full video check uses the game’s bin\bink2w64.dll in a temporary directory before packaging. The DLL is never bundled. The script searches Steam libraries or accepts -GameDir.
> Only the legacy format allows packaging without the DLL when the notice video is available and you supply `-Wem`. If you see `[SKIP]`, set the game path and verify before installing. `EXTENDED` requires the local game DLL even with `-Wem`.
>
> **Why the first run rebuilds the notice video**: the vanilla intro notice is game data, so **this project does not ship it**. On the first run the script reads the package index and data blocks inside your game's `data\bundles.*.nxa` and reconstructs it - using a **built-in pure-Python LZ4 decoder**, so it needs **no extra packages and no network**. The result is **byte-for-byte identical** to what the game ships (SHA256 verified). By default the build reuses an existing notice. An explicit `-GameDir` extracts a temporary notice from that installation without replacing the original. If bundles are unavailable, the build warns before reusing the existing notice.

## Install dependencies

### Verified downloads and recovery

Automatic downloads use the embedded Python 3.12.10 and Gyan FFmpeg 8.1.1 Essentials packages in the [version manifest](tools/dependencies.json). Windows `curl.exe` is required. Choose a listed HTTPS source. The installer checks the whole ZIP against its pinned SHA-256 before extraction. Retry a failed download or select another listed source. Existing working installations can stay in use.

After an interrupted replacement, select the missing dependency and confirm the download again. The installer checks its journal first and restores the matching `.previous-*` directory if needed. Checking dependencies alone leaves the installation untouched. If the journal is invalid, keep the original directory, backups and `.install.pending` for investigation.

If the GUI already shows the dependency as installed and disables the checkbox while a journal remains, run the following command in the tool directory. Replace `python` with `ffmpeg` as needed. A working installation skips the download.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\deps.ps1 -Download -Which python
```

### Before encoding

- RAD tests three synthetic frames with the selected encoder and game decoder before the first encode. A successful probe can be reused. Force rebuild repeats it. `-NoCache` skips reading and saving the record. For the legacy format with an external WEM and no game DLL, `HEADER_ONLY` indicates that only the header passed.
- Space checks cover the work and destination drives and temporary copies for non-ASCII paths. Low space for estimated compressed data triggers a warning. Falling below the known minimum plus 16 MiB stops the operation. Check network and redirected paths manually if free space is unavailable.

### RAD Video Tools (required)

> **Check dependencies first.** The tool shows the extended format (扩展格式, `EXTENDED`) only if the full version and SHA-256 of `radvideo64.exe` match the tested 2026.11 or 2026.12 build. The official installer can change. Keep a working installation or use your own trusted backup. Avoid unofficial mirrors.

1. The [official RAD download page](https://www.radgametools.com/bnkdown.htm) has no version selector. We found no public official download links for 2025.05 or 2026.06. Ask [RAD support](https://www.radgametools.com/tech.htm) about availability.
2. After installation, run the dependency check and verify the selected `radvideo64.exe`. The search starts with `PATH`, then checks the project root, its `RADVideo\` and `tools\` folders, and finally `RAD Video Tools\` and `RADVideo\` under Program Files. A copy on `PATH` takes priority.
3. Follow the RAD license. Do not redistribute the tools with this project or upload them to GitHub.

### Wwise (only needed to convert audio, free, requires account)

> Don't want Wwise? Pass a ready-made wem with `-Wem audio.wem` to skip it entirely (see "Use" below).

1. Create a free Audiokinetic account: https://www.audiokinetic.com/ (Sign Up, top right).
2. Download and install **Wwise Launcher**: https://www.audiokinetic.com/download/ , then sign in.
3. In the Launcher open the **Install** tab, pick version **2025.1.2** (recommended - same version as the bundled project; **2025.1.2 or newer** works, and 2026.1.3 (BETA) is verified too), click Install.
4. Keep the default install path `C:\Audiokinetic` (the script scans this folder recursively). **Installed elsewhere?** Since v1.3.3 the script also scans every drive's `Audiokinetic` and `Program Files (x86)\Audiokinetic`, and follows Desktop / Start-menu shortcuts (only when `WwiseConsole.exe` sits in that shortcut's own directory - the Wwise Launcher shortcut does not hit). If it still misses, pass `-Wwise <path to WwiseConsole.exe>` once (remembered in `config.json`), or copy that folder into the project's `Wwise\`. The GUI dependency panel uses the same lookup order.
5. Components: **only Wwise Authoring is needed** - no SDK or platform packages. This tool only uses the CLI converter `WwiseConsole.exe`, so skipping the SDK saves disk space.
6. Verify after install: `C:\Audiokinetic\Wwise<version>\Authoring\x64\Release\bin\WwiseConsole.exe` should exist.

> **Version note (measured)**: the package ships **two projects** - `wwise-project\intro-convert\` (created by 2025.1.2, schema 132) and `wwise-project\intro-convert-2026\` (migrated by 2026.1.3, schema 139). The script picks the one matching the installed Wwise major and only ever runs `migrate` on a **copy inside the output folder**, so the projects in the package are never rewritten.
>
> Why it has to be that way: `migrate` upgrades a project **in place** and that upgrade **cannot be reverted** - measured: after 2026.1.3 raised schema 132 to 139, 2025.1.2 refused to load it (`Some files from the project have a schema version (139) more recent than the version supported by the application (132)` / `Error: Project contains errors and cannot be loaded`), while calling it with the same version is a no-op. A project you pass with `-Wproj` is likewise only upgraded in the copy.
>
> Measured: 2026.1.3 (BETA) completed both `migrate` and `convert-external-source` and produced a usable wem (`Windows\audio.wem`, RIFF header).

## Use

### GUI (recommended - just double-click)

Double-click **`hd2-intro-modder.exe`** in the project root: pick a video, hit "Start", and the whole run streams into the window live. You can also drag an MP4 straight onto the window.

> - The GUI does not reimplement the pipeline - it drives the same `build-mod.ps1`, so both entry points always behave identically.
> - Source: `gui\Hd2IntroModderGui.cs`. Rebuild with `powershell -ExecutionPolicy Bypass -File gui\build-gui.ps1` (uses the csc bundled with the .NET Framework - **no SDK required**).

### Command line / script entry

```powershell
powershell -ExecutionPolicy Bypass -File build-mod.ps1 -Video video.mp4
```

```powershell
# patch number 1, zip the result
powershell -ExecutionPolicy Bypass -File build-mod.ps1 -Video video.mp4 -Num 1 -Zip

# skip Wwise: provide a ready-made .wem
powershell -ExecutionPolicy Bypass -File build-mod.ps1 -Video video.mp4 -Wem audio.wem
```

> Or right-click `build-mod.ps1` → "Run with PowerShell" to pick a file in a dialog.

### Repeated builds

The default cache in `output\.hd2-cache-v1\` holds FFmpeg intermediates and fully verified BK2 files. Changing `-Wem`, `-Out`, `-Num` or `-Zip` alone allows video reuse. Check the `[cache]` lines for hits. Each BK2 hit still goes through header checks and full decoding. A missing decoder DLL disables the BK2 cache.

The main window shows separate FFmpeg and BK2 results. FFmpeg shows a skip when no adaptation is needed. A hit still requires validation. Check the final build result.

- Open `管理缓存` to view entry counts and sizes, then confirm a cleanup for either level or both.
- Set a shared limit of 0–1024 GiB. The default 0 is unlimited. A positive limit removes the oldest writes first when necessary, both on save and after successful cache-enabled builds.
- After changing RAD settings, select `本次强制重编` or pass `-ForceRebuild` to skip reads and refresh eligible entries after successful packaging. `-NoCache` skips reads and writes entirely. The two switches are mutually exclusive.

Cached files can contain source video and audio. Share only the final patch pair or ZIP. The CLI commands below run from the project directory. Clear acts immediately. The stage may be `FFmpeg`, `BK2` or `All`.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\cache-control.ps1 -Action Stats
powershell -NoProfile -ExecutionPolicy Bypass -File tools\cache-control.ps1 -Action SetLimit -LimitGiB 10
powershell -NoProfile -ExecutionPolicy Bypass -File tools\cache-control.ps1 -Action Clear -Stage FFmpeg
```

## Output

`output\<name>\9ba626afa44a3aa3.patch_0` + `.patch_0.stream`

For manual installation, exit the game and copy both files into `Helldivers 2\data\`. Keep patch numbers consecutive from 0 and avoid overwriting existing files. Back up manual patches before using a mod manager. Its checked entries may differ from the files currently deployed, and redeployment may remove manual patches.

### Check deployment

Click **Deployment** to compare the intro mods checked in HD2MM with the patch pairs on disk. To compare a specific build, add `-Patch` on the command line. Substitute your game and output paths.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\check-deployment.ps1 -GameDir "D:\Steam\steamapps\common\Helldivers 2" -Patch "output\Example\9ba626afa44a3aa3.patch_0"
```

For custom HD2MM storage, point `-ManagerData` at the folder containing `enabled.json` and `Mods`. Use `-Json` for structured results. This read-only check never installs, renumbers or removes files. If it finds multiple intro providers, missing files or an unknown source, inspect and back up the files first. A file match alone cannot establish which mod the game loaded.

The report covers only package `9ba626afa44a3aa3` and looks in each mod's root or its direct `data` subfolder. Text-only patches need no stream. An unknown status means part of the check was inconclusive. Use `-ManagerDir` to read custom settings from an HD2MM program directory. The subtitle generator also checks other installed packages for overlapping text tables.

### Check a finished mod

Adjust the sample paths below. Pass the patch itself to `-Patch`. The script reads the matching `.stream` next to it.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\test-built-mod.ps1 -Patch "output\Example\9ba626afa44a3aa3.patch_0" -BinkDll "D:\Steam\steamapps\common\Helldivers 2\bin\bink2w64.dll"
```

The script checks media offsets, sizes, headers and intro flags. With the game's `-BinkDll` it extracts the packaged intro and decodes every frame. The extended format requires `-BinkDll`. Only the legacy format allows structural checks alone when you omit it. Neither mode installs the mod. For a playback test, let the intro finish and check the picture, sound and transition to the title screen.

### Optional recruitment subtitle patch (experimental)

If the original dialogue overlaps burned-in captions, open **Deployment → Experimental subtitle patch**, select the game folder and choose the game's **subtitle language**. The tool creates a standalone `9ba626afa44a3aa3.patch_1` in a new folder under `output`. It needs no `.stream`. Normal video builds preserve the original subtitles and global settings.

```powershell
python -B tools\intro-subtitles.py --game-dir "D:\Steam\steamapps\common\Helldivers 2" --language en-US --out-dir "output\intro-subtitles-en"
```

- Run `python -B tools\intro-subtitles.py --diagnose --game-dir "D:\Steam\steamapps\common\Helldivers 2" --language en-US` for a read-only check. If the index, language table or target cue changed, set the old subtitle patch aside until compatibility is verified.
- Generate one table at a time. Choose the matching language and region from the [subtitle table list](#subtitle-locales). Regenerate the patch if you change the subtitle language. Use `--check-only` in place of `--out-dir` and its path to test compatibility. Generation needs a new output directory.
- The tool checks fingerprints for the local package index, language table and target row, then clears only the recruitment timeline. All 15 recruitment subtitle tables from Steam build 27243501 are supported. Remove stale patches if a game update changes the fingerprints. Keep the generated language table local.
- Exit the game first. Only place this file next to the video pair if the pair occupies slot 0 and slot 1 is free. Move the subtitle file out to restore the original captions. Avoid overwrites and gaps in numbering.
- The game loads a whole language table at a time. Even changes to other rows in the same table can conflict. Do not combine these patches with another mod replacing the same table.

## Notes

- Video is encoded with `bink2c /V6344` and checked against the expected header for the encoder build. Non-ASCII paths are handled.
- For sources below 720p, FFmpeg fits and pads the image to 1280×720. Above 2560×1440 it fits and pads to 2560×1440. Only rates above 60 fps are capped. Lower fractional rates are preserved. The script tries NVENC when transcoding and retries with libx264 on failure.
  - For reference: the vanilla intro is `1280x720@30` and the vanilla notice is `3840x2160@30`. The notice is copied directly and is exempt from the transcode limits.
  - Why the cap: `bink2c` encode time scales with pixels x frames, and it is **CPU-only** (RAD documents the compressor as massively multi-threaded with no GPU path). A 4K/120fps source pushes encoding past 30 minutes.
- FFmpeg reads the default source track as 48 kHz stereo 16-bit PCM and duplicates mono into both channels. Wwise converts this to WEM. Supply -Wem if the source lacks audio.
- The bundled Wwise project (`wwise-project\intro-convert`) is portable (zero absolute paths) - works on any machine with Wwise installed.
- `config.json` remembers Wwise paths found in non-default locations.

## Flags check failed (`flags=0x...`)

The tool checks the `KB2n` signature and the entire flags value in the `.bk2` header. `EXTENDED` requires `0x08040012`. All other builds, including unknown ones, require `0x40012`. A mismatch blocks packaging and moves unfinished output to `output\failed\`.

The same setting can produce different flags across builds. The table lists measured combinations. RAD has not published a bit map.

| flags (measured) | comes from | result |
|---|---|---|
| `0x40012` | `/V6344` | ✅ legacy format (also required for unknown builds) |
| `0x40010` | no `/V`, `/V200`, `/V2248` | ❌ crashes in game (e.g. encoded by hand in the RAD GUI, or `/V6344` did not apply) |
| `0x40011` / `0x40013` | `/V4296` / `/V8392` (other slice settings) | ❌ refused |
| `0x40014` / `0x40016` | `/V270` (RAD calls it HDR) family | ❌ refused |
| `0x00000010` and friends without `0x40000` | `/V201` (BA1.1, container becomes `KB2j`) | ❌ refused |
| **`0x08040012`** (also written as `0x8040012`) | Measured with `/V6344` on 2026.11 and 2026.12 | `EXTENDED` only, with the original extended header and full decoding by the game DLL |

A flags mismatch after a full encode produces **`log\flags-mismatch-<timestamp>.txt`** containing: the encoder path + file version + full SHA256, the container magic, source resolution/fps, and a `decoded` vs `expected` flag breakdown.

What to do:

1. **Check the preflight result and encoder path first.** An early failure may leave no full encode report. The dependency check looks up past results by the full version and SHA-256 of `radvideo64.exe`. A different hash is unknown even with the same version. Validation of the actual output takes precedence.
2. **If you see `EXTENDED`, check the game path.** Set it with `-GameDir` if needed. To switch back to a legitimate copy of 2025.05 or 2026.06, confirm the encoder path and use `-ForceRebuild` to repeat preflight.
3. Re-encode with the tool. Avoid editing the header or dropping a manually encoded file in `output\`. Changing flags cannot repair the bitstream, and clearing bit 27 has not been tested for safety.

## Troubleshooting / reporting bugs

Click **Export diagnostics** to save a local `output\diagnostics\hd2-diagnostics-*.json` file. For subtitle issues, select the matching language on the subtitle page before exporting. The report uses fixed fields for detection results, package versions, free space, cache, deployment and subtitle status. Package versions refer to automatic downloads. The tool never uploads this report.

Review the report before sharing it and include steps to reproduce the problem. Keep full logs, personal paths, media and game files private. For an unknown result you can include a redacted excerpt of the error.

## AI assistance

Maintained by XccQ114. OpenAI Codex, including GPT-6.3 Astra, assisted with development, testing and independent review. GPT-6.2 Sol contributed to earlier versions. DeepSeek Harness (DeepSeek-V4.1-Flash with Max reasoning effort) assisted with batch checks and regression analysis for earlier versions.

## License

Licensed under **CC BY-NC 4.0** (Attribution-NonCommercial) by **XccQ114**. It is a derivative of the author's own [HD2-Mod Dev Kit](https://github.com/XccQ114/hd2-mod-dev-kit) - **any redistribution (including modified versions) must preserve the attribution.**

⚠️ **This repository ships no game video data.** The vanilla notice video is rebuilt by `build-mod.ps1` from your own installation (see "Requirements" above). The only game-derived file kept here is `assets\9ba626afa44a3aa3.patch_0` - a 1.1 MB patch template with the first SoundBank’s `DATA` section zeroed out. The template retains metadata from both banks and resource paths. It remains the property of **Arrowhead Game Studios / Sony Interactive Entertainment**, is **not** covered by the CC license, and is for personal use on a machine where you own the game only.

Full licence text: [LICENSE](LICENSE) (the official CC BY-NC 4.0 legal code). Project attribution, the bundled game-data notice, the third-party component list and the disclaimer: [NOTICE.md](NOTICE.md).

## Docs

- [How it works (English)](docs/HOW-IT-WORKS.md)
- [全流程详解（中文）](docs/HOW-IT-WORKS-cn.md)
