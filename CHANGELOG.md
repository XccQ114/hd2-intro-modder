# Changelog

Only user-visible changes are listed.

## v1.4.2

### 中文

- 下载 RAD 前提示保留可用版本。2025.05 和 2026.06 沿用旧格式。新增对实测的 2026.11 和 2026.12 构建的支持。两版均通过全帧解码和封装回读，开场在 Steam Build 27243501 中正常播放至标题页。
- 只有完整版本和 SHA-256 同时匹配上述两份新构建之一才显示「扩展格式」（`EXTENDED`）。使用 `-Wem` 仍需本机游戏 DLL，成品回检必须传入 `-BinkDll`。未知构建须经预检且只接受旧格式。
- 修复手动检查依赖失败后可能显示不完整结果或卡在检查中的问题。
- 修复依赖下载结束时，程序可能尝试更新已关闭的窗口并引发异常的问题。
- 本版与早期版本的 AI 协作记录见 [NOTICE.md](NOTICE.md)。

### English

- Added a reminder to keep a working RAD installation before downloading. 2025.05 and 2026.06 retain the legacy format. The tested 2026.11 and 2026.12 encoders are now supported. Both passed full decoding and package readback, and both intros played through to the title screen on Steam build 27243501.
- The dependency check shows `EXTENDED` only when the full version and SHA-256 match one of those two newer builds. This format requires the local game DLL even with `-Wem` and requires `-BinkDll` for package verification. Unknown builds require preflight and must use the legacy format.
- Fixed manual dependency checks that could show partial results or get stuck after a failure.
- Fixed an exception that could occur when a dependency download finished after its window had closed.
- See [NOTICE.md](NOTICE.md) for AI assistance on this and earlier versions.

## v1.4.1

### 中文

- 固定 Python 和 FFmpeg 下载版本及来源，解压前校验 SHA-256。再次确认下载时可恢复中断的目录替换。
- RAD 首次编码前先用三帧样片检查兼容性。构建时分阶段检查工作盘、输出盘和临时盘余量。
- 征兵字幕补丁增加只读兼容性诊断，区分索引、语言表、目标行变化及补丁冲突。GUI 可导出本地脱敏报告。
- 修复多盘环境下载目录漂移和并发构建保存配置失败的问题。

### English

- Pin Python and FFmpeg downloads and check SHA-256 before extraction. Retrying a download can recover an interrupted directory replacement.
- Check RAD compatibility on three synthetic frames before encoding. Check space on work, output and temporary drives during the build.
- Diagnose subtitle index, language table, cue changes and conflicts without writing a patch. Export a local, redacted report from the GUI.
- Keep the confirmed download location across free space changes and protect preferences during concurrent builds.

## v1.4.0 — 2026-12-26

### 中文

- 重复构建可复用 FFmpeg 预处理和 BK2 编码结果。GUI 可查看命中情况、清理缓存或设置容量上限。用 `-ForceRebuild` 刷新，或用 `-NoCache` 完全跳过缓存。
- 修复单声道时长错误，统一音轨选择，保留分数帧率和画面比例。流式封装减少内存占用，并发构建和已有 ZIP 受到保护。
- 通过只读部署检查对照 HD2MM 勾选状态与游戏目录中的开场补丁。新增成品回检脚本，可选逐帧解码。
- 新增实验性征兵字幕补丁，覆盖 15 张语言表。每次只选一种语言，原版字幕设置保持不变。
- 改善高 DPI 和小屏布局。构建和依赖检查均查找 Python 3.8 及以上的 3.x 版本。修复同时选择 Python 与 FFmpeg 时的下载问题，增加依赖完整性检查和失败回滚。
- 参与本版的 AI 工具和模型列于 [NOTICE.md](NOTICE.md)。

### English

- The Windows GUI scales with the system DPI and scrolls when the available
  desktop area is small.
- Both the builder and the dependency checker look for Python 3.8 or later
  in the Python 3 series, skipping incompatible candidates.
- Selecting both Python and FFmpeg in the GUI now processes both selections.
  The installer returns a failure status if any requested download fails.
- The dependency installer checks for missing or empty files before replacing
  bundled Python or FFmpeg. It keeps a backup of the old directory and attempts
  to restore it if the switch fails.

- Optionally generate a standalone recruitment subtitle patch from compatible
  local game files. Choose any of the 15 subtitle tables in the GUI or CLI,
  including separate regional variants of English, Spanish and Portuguese.
  The experimental tool preserves global subtitle settings and checks for
  conflicts with installed patches that replace the same table.

- Check which intro mods are enabled in HD2MM and which patch pairs are
  present in the game. The read-only deployment check flags potential
  conflicts without installing or removing anything.

- Check an existing patch pair directly with `tests\test-built-mod.ps1`.
  Supply `-BinkDll` for a full decode of the packaged intro.

- Repeated builds reuse FFmpeg intermediates and verified BK2 video. The GUI
  shows both cache results, disk usage, cleanup controls, and an optional
  size limit. Use `-ForceRebuild` to refresh or `-NoCache` to bypass the cache.
- Select the same default audio track for adaptation and WEM conversion.
  Convert mono sources to stereo without halving the playback duration.
  Preserve fractional frame rates and pad scaled video to keep its aspect ratio.
- Recheck the container, flags, and full decoded frame count even on a cache
  hit. The GUI warns if a supplied WEM allows a build without the decoder.
  The standalone packager also checks the new intro header before publication.
- Stream large files through a verified staging area. Concurrent default builds
  use separate output directories. Existing ZIPs are preserved. When specifying
  `-Out` and `-Zip`, choose a different path if the ZIP already exists.
- Rebuild the vanilla notice privately and keep unrelated asset files intact.
  Explicit `-GameDir` selects that installation for the current build.

- See [NOTICE.md](NOTICE.md) for the AI tools and models used on this version.

## v1.3.4 — 2026-12-19

Red-team pass over the v1.3.3 release (code, artefacts, issue template):

- `tools\deps.ps1` now uses the same Wwise lookup as `build-mod.ps1` (saved config path,
  `Program Files (x86)`, Desktop/Start-menu shortcuts, every drive's `Audiokinetic`). The GUI
  dependency panel no longer reports `[MISS] WwiseConsole.exe` for an install outside
  `C:\Audiokinetic` while the build script finds it.
- Issue template: the log field dropped `render: text` (GitHub disables file drop in that mode,
  but the description told people to drag the file in); RAD Video Tools version is optional
  now (a `[MISS]` report from the dependency scan has no version to fill in); the privacy note
  lists machine name / Windows version / command line as well; the stage labels mirror the log
  text; a **Question** template was added so disabling blank issues no longer locks out
  questions.
- `Get-WavInfo`: clamp a streaming `0xFFFFFFFF` data size to the real remainder of the file,
  use `byteRate` for the duration (ADPCM/float/8-bit), keep scanning when `data` precedes
  `fmt `, sample 8 windows instead of 2 (a quiet intro no longer looks like a silent track),
  treat `0x80` as silence for 8-bit PCM, and use 64-bit arithmetic for the sample window.
- Docs: the Wwise lookup order is updated in `HOW-IT-WORKS` (cn/en); the README no longer
  claims every shortcut resolves.

## v1.3.3 — 2026-12-19

- **Wwise installed outside `C:\Audiokinetic` is now found.** A user report: Wwise was installed
  somewhere else, the dependency scan said `[MISS] WwiseConsole.exe`, yet the desktop shortcut
  still opened it. `Find-WwiseConsole` now also resolves the target of `.lnk` files on the
  Desktop / Start menu, scans every drive's `Audiokinetic` folder, and checks
  `C:\Program Files (x86)\Audiokinetic`. The `[MISS]` message now says what to do: pass
  `-Wwise <path to WwiseConsole.exe>` or copy the folder into the project's `Wwise\`.
- **Silent audio no longer ships unnoticed.** The audio stage only checked "the wav exists and is
  not empty", so a full-length all-zero track produced a mod that installs fine and plays with no
  sound. The new `Get-WavInfo` parses the RIFF header (rate / channels / bits / duration) and
  samples the data; a silent track, an unreadable header, or a track shorter than half the video
  now prints a `[WARN]` (the silent-track case also says how to fix it). (Reported: "video replaced but there is no sound at all".)
- The audio-stage log now prints the track it extracted:
  `[i] track: 48000 Hz, 2 ch, 16-bit, 87s`.

## v1.3.2 — 2026-11-26

**Root cause of `flags=0x8040012` found: it is the encoder build.** Reproduced locally on the same
clip - RAD Video Tools **2026.11** writes `0x08040012` with
`/V6344`, while **2025.05** and **2026.06** both write the accepted `0x00040012`. Switching `/V`
switches does not help on 2026.11 (`/V200` also gives `0x08040012`; `/V2248` → `0x05040010`,
`/V8392` → `0x0E040013`, `/V270` → `0x0A040016`).

- v1.3.2 introduced a version-based warning during dependency checks. v1.4.2 uses measured file hashes instead.
- The mismatch report gained an `advice:` line with the same text, lists 2026.11 as "WRITES
  0x08040012 - do not use", and decodes bit 27 as "RAD Video Tools 2026.11 writes it".
- Both README sections documented the 2026.11 failure and the 2025.05 and 2026.06 results.
- `docs/HOW-IT-WORKS` (cn/en): the measured three-build table replaces the "still unexplained" note.
- v1.3.2 rejected `0x08040012` as a precaution. See v1.4.2 for the subsequent in-game tests and supported builds.

## v1.3.1 — 2026-11-26

Fixes found by a red-team pass over the v1.3.0 release. No behaviour change on the happy path:
the mod is still refused unless the encoded video carries `flags=0x40012`.

- **The flags report no longer mislabels the source file.** When the resolution guards
  re-encode the input (`<720p` → 1280x720, `>1440p` → 2560x1440, `>60fps` → 60fps), the report
  used to print the intermediate file as `source:` while quoting the *original* resolution next
  to it. It now prints the path you actually passed, the measured resolution/fps, and adds
  `encodedFrom:` when an intermediate re-encode was used.
- **The report no longer decodes bit meanings as if they were proven.** RAD publishes no flags
  bit map; the `/V` → flags numbers were byte-measured, the meanings are inference. The report
  and the docs now say so, bit 4 is reported as set/clear without an explanation, and a
  non-`KB2n` container is reported as "flags bit meanings do not apply" instead of decoding a
  Bink 1 / `KB2m` header with KB2n rules.
- **A stale `video.bk2` can no longer be reused.** The encoder now deletes a left-over output
  file before encoding; previously `encode.ps1` waited for "file exists and stopped growing",
  so an old `.bk2` could be accepted as this run's output and pass the flags check.
- **`[OK] encoder:` is printed after the input check** (a wrong input path no longer shows an
  `[OK]` line before the error).
- Report polish: `quarantine:` line naming where the half-built output went, container magic,
  invariant-culture fps (`59.94`, not `59,94`), one `0x00040010` spelling everywhere, and
  `log\flags-mismatch-*.txt` now rotates (20 kept) instead of accumulating forever.
- Docs: corrected the resolution/fps cap wording (only sources *taller than 1440p* are scaled;
  a >60fps source keeps its resolution), and removed the claim that the encoder version lands in
  `log\build-mod-*.log` (it is printed to the console/GUI panel and, for a flags mismatch,
  written into the report file).

## v1.3.0 — 2026-11-26

- A flags mismatch is now **diagnosable**, not just refused: the tool prints the encoder path +
  file version + SHA256 prefix, the container magic and a bit breakdown, and writes
  `log\flags-mismatch-<timestamp>.txt` for the user to send back.
- Measured `/V` → flags mapping documented (`2248/4296/6344/8392` → `0x40010/…11/…12/…13`).
- `hd2-intro-modder.exe` rebuilt from the unchanged GUI source.

## v1.2.0 — 2026-10-15

- Wwise 2026 support: the project is chosen by the installed Wwise major version, and
  `migrate` runs against a **copy** in the output folder (the in-place upgrade is irreversible).
- Audit fixes: `analyze-bink.ps1` uses `-LiteralPath`, only the encoder processes this run
  started are killed, non-ASCII temp dir falls back to the system drive, GUI probe before
  rebuilding the EXE, reachability colour fix, `--ssl-no-revoke` for probes.

## v1.1.0 — 2026-10-14

- The tool refuses to hand over an unusable mod: a failed rescale, `flags != 0x40012` or a failed
  full-frame decode all stop the build and move the half-built output into `output\failed\`.
- ffmpeg/ffprobe promoted from optional to **required** (without ffprobe the source resolution
  cannot be checked, so a blurry/corrupt in-game result cannot be ruled out).
- Dependency panel + `tools\deps.ps1` can fetch ffmpeg and a portable Python after confirmation.

## v1.0.0 — 2026-08-28

- First release: MP4 → `9ba626afa44a3aa3.patch_0` + `.patch_0.stream`, verified in game.
