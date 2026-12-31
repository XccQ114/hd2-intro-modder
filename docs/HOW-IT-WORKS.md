# HD2 intro modder — How it works

> How `hd2-intro-modder` turns an MP4 into a Helldivers 2 intro-replacement mod: data flow, main pipeline, dependency detection, packaging, and the rules that must not be broken.

## 1. Overall architecture (data flow)

```
your-video.mp4
   │
   ├─[1] encode   radvideo64.exe bink2c /V6344  ──▶  video.bk2 (KB2n)
   │
   ├─[2] audio    FFmpeg ──▶ audio.wav ──▶ WwiseConsole ──▶ audio.wem
   │
   ├─[3] verify   binktest.exe checks all video frames
   └─[4] package  make-final-patch2.py ──▶ 9ba626afa44a3aa3.patch_0 + .patch_0.stream
                                            (= installable mod for game data\)
```

One asset is bundled in `assets\`: the base container `9ba626afa44a3aa3.patch_0` (seven entries, with the first SoundBank’s `DATA` section zeroed and metadata from both SoundBanks retained).

The vanilla notice video `83cc35d311ee2648.stream` is **not** bundled - it is game data. `build-mod.ps1` rebuilds it from the player's own `data\bundles.*.nxa` on the first run (see §3.0).

## 2. Main pipeline (build-mod.ps1)

The script probes source media, reads BK2 and WAV headers, and checks the result of each tool.

| Stage | Trigger / where | Action |
|---|---|---|
| 0. input | `$Video` empty in the `param` block | pop an `OpenFileDialog`; exit if cancelled |
| 1. locate | `$Root = $PSScriptRoot` | every path is `Join-Path`-relative (location-independent - the folder can be moved anywhere) |
| 2. rebuild + scan | `[0]`, then `[1]`-`[5]` | `[0]` rebuilds the notice video from the player's game when it is absent; then built-in assets / radvideo64 / Python / audio / bink2w64.dll are checked, printing `[OK]` `[MISS]` `[SKIP]` per item |
| 3. block | when `$fatal` is non-empty | list what is missing → `Stop-Script 1` |
| 4. encode | [1/4] | Check the cache, run encode.ps1 on a miss and read the BK2 signature, frame count and flags directly |
| 5. audio | `[2/4]` | extract track → wav → wem (or use a `-Wem` file directly) |
| 6. verify | [3/4] | Require exit code 0 and a matching decoded frame count and total |
| 7. package | [4/4] | Write and verify both outputs, then optionally zip the pair |

> **This document deliberately quotes no line numbers** - the script is edited often and stale line numbers mislead more than they help. To find code, use the **stage markers** above (they match the `[1/4]`…`[4/4]` the script prints at runtime) or search for the function name.

Each job gets its own output\work-<ID> and decoder directory. Cleanup and quarantine apply only to that job.

### Two video cache levels

- Only filtered sources use the FFmpeg cache. The key includes the source SHA256, paths, versions and full hashes of FFmpeg and ffprobe, and the actual conversion options. Preprocessing and audio extraction both prefer the default audio track, breaking ties by lowest stream index. Silent inputs with `-Wem` map video alone.
- NVENC entries also include graphics adapter and driver information. If this information is unavailable, GPU caching is skipped. An NVENC failure leads to a separate libx264 lookup.
- The BK2 key uses the SHA256 of the actual RAD input, the encoder path, version and full hash, and `bink2c /V6344`. Identical intermediate bytes permit reuse even after a new conversion.
- After packaging and optional compression succeed, `tools\scripts\cache.ps1` streams metadata and media into a single temporary file for atomic publication under `output\.hd2-cache-v1\`. Reads copy into the current work directory and check length and SHA256. Invalid entries trigger a rebuild of that stage. Cache write failures produce a warning.
- BK2 publication requires `KB2n`, the flags expected for the encoder build and full decoding. The record includes the frame count and hashes of the verifier and DLL. Every hit repeats the header checks and full decoding with the current tools. Failure blocks packaging and evicts only the entry that was read, preserving any concurrent replacement. A missing DLL disables BK2 caching and stops extended builds.
- `-ForceRebuild` bypasses both reads and refreshes eligible entries after successful packaging. `-NoCache` disables reads, writes and quota checks for the current run. The switches are mutually exclusive. The GUI resets the force option when the build process starts.
- GUI events use `HD2_CACHE|L1|HIT` with L1 for FFmpeg and L2 for BK2. States include `HIT`, `MISS`, `SKIP`, `FORCE`, `OFF` and `REJECT`. A rejection supersedes the earlier hit. The GUI drains redirected output before reporting the final build result.

### Cache size and cleanup

`tools\cache-control.ps1` manages recognized entries directly under `output\.hd2-cache-v1\`. Sizes are logical file lengths including metadata. Staging files, subdirectories, unrelated files and invalid records are excluded. Busy, corrupt or unsafe entries can be skipped. Cleanup never descends into subdirectories.

`Stats` reads usage. `Clear -Stage FFmpeg|BK2|All` selects the scope. `SetLimit -LimitGiB N` saves a shared limit and trims immediately. `Trim` reapplies it. The cache directory stores the integer limit in `limit-gib.txt`. The range is 0–1024 GiB and the default 0 is unlimited. Eviction removes the oldest writes first. Reads do not change that order. A single oversized entry can be evicted, and temporary workspace needs extra space. The pipe-delimited reply contains `HD2_CACHE_STATS`, FFmpeg count and bytes, BK2 count and bytes, limit in GiB, removed count and bytes, and skipped count.

## 3. Dependency detection

### Verification and recovery

Both the installer and the build use `tools/scripts/deps-root.ps1`. For a project on the system drive, recoverable transactions and complete installations take precedence over free space. The GUI passes the confirmed directory to the installer. Checks are read-only. Explicit downloads can recover interrupted replacements.

`tools/dependencies.json` records each version, URL, SHA-256 and digest source. Downloads require HTTPS. Verification and extraction share an open file handle. Review upstream digests, package layout and tests together when updating a pin. This assumes a trusted local manifest and covers downloaded archives only.

Before replacing a directory the installer flushes a journal containing the dependency type and a random identifier. It renames the current directory to a backup, then moves the verified payload into place. If the live directory is missing on retry, recovery uses the exact sibling backup referenced by that journal. Invalid journals and missing required backups stop recovery. Older backups remain untouched.

`rad-preflight.ps1` uses three synthetic 720p frames with the actual encoder and flags. Only KB2n, the flags expected for the encoder build and a native 3/3 decode qualify for a separate record keyed by tool and script fingerprints. Final validation still runs. A direct-input BK2 cache hit can bypass the encoder entirely.

`disk-space.ps1` combines estimates per volume for work, caches, patches and ZIPs. A short audio track can produce a smaller PCM file. Before packaging, measured lengths and both 16-byte alignments determine the actual pair size. Inaccessible volumes require a manual check.

Subtitle `--diagnose` prints a status code and locale. A changed index, table or target cue blocks generation. Local reports serialize only allowlisted fields. The presence of a probe record and the last probe result are separate facts.

### 3.0 Vanilla notice video (checked first, not shipped)
`assets\83cc35d311ee2648.stream` (10.6 MB) is **game data and is not redistributed**. When it is missing, `build-mod.ps1` prints `[0] vanilla notice video (not bundled - rebuilding from your game)` and calls `tools\extract-vanilla.py`, which rebuilds it from the player's own `data\bundles.*.nxa`: read the package index inside `bundles.nxa` (a small DSAR archive) → find which `bundles.NN.nxa` holds the package and at what offset → walk the 0x20-byte chunk headers, decompressing each chunk → stitch the pieces back together. The output is byte-for-byte identical to what the game ships.

LZ4 decoding is a **built-in pure-Python implementation** (`_lz4_block_decompress`); when the optional `lz4` C module happens to be installed it is used for speed instead, and both produce identical bytes - so this step needs **no pip and no network**. Measured on the 10.6 MB payload: 0.79 s pure Python, 0.37 s with the C module.

### 3.1 Built-in assets
The build uses the base container, notice video, binktest.exe, make-final-patch2.py, media.ps1 and encode.ps1. Missing notice data is rebuilt from the game.

### 3.2 radvideo64.exe (external, detect-only)
`Find-Radvideo64` searches in order: PATH → package root → `RADVideo\` → `tools\` → `C:\Program Files\RADVideo\` and `C:\Program Files\RAD Video Tools\` (plus x86).
> Note: the real install folder is **`RADVideo` (no space)**; only the older installer used `RAD Video Tools` (with a space) - so both spellings are searched.

### 3.3 Python (external, detect runtime)
`Find-Python`: tries `python`, `py`, verified with `--version`; falls back to common absolute paths (`%LOCALAPPDATA%\Python\bin\python.exe`, `C:\Python*\python.exe`, ...). Packing uses only stdlib - **lz4 is not required**.

### 3.4 WwiseConsole.exe (external, detect-only)
`Find-WwiseConsole` searches in order: `-Wwise` arg → `config.json` → bundled `Wwise\` → `C:\Audiokinetic`, `C:\Program Files\Audiokinetic`, `C:\Program Files (x86)\Audiokinetic` → directories of Desktop / Start-menu shortcuts (only when `WwiseConsole.exe` sits in that same directory) → each drive's `Audiokinetic` folder (recursive). The Wwise Launcher shortcut usually points at the Launcher itself, which has no Console next to it, so it will not hit - the drive scan or `-Wwise` does. `tools\deps.ps1`'s `Find-WwiseConsolePath` follows the same order (GUI dependency panel).

### 3.5 wproj project (two bundled, picked by Wwise version)
`Find-Wproj`: `-Wproj` arg → `config.json` (reused only when the project it records is **not newer** than the installed Wwise major) → **a bundled project chosen by Wwise major** (`wwise-project\intro-convert-2026\` for >= 2026, otherwise `wwise-project\intro-convert\`) → recursive `*.wproj` under the package root as a fallback.

> **Why two**: `migrate` upgrades a project **in place** and that upgrade **cannot be reverted**. Measured: after 2026.1.3 raised schema 132 to 139, 2025.1.2 reported `Some files from the project have a schema version (139) more recent than the version supported by the application (132)` and refused to load it, while calling it with the same version is a no-op. So the script copies the project into the output folder first and migrates that copy; the two bundled projects keep their own formats (132 / 139).

### 3.6 bink2w64.dll (commercial - **not shipped**, taken from the player's game)
An explicit `-GameDir` (game root or its `bin\` folder) selects only that installation for this run. Its bundles supply a temporary notice. If bundles are unavailable the build warns before using an existing notice. With no explicit directory the decoder search order is as follows.

1. A local DLL in `tools\binktest\`
2. the path remembered in `config.json` from a previous run
3. the Steam registry - `SteamPath` under `HKCU\Software\Valve\Steam`, or `InstallPath` under `HKLM\SOFTWARE\WOW6432Node\Valve\Steam` → that library's `steamapps\common\Helldivers 2`
4. every library listed in `steamapps\libraryfolders.vdf` (this is what catches a game installed on a non-default drive)
5. `GameDirectory` in `%LOCALAPPDATA%\Helldivers2ModManager\settings.json`
6. common paths across every fixed drive (`SteamLibrary`, `Steam`, `Program Files (x86)\Steam`, ...)

Before packaging, the script stages binktest.exe and the game decoder in %TEMP%\hd2_bink_<ID>\. The game directory stays untouched. The DLL is never bundled.

> Only the legacy format allows a skipped decode when the DLL is missing, the notice video is available and you supply `-Wem`. This disables BK2 caching. `EXTENDED` requires the local game DLL. Rebuild the decoder tool with tools/binktest/build-binktest.ps1.

Detected Wwise / wproj / game paths are written back to `config.json` (`Save-Cfg`) to speed up the next run.
> `config.json` is read **defensively**: any missing key falls back to a default. Earlier versions used the raw `ConvertFrom-Json` object as the config, so a file missing one key threw "property cannot be found on this object" while saving a newly detected path - fixed.

## 4. Packaging (3 binary layers)

### Layer 1: video encode (`tools\encode.ps1`)
- Locate radvideo64 → check paths are pure ASCII (radvideo64 uses ANSI; CJK paths hang it).
- Non-ASCII paths are copied to `%TEMP%\hd2_encode_tmp\`, encoded, copied back (transparent).
- The one correct command: `radvideo64.exe bink2c <in.mp4> <out.bk2> /V6344`.
- Preflight, fresh encodes and cache hits require `KB2n` and an exact flags match. `EXTENDED` requires `0x08040012`. All other builds, including unknown ones, require `0x40012`.

#### Measured `/V` -> flags mapping, and the (inferred) bit meanings

> The table shows legacy results for the same clip with one `/V` setting changed per run. The values come from the headers. The bit meanings are inferred from those measurements and RAD documentation. In legacy playback tests, `0x40012` worked and `0x40010` crashed the game.

Same clip, reading `.bk2` header `+0x24`:

| `/V` value | flags (measured) | meaning (inferred) |
|---|---|---|
| (no `/V`) | `0x40010` | default slice setting → **crashes in game** |
| `2248` (200+2048) | `0x40010` | slice parameter 2048 |
| `4296` (200+4096) | `0x40011` | slice parameter 4096 |
| **`6344` (200+6144)** | **`0x40012`** | slice parameter 6144 ← **legacy format** |
| `8392` (200+8192) | `0x40013` | slice parameter 8192 |
| `270` (RAD calls it HDR) | `0x40014` | bit 2 set |
| `270+6144` | `0x40016` | bit 2 + slice bits |
| `201` (BA1.1 instead of BA2) | `0x00000010` (no `0x40000`) | bit 18 clear - but that file's magic is `KB2j`, **not** `KB2n` |

**Why "meaning" is only an inference**
- bits 0-1 move with RAD's slice parameters (2048/4096/6144/8192 → `00/01/10/11`), but the **slice count itself is not readable from the header** - "2/3/4/8 slices" is RAD's wording mapped onto those bits.
- bit 18 co-varies with the `KB2n` magic in all 36 samples (set on every KB2n, clear on every KB2j/KB2m), so "bit 18 = Bink Audio 2" and "bit 18 = KB2n container" **cannot be separated** by this corpus.
- bit 2 appears only on the `/V` values RAD labels HDR, and those files also change `+0x2C` feature code and `+0x34` layout - it looks more like "another header profile" than a proven HDR flag.
- bit 4 (`0x10`) is set on every `KB2*` output but has no matching `/V` switch, so its job is unknown - the report therefore only says "bit 4 set/clear" and explains nothing further. It is also why two different flags can decode to the same text (`0x40002` vs `0x40012` differ only in bit 4).

**RAD encoder test results**

`tools\scripts\encoder.ps1` defines the search order for dependency checks, builds and standalone encoding. In v1.4.2 the tool matches the full file version and SHA-256 of `radvideo64.exe` against built-in test records. The table shows the same 12-character prefixes as the console. The build passes the path and full hash to `encode.ps1`, which checks the hash again before invoking the encoder.

| RAD build | SHA-256 prefix | Flags with `/V6344` |
|---|---|---|
| 2025.05 | `00df5b03a4e5` | `0x00040012` ✅ |
| 2026.06 | `783c15fd5b35` | `0x00040012` ✅ |
| 2026.11 | `c14a2c016f7e` | `0x08040012` `EXTENDED` (tested in game) |
| 2026.12 | `4ff8d776859e` | `0x08040012` `EXTENDED` (tested in game) |

On 2026-12-31 each of the four Windows x64 builds encoded two synthetic clips (3 frames at 720p30 and 48 frames at 1080p24). The old check rejected 2026.11 and the official 2026.12 download before decoding. A follow-up offline test kept the headers intact. The local game decoder `bink2w64.dll` (2023.02) decoded 3/3 and 48/48 frames for every build. All eight clips were byte-identical after package readback and decoded again successfully.

Each newer encoder also produced a 22-second 720p30 intro with audio. Both packages decoded 660/660 frames after extraction and played through to the title screen in Helldivers 2 on Steam build 27243501. The tests did not exercise skipping or independently measure speaker output or audio synchronization.

Only an exact match for both the full version and SHA-256 of either newer build enables `EXTENDED`. For silent samples the frame index moves from `0x30` to `0x50`. The in-game samples have one embedded BK2 audio track with 12 bytes of descriptors, so the index starts at `0x5c`. The extended format accepts zero or one embedded track. The WEM remains separate. Packaging preserves the extended header and flags, including bit 27. Full decoding with the game DLL is mandatory even with `-Wem`. Supply `-BinkDll` when checking extended packages with `tests/test-built-mod.ps1`. A different hash with the same version triggers preflight as an unknown build. Use `-ForceRebuild` after switching encoders to repeat preflight.

The script uses `/V6344`. Flags alone cannot identify the setting. On 2026.11, `/V200` also produced `0x08040012`. The other tested settings `/V2248`, `/V8392` and `/V270` produced `0x05040010`, `0x0E040013` and `0x0A040016` respectively.

### Layer 2 — audio (FFmpeg and WwiseConsole)
```
Default source track ──FFmpeg──▶ audio.wav (48 kHz stereo 16-bit PCM)
audio.wav ──WwiseConsole convert-external-source──▶ audio.wem (Vorbis)
```
- The script writes `wsources.xml` on the fly during the audio stage, with `Conversion="Vorbis Quality High"`.
- Runs `migrate` then `convert-external-source`; output `Windows\audio.wem`.
- Mono is duplicated into both channels. Supplying -Wem skips conversion.

### Layer 3: container packaging (`src\make-final-patch2.py`, the core)

**Inputs (4 files)**: `--wem` (audio), `--v2` (new video bk2), `--v1` (vanilla notice), `--base` (base container).

**Input checks** — The WEM starts with RIFF and both videos start with KB2n.

**Stream assembly**:
```
stream = wem + pad16 + v1(notice) + pad16 + v2(new video)
```
(`pad16` = 16-byte alignment; offsets must be multiples of 16.)

**10 fields updated in the base container**:

| Offset | Field | Meaning |
|---|---|---|
| `0x0104` | WAV size | audio segment size at stream start |
| `0x0308` | WAV size (copy) | redundant copy |
| `0x0130/0x0180/0x01D0/0x0220/0x0270` | video1 offset ref ×5 | where the notice lives in the stream |
| `0x0294` | video1 size | notice size |
| `0x02C0` | video2 offset | new video position |
| `0x02E4` | video2 size | new video size |

The packager writes in 1 MiB blocks, checks lengths, signatures and patch fields by seeking, then replaces the outputs. After forced termination inspect the hidden .packaging directory for old files before retrying.

## 5. Hard rules

1. **Encode with `bink2c /V6344`** and preserve the original header. Editing flags cannot repair the bitstream.
2. **Audio is a Wwise Vorbis wem**, not the BINK track — the game plays the wem at the stream start via the Wwise engine.
3. **Patch numbers must be 0..N with no gaps** — a gap makes the game ignore the mod (`--num` defaults to 0).
4. Aspect-preserving scale and padding apply below 720p and above 2560×1440. Only rates over 60 fps are capped.
5. **CJK/non-ASCII paths** hang radvideo64 → `encode.ps1` forces an ASCII temp-dir hop.
6. **Commercial dependencies are never auto-installed** — radvideo64 and Wwise are detect-and-guide only; ffmpeg and the Python embeddable build can be fetched after the user confirms.
