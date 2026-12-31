# HD2 intro modder — 全流程详解（中文）

> 本文说明 `hd2-intro-modder` 如何把一段 MP4 打包成《绝地潜兵 2》开场动画替换 mod：数据流、主流程、依赖检测、打包封装，以及必须遵守的约束。

## 一、总体架构（数据流）

```
你的视频.mp4
   │
   ├─[1] 视频编码  radvideo64.exe bink2c /V6344  ──▶  video.bk2（KB2n）
   │
   ├─[2] 音频      FFmpeg ──▶ audio.wav ──▶ WwiseConsole ──▶ audio.wem
   │
   ├─[3] 验证      binktest.exe 逐帧检查 video.bk2
   └─[4] 封装      make-final-patch2.py ──▶ 9ba626afa44a3aa3.patch_0 + .patch_0.stream
                                              （= 可直接装进游戏 data\ 的 mod）
```

`assets\` 下有两件固定素材：基底容器 `9ba626afa44a3aa3.patch_0`（随包分发，第一个 SoundBank 的 `DATA` 区已清零，保留两个 SoundBank 的元数据）与原版告示 `83cc35d311ee2648.stream`（**游戏数据，不随包**，首次运行时从你的游戏重建）。

## 二、主流程（build-mod.ps1）

脚本读取源媒体信息，校验 Bink 文件头和 WAV 信息，调用各阶段工具并检查返回值。

| 阶段 | 触发 / 位置 | 动作 |
|---|---|---|
| 0. 取输入 | `param` 段的 `$Video` 为空时 | 弹 `OpenFileDialog` 选 mp4；取消则退出 |
| 1. 定位 | `$Root = $PSScriptRoot` | 所有路径 `Join-Path` 相对定位（**位置无关**，包可以搬到任何地方） |
| 2. 重建+扫描 | 先 `[0]` 再 `[1]`–`[5]` | `[0]` 在告示视频缺失时从玩家游戏里重建；随后检测内置资产 / radvideo64 / Python / 音频 / bink2w64.dll，逐项打印 `[OK]` `[MISS]` `[SKIP]` |
| 3. 硬阻断 | `$fatal` 非空时 | 列出缺失清单 → `Stop-Script 1`（暂停后退出） |
| 4. 编码 | [1/4] | 检查缓存，未命中时由 encode.ps1 生成 BK2。主脚本直接读取容器、帧数和 flags |
| 5. 音频 | `[2/4]` | 提音轨 → wav → wem（或直接用 `-Wem` 传入的现成 wem） |
| 6. 验证 | [3/4] | binktest.exe 实际完成的帧数和总帧数均须与头部一致，且退出码必须为 0 |
| 7. 封装 | [4/4] | make-final-patch2.py 写入并检查成品，按需压缩这两个文件 |

> **本文不写死行号** —— 脚本每改一次行号就会漂移，写行号只会误导后来的人。要定位代码请用上表的**阶段标记**（与脚本运行时打印的 `[1/4]`…`[4/4]` 一一对应），或直接搜函数名。

每个任务独占 output\work-<ID> 和解码临时目录。Stop-Script 只清理本次工作文件。失败隔离也只作用于工作目录。

### 两级视频缓存

- 只有需要滤镜时才查 FFmpeg 缓存。键包括源文件 SHA256、FFmpeg 和 ffprobe 的路径、版本、完整哈希，以及实际转码选项。预处理和独立音频提取都选择默认音轨，优先级相同则取流索引最小者。无音轨且提供 `-Wem` 时只映射视频。
- NVENC 键还包含显卡和驱动信息。无法取得这些信息时跳过该级 GPU 缓存。NVENC 失败后再查 libx264 条目。
- BK2 键使用实际送入 RAD 的文件 SHA256、编码器路径、版本、完整哈希和 `bink2c /V6344`。即使预处理重跑，只要产物字节相同就可以复用 BK2。
- `tools\scripts\cache.ps1` 在封装及可选压缩成功后将元数据和视频流写进同一临时文件，再原子发布到 `output\.hd2-cache-v1\`。命中时将视频复制进本次工作目录并核对长度、SHA256。无效条目触发对应阶段重建。缓存写入错误会记录警告。
- BK2 只在通过 `KB2n`、与构建匹配的 flags 和全帧解码后入库，记录帧数及当次验证程序和 DLL 的哈希。复用时重新检查文件头并用当前工具解码。失败则拒绝打包，只淘汰本次读到的条目，保留其他构建并发发布的新版本。缺少 DLL 时禁用 BK2 缓存，扩展格式还会停止构建。
- `-ForceRebuild` 跳过读取并在构建成功后刷新两级可用缓存。`-NoCache` 禁用本次读写和容量清理。两者互斥。GUI 强制重编选项在成功启动构建进程后自动取消。
- `HD2_CACHE|L1|HIT` 等事件供界面显示。L1 为 FFmpeg，L2 为 BK2。`HIT`、`MISS`、`SKIP`、`FORCE`、`OFF`、`REJECT` 分别表示命中、未命中、无需预处理、强制重编、关闭、验证后拒绝复用。界面等到子进程输出读完再更新最终状态。

### 缓存容量与清理

`tools\cache-control.ps1` 只管理 `output\.hd2-cache-v1\` 第一层的有效正式记录。统计为文件逻辑长度，包含元数据头。临时文件、子目录、陌生文件及不符合格式的条目不计入受管容量。占用中、损坏或不安全的条目可能被跳过。脚本不会遍历子目录进行清理。

`Stats` 查询，`Clear -Stage FFmpeg|BK2|All` 按范围清理，`SetLimit -LimitGiB N` 保存总上限并立即整理，`Trim` 重新应用已有上限。上限存放在缓存目录的 `limit-gib.txt`，整数 0–1024，默认 0 不限。按写入时间从旧到新清理，读取不改变淘汰顺序。两级共用额度，超大单项也可能被移除，临时构建空间另计。命令行输出以竖线分隔，依次为 `HD2_CACHE_STATS`、FFmpeg 数量与字节、BK2 数量与字节、上限 GiB、删除数量与字节、跳过数量。

## 三、依赖检测

### 校验和恢复

`tools/scripts/deps-root.ps1` 统一解析构建与下载目录。项目在系统盘时，先查可恢复的安装记录和现有完整依赖，再考虑可用空间。GUI 将确认过的目录传给下载脚本。检查操作只读，主动下载才执行恢复。

`tools/dependencies.json` 记录版本、下载地址、SHA-256 和摘要出处。下载器限制 HTTPS，在同一文件句柄上先核对摘要再解压。升级时需同时复核上游摘要、包内文件布局和测试。这个检查建立在本机清单可信的前提上，不能验证已经安装的程序。

更新目录时先写入并刷新仅含依赖类型和随机标识的事务记录，再将现用目录改名备份，最后移入已验证的新目录。重试时若现用目录缺失，尝试恢复记录指向的同级备份。记录无效或缺少必需的备份时停止。不会猜测备份名称，也不会自动删除以前的备份。

`rad-preflight.ps1` 使用三帧 720p 合成画面、实际编码路径和相同参数。确认 KB2n、与构建匹配的 flags 及 3/3 帧原生解码后才保存独立记录。预检记录包含工具和脚本指纹。最终成品仍执行原本的校验。直接输入若命中已验证的 BK2 缓存，无需启动编码器。

`disk-space.ps1` 按卷合并工作区、缓存、补丁和 ZIP 估值。音轨可能较短，PCM 大小只用于估计。封装前按实际输入长度与两个 16 字节对齐量重新计算。余量无法读取时提示用户手动检查。

字幕的 `--diagnose` 只输出状态码和语言代号。索引、语言表或目标行不匹配均阻止生成。诊断导出只序列化白名单字段，预检记录存在与当前工具通过预检是两个分别记录的状态。

> **关于原版告示视频（最先执行的一步）**：`assets\83cc35d311ee2648.stream`（10.6 MB）是**游戏数据，不随包分发**。首次运行时 `build-mod.ps1` 会打印 `[0] vanilla notice video (not bundled - rebuilding from your game)`，并调用 `tools\extract-vanilla.py` 从玩家自己的 `data\bundles.*.nxa` 把它重建出来：读 `bundles.nxa`（DSAR 小压缩包）里的包索引 → 定位该包落在哪个 `bundles.NN.nxa`、什么偏移 → 按 0x20 字节 chunk 头逐块读取并解压 → 拼接还原。结果与游戏原版**逐字节相同**。默认复用已有告示。显式传入 `-GameDir` 时，从该安装的包文件临时重建告示，保留默认告示原件。若没有包文件则在使用已有告示前给出警告。
>
> LZ4 解码是**内置的纯 Python 实现**（`_lz4_block_decompress`）：环境里恰好装了 `lz4` C 模块时会自动改用它加速，两者输出逐字节相同 —— 所以这一步**不需要 pip、不需要联网**。实测：纯 Python 解码 0.79 秒，C 模块 0.37 秒。

### 1. 内置资产
构建需要基底容器、告示视频、binktest.exe、make-final-patch2.py、media.ps1 和 encode.ps1。缺少告示时从本机游戏重建。

### 2. radvideo64.exe（外部，只检测不自动装）
`Find-Radvideo64` 按序找：PATH → 包根 → `RADVideo\` → `tools\` → `C:\Program Files\RADVideo\` 与 `C:\Program Files\RAD Video Tools\`（含 x86）。
> 注意：实际安装目录是 **`RADVideo`（无空格）**，只有老安装器才用 `RAD Video Tools`（有空格）—— 两个名字都扫。

### 3. Python（外部，检测运行时）
`Find-Python`：依次试 `python`、`py`，用 `--version` 验证；都不可用时扫常见绝对路径（`%LOCALAPPDATA%\Python\bin\python.exe`、`C:\Python*\python.exe` 等）。封装只用标准库，**不需要 lz4**。

### 4. WwiseConsole.exe（外部，只检测不自动装）
`Find-WwiseConsole` 按序找：`-Wwise` 参数 → `config.json` → 包内 `Wwise\` → `C:\Audiokinetic`、`C:\Program Files\Audiokinetic`、`C:\Program Files (x86)\Audiokinetic` → 桌面/开始菜单快捷方式指向的目录（同目录有 `WwiseConsole.exe` 才命中）→ 各盘根 `Audiokinetic`（递归找 `WwiseConsole.exe`）。Wwise Launcher 的快捷方式通常指向 Launcher 自己，同目录没有 Console，所以命中不了，靠各盘扫描或 `-Wwise`。`tools\deps.ps1` 的 `Find-WwiseConsolePath` 用同一套顺序（GUI 依赖面板）。

### 5. wproj 项目（已内置两套，按 Wwise 版本选用）
`Find-Wproj` 按序找：`-Wproj` 参数 → `config.json`（仅当它记录的工程**不高于**当前 Wwise 主版本时才沿用）→ **按 Wwise 主版本选内置工程**（≥2026 用 `wwise-project\intro-convert-2026\`，否则用 `wwise-project\intro-convert\`）→ 包根递归 `*.wproj` 兜底。

> **为什么是两套**：`migrate` 会把工程**就地**升级到当前 Wwise 的格式，且**不可回退**。实测：2026.1.3 把 schema 132 升到 139 后，2025.1.2 报 `Some files from the project have a schema version (139) more recent than the version supported by the application (132)` 并拒绝加载；而同版本调用是空操作。因此脚本把工程**先复制到输出目录**再 `migrate`，两套内置工程各自保持格式（132 / 139）。

### 6. bink2w64.dll（商业 DLL，**不随包分发**，从玩家游戏里取）
显式传入 `-GameDir`（游戏根目录或其 `bin\` 目录）时，本次只从该安装取 DLL，不改默认路径。未指定时按以下顺序查找解码器。

1. 放在 `tools\binktest\` 下的本地 DLL
2. `config.json` 里记住的上次结果
3. Steam 注册表 —— `HKCU\Software\Valve\Steam` 的 `SteamPath`，或 `HKLM\SOFTWARE\WOW6432Node\Valve\Steam` 的 `InstallPath` → 该库的 `steamapps\common\Helldivers 2`
4. `steamapps\libraryfolders.vdf` 里登记的全部库（游戏装在非默认盘时靠这条命中）
5. `%LOCALAPPDATA%\Helldivers2ModManager\settings.json` 的 `GameDirectory`
6. 所有固定磁盘上的常见路径（`SteamLibrary`、`Steam`、`Program Files (x86)\Steam` …）

打包前把 binktest.exe 和游戏提供的 bink2w64.dll 暂存于 %TEMP%\hd2_bink_<ID>\。只读游戏目录，不分发 DLL。

> 缺少 DLL 时，只有旧格式在提供 `-Wem` 且告示可用时可跳过逐帧校验，并禁用 BK2 缓存。`EXTENDED` 必须使用本机游戏 DLL。可用 tools/binktest/build-binktest.ps1 重新编译解码工具。

检测到的 Wwise / wproj / 游戏目录写回 `config.json`（`Save-Cfg`），下次更快。
> `config.json` 的读取是**容错**的：缺哪个键就补默认值。早期版本直接拿 `ConvertFrom-Json` 的结果当配置对象，一旦文件里少一个键，保存新路径时就会抛 "property cannot be found on this object" —— 已修。

## 四、打包封装（三层二进制操作）

### 第 1 层：视频编码（`tools\encode.ps1`）
- 定位 radvideo64 → 检测路径是否纯 ASCII（radvideo64 内部用 ANSI，中文路径会卡死）。
- 非 ASCII 复制到 `%TEMP%\hd2_encode_tmp\` 中转，编码后拷回（透明）。
- 唯一正确命令：`radvideo64.exe bink2c <in.mp4> <out.bk2> /V6344`。
- 编码输出须为 `KB2n`。预检、正式编码和缓存复用均按构建核对完整 flags。`EXTENDED` 必须为 `0x08040012`，其他构建（包括未知构建）必须为 `0x40012`。

#### flags 实测映射与（推断的）位含义

> 下表记录旧格式测试中同一素材逐次改变一个 `/V` 参数的结果。数值来自文件头，位含义依据实测和 RAD 文档推断。旧格式实机测试中，`0x40012` 可播放，`0x40010` 会崩溃。

同一段素材、只改一个 `/V` 参数各编一次，读 `.bk2` 头 `+0x24` 得到：

| `/V` 值 | flags（实测） | 含义（推断） |
|---|---|---|
| （不带 `/V`） | `0x40010` | 默认 slice 档 → **游戏内崩溃** |
| `2248`（200+2048） | `0x40010` | slice 参数 2048 |
| `4296`（200+4096） | `0x40011` | slice 参数 4096 |
| **`6344`（200+6144）** | **`0x40012`** | slice 参数 6144 ← **旧格式** |
| `8392`（200+8192） | `0x40013` | slice 参数 8192 |
| `270`（RAD 称 HDR） | `0x40014` | bit2 置位 |
| `270+6144` | `0x40016` | bit2 + slice 位 |
| `201`（BA1.1 而非 BA2） | `0x00000010`（无 `0x40000`） | bit18 清零；但该文件魔数是 `KB2j`，**不是** `KB2n` |

**为什么"含义"只能算推断**：
- bit0-1 随 RAD 的 slice 参数（2048/4096/6144/8192 → `00/01/10/11`）单调变化，但**字节里读不出 slice 数量本身**，所以"2/3/4/8 slices"只是把 RAD 文档的档位映射过来。
- bit18 与魔数 `KB2n` 在全部 36 个样本里 **100% 共变**（KB2n 全置位，KB2j/KB2m 全不置），所以"bit18 = Bink Audio 2"和"bit18 = KB2n 容器"在本语料里**无法分离**。
- bit2 只在 RAD 标称 HDR 的 `/V` 值上出现，同时那批文件的 `+0x2C` 特征码与 `+0x34` 布局也变了 —— 更像"另一套头档位"，"HDR"是沿用了 RAD 的措辞。
- bit4（`0x10`）在全部 `KB2*` 产物里都置位，但没有对应的 `/V` 开关，作用未知 —— 所以报告里只写"bit 4 置位/清零"，不做解释。它也是"两个不同 flags 可能解出同一段文字"的原因（例如 `0x40002` 与 `0x40012` 只有 bit4 之差）。

**RAD 编码器实测记录**

`tools\scripts\encoder.ps1` 统一依赖检查、构建及独立编码的查找顺序。v1.4.2 按 `radvideo64.exe` 的完整文件版本和 SHA-256 匹配工具内置的实测记录。表中只列控制台显示的前 12 位，便于核对。主脚本将路径和完整哈希传给 `encode.ps1`，子进程调用前再次核对。

| RAD 版本 | SHA-256 前缀 | `/V6344` 输出的 flags |
|---|---|---|
| 2025.05 | `00df5b03a4e5` | `0x00040012` ✅ |
| 2026.06 | `783c15fd5b35` | `0x00040012` ✅ |
| 2026.11 | `c14a2c016f7e` | `0x08040012` `EXTENDED`（实机通过） |
| 2026.12 | `4ff8d776859e` | `0x08040012` `EXTENDED`（实机通过） |

2026-12-31，四个 Windows x64 构建分别编码了两段合成视频（720p30、3 帧和 1080p24、48 帧）。旧规则在解码前就拒绝了 2026.11 和官网下载的 2026.12。后续离线测试保留原始文件头，本机游戏的 `bink2w64.dll`（2023.02）对四组样片均解码了 3/3 和 48/48 帧。八段视频封装回读后字节一致，再次解码通过。

两份新编码器另各自完成一条 22 秒、720p30 的带音轨开场。两份成品解压后均通过 660/660 帧解码，并在 Steam Build 27243501 中实际播放到标题页。测试中没有按键跳过，也未单独测量扬声器输出或音画同步。

只有上表两份新构建的完整版本和 SHA-256 同时匹配时才启用 `EXTENDED`。无音轨时，帧索引表的起点从 `0x30` 移至 `0x50`。实机样片含一条 BK2 内嵌音轨，额外 12 字节描述符使索引起点变为 `0x5c`。扩展格式仅支持零条或一条内嵌音轨，另行生成的 WEM 保持独立。封装时原样保留扩展区和 flags，不清除 bit 27。使用 `-Wem` 也须通过游戏 DLL 全帧解码。用 `tests/test-built-mod.ps1` 回检扩展格式成品时，必须传入 `-BinkDll`。同版本不同哈希按未知构建预检。切换编码器后可用 `-ForceRebuild` 重新预检。

脚本固定使用 `/V6344`。只看 flags 无法确定编码参数。2026.11 实测 `/V200` 也得到 `0x08040012`，而 `/V2248`、`/V8392`、`/V270` 分别得到 `0x05040010`、`0x0E040013`、`0x0A040016`。

### 第 2 层　音频（FFmpeg + WwiseConsole）
```
源文件默认音轨 ──FFmpeg──▶ audio.wav（48 kHz、双声道、16 位 PCM）
audio.wav ──WwiseConsole convert-external-source──▶ audio.wem（Vorbis）
```
- 脚本动态生成 `wsources.xml`（在音频阶段由 `build-mod.ps1` 写出），指定 `Conversion="Vorbis Quality High"`。
- 先 `migrate` 再 `convert-external-source`，产物 `Windows\audio.wem`。
- 单声道复制到左右声道。可传 -Wem 跳过音频转换。使用立体声 WAV 头解释单声道数据会导致时长减半。

### 第 3 层：容器封装（`src\make-final-patch2.py`，核心）

**输入**（4 个文件）：`--wem`（音频）、`--v2`（新视频 bk2）、`--v1`（原版告示）、`--base`（基底容器）。

**输入检查**　WEM 需包含 RIFF 标记，视频的前四字节应为 KB2n。

**stream 拼装**：
```
stream = wem + pad16 + v1(告示) + pad16 + v2(新视频)
```
（`pad16` = 16 字节对齐，偏移必须是 16 的倍数。）

**更新基底容器 10 个字段**：

| 偏移 | 字段 | 含义 |
|---|---|---|
| `0x0104` | WAV 长度 | stream 开头音频段大小 |
| `0x0308` | WAV 长度副本 | 冗余副本 |
| `0x0130/0x0180/0x01D0/0x0220/0x0270` | 视频1偏移引用 ×5 | 告示在 stream 里的位置 |
| `0x0294` | 视频1 size | 告示大小 |
| `0x02C0` | 视频2偏移 | 新视频位置 |
| `0x02E4` | 视频2 size | 新视频大小 |

按 1 MiB 分块写入暂存文件，定位检查长度、魔数及补丁字段，验证通过后再替换成品。若进程被强制终止，检查隐藏的 .packaging 目录，确认旧文件是否需要恢复。

## 五、关键铁律

1. **使用 `bink2c /V6344` 编码**，保留原始文件头。手改 flags 无法修复位流。
2. **音频走 Wwise Vorbis wem**，不是 BINK 音轨——游戏用 Wwise 引擎播 stream 开头 wem。
3. **patch 编号 0..N 连续无空洞**——有空洞游戏不读该 mod（`--num` 默认 0）。
4. 低于 720p 或超过 2560×1440 的画面等比缩放并补边，帧率只在超过 60 fps 时限制。
5. **中文/非 ASCII 路径**会卡死 radvideo64 → `encode.ps1` 强制 ASCII 中转。
6. **不自动装商业依赖**——radvideo64 与 Wwise 只「检测 + 引导」，ffmpeg 与 Python 免安装版可在用户确认后代下载。
