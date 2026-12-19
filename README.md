# Qwen4-35B-A3B on an RTX 4070 Ti (12 GB)

PowerShell scripts that tune and run Qwen4-35B-A3B (UD-Q4_K_M) on Windows with a 12 GB GPU and
32 GB of RAM, using upstream llama.cpp or the Strata engine, plus the benchmark results.

> **Built for one PC.** RTX 4070 Ti 12 GB, Ryzen 7 5700X3D, 2x16 GB DDR4-3000, NVMe on C: and D:.
> Some paths are hard-coded (Strata in `D:\Strata`, page file on `D:`); adjust them for your
> machine. Read [AUDIT.md](AUDIT.md) before turning on the agent tools: they run shell commands
> with your user rights.

## Quick start

| Double-click | What it does |
|---|---|
| **`Start-All.cmd`** | Starts everything on Strata: makes Strata the default engine and starts it (port 8081, stops llama.cpp first), then opens the OpenCode agent web page in your browser. Takes about a minute |
| **`Close-All.cmd`** | Closes everything: the agent web page, then the engine (Strata and llama.cpp), which frees the GPU and the RAM |

Close big apps (Chrome, games, Wallpaper Engine) before `Start-All.cmd` for full speed.
All other scripts are in `scripts\` (tuning, switching to llama.cpp, the page file, benchmarks).
Config, results, logs and `llama.cpp\` stay in this top folder.

## Why this doesn't use Docker Model Runner

Docker Model Runner can't load Qwen4 yet, on any version. The newest llama.cpp build Docker
publishes for it (v1.0.0, 2026-11-13) is older than Qwen4 support in llama.cpp (2026-12-03),
which added the new `qwen4` tokenizer. Every load fails with
`unknown model architecture: 'qwen4exp'` or an unknown tokenizer.

So this setup runs the model with the **official llama.cpp build** (b13432, Windows CUDA 13.5,
from github.com/ggml-org/llama.cpp, SHA-256 verified). It reuses the model files Docker already
downloaded (`C:\Users\<you>\.docker\models\...`), so nothing is downloaded twice. It also
allows the flags Docker blocks, such as the GPU expert cache.

## Files

| File | What it does |
|---|---|
| `Start-All.cmd` / `Close-All.cmd` | Start / close everything (see Quick start); the code is in `scripts\Start-All.ps1` and `scripts\Close-All.ps1` |
| `scripts\Tune-Qwen4.cmd` | First run: downloads llama.cpp (~626 MB, once), benchmarks settings, starts the server with the best one |
| `scripts\Start-Qwen4.cmd` | Starts the server with the tuned settings (after a reboot) |
| `scripts\Stop-Qwen4.cmd` | Stops the server cleanly (frees the VRAM, e.g. before gaming; saves the prompt cache first) |
| `scripts\Status-Qwen4.cmd` | Shows whether it's running, plus VRAM, RAM, the tuned speed and the SSD prompt cache |
| `scripts\Optimize-Qwen4.cmd` | Second pass: tests how the CPU-side weights are loaded and turns on the SSD prompt cache |
| `scripts\Refine-Qwen4.cmd` | Third pass: threads, pinning, priority, polling, expert-cache policy, MTP, 4096 micro-batch (3 runs each) |
| `scripts\Agent-On-Qwen4.cmd` / `scripts\Agent-Off-Qwen4.cmd` | Turn the web chat's agent tools (files + shell) on or off, then restart |
| `scripts\Start-Strata.cmd` | Make **Strata** the default engine (current default since 2026-12-18) and start it, port 8081. Stops llama.cpp first |
| `scripts\Start-Llama.cmd` | Make **llama.cpp** the default engine again and start it, port 8080 (web chat with agent tools) |
| `scripts\Open-Agent.cmd` | **Agent web page on Strata**: starts Strata if needed, starts OpenCode (127.0.0.1 only) and opens a one-time sign-in link in your browser |
| `scripts\Close-Agent.cmd` | Closes the agent web page: stops OpenCode's background service (the model keeps running; `scripts\Stop-Qwen4.cmd` stops that) |
| `scripts\Set-PageFile.cmd` | Fixed 32 GB page file on D: (asks for admin; reboot after). `-Drive E` picks another drive, `-Undo` reverts |
| `scripts\Bench-OpenAI.ps1` | Benchmarks any OpenAI-compatible server the same way: `-Port 8080` (llama.cpp) or `-Port 8081` (Strata) |
| `scripts\Install-Strata.cmd` | Installs the Strata Terminal to `D:\Strata` (already done) |
| `scripts\Qwen4-Llama.ps1` | The script behind the .cmd files |
| `qwen4-llama-config.json` | Written by Tune: the chosen settings (example in `examples/`) |
| `tuning-results.md` | Written by Tune: every configuration tested, with speed and VRAM |
| `llama-server.log`, `qwen4-llama.log` | Logs |
| `llama.cpp\` | The llama.cpp program files (downloaded by Tune, not in the repo) |
| `docker-model-runner\` | The earlier Docker Model Runner script, for when Docker catches up |
| `AUDIT.md` | Bug and security review of these scripts (2026-12-18) |

## Using it

**Default engine: Strata** (since 2026-12-18). `scripts\Start-Qwen4.cmd`, `scripts\Stop-Qwen4.cmd`,
`scripts\Status-Qwen4.cmd` and the logon shortcut follow the default engine. `scripts\Stop-Qwen4.cmd` stops
both engines. Switch with `scripts\Start-Llama.cmd` / `scripts\Start-Strata.cmd`.

- Strata: OpenAI API `http://127.0.0.1:8081/v1` (model `qwen4-35b-a3b-ud-q4_k_xl`), Anthropic API
  `http://127.0.0.1:8081`.
- **Agent (like Claude, in the browser): double-click `scripts\Open-Agent.cmd`.** It uses OpenCode
  (open source, MIT, installed with `winget install Anomaly.OpenCode --scope user`), configured by
  `strata connect opencode --write` in `C:\Users\<you>\.config\opencode\opencode.json`. OpenCode
  can read/edit files and run commands; it asks before risky steps. The web page listens on
  127.0.0.1 only and needs a one-time link (5 minutes) from `opencode pair`; never use
  `opencode pair --remote` (that puts it on the internet). Terminal use: `opencode` in any folder.
  Tested 2026-12-18: it created and verified a file in 18 s.
- **Strata's speed depends on free memory when it starts.** It puts as many experts in RAM as
  Windows' commit limit (RAM + page file) allows. With the page file grown to a 44.6 GB limit it
  ran at 81 tok/s; with the page file shrunk back (40.5 GB limit) and Chrome open it got 10 GB of
  experts into RAM and ran at 59 tok/s. Close Chrome before starting it. A fixed, larger page file
  makes the fast case reliable: `scripts\Set-PageFile.cmd` (32 GB on D:) took it to 78.7 tok/s with Chrome open.

With llama.cpp as the engine:

- Chat in the browser: **http://127.0.0.1:8080** (llama.cpp, with agent tools)
- OpenAI-compatible API: `http://127.0.0.1:8080/v1`, model name `qwen4`
- Context: 65,536 tokens. For longer agent sessions, re-tune with
  `scripts\Tune-Qwen4.cmd -ContextSize 131072`.

**Thinking level.** Qwen4 thinks a lot by default ("high"). Per request, send a top-level
`"reasoning_effort": "low"` for quicker answers, or `"none"` to turn thinking off. To make "low"
the default for every app, re-tune with `scripts\Tune-Qwen4.cmd -ReasoningEffort low`.

**Sampling** (Qwen's recommendation, set as the server default): temperature 1.0, top_p 0.95,
top_k 20, min_p 0. For non-thinking replies, use temperature 0.7, top_p 0.8, presence_penalty 1.5.

To start it automatically at logon, run once: `scripts\Start-Qwen4.cmd -InstallStartupShortcut`

## Agent mode in the web chat (like Claude, on your PC)

Agent tools are **on** (`scripts\Agent-On-Qwen4.cmd`). In the chat at http://127.0.0.1:8080 the model
can use: read_file, file_glob_search, grep_search, write_file, edit_file, exec_shell_command,
background_task, get_info. Ask it things like "open D:\notes\todo.md and fix the typos". If the
tools don't show in a chat, enable them in the chat's tools/settings menu.

- Working folder for relative paths: `C:\Users\<you>` (change with
  `scripts\Agent-On-Qwen4.cmd -ToolsDir D:\projects`). Absolute paths work anywhere.
- **It runs real commands with your user rights. Read what it plans to run before you approve,
  and keep backups/git for anything important.** `scripts\Agent-Off-Qwen4.cmd` turns it off.
- **API key.** With the tools on, the server needs an API key, so other programs on the PC can't
  run commands through it. It is made at the first start and stored in
  `%LOCALAPPDATA%\qwen4\llama-api-key.txt` (outside this folder); `scripts\Start-Qwen4.cmd` prints it.
  Paste it once into the chat page's Settings > API key. Other apps send `Authorization: Bearer <key>`;
  `scripts\Bench-OpenAI.ps1 -Port 8080` reads it from that file. Delete the file to get a new key.
- Safety checked on 2026-12-18: the server only listens on 127.0.0.1. Requests from other websites
  or from a DNS-rebinding host name get HTTP 403 (tools on or off: `--cors-origins localhost` is
  always set), and requests without the key get HTTP 401.
- Use `reasoning_effort` low for snappy tool use; Qwen4 picked the right tool in 2.6 s in the test.

## Speed: llama.cpp vs Strata (2026-12-18)

Same benchmark (`scripts\Bench-OpenAI.ps1`, 3,190-token prompt, 512 generated tokens, 3 runs), Chrome closed:

| Engine | Generation tok/s | Prompt tok/s |
|---|---:|---:|
| llama.cpp b13432, refined config | 57.1 | 2,275 |
| Strata 0.2.34, UD-Q4_K_XL, default settings | 34.1 | 598 |
| Strata, `ram-keep-gib=2` | 49.5 | 845 |
| **Strata, `ram-keep-gib=2` + `STRATA_RESIDENT_HEADROOM_GIB=4`** | **81.0** | 1,221 |

- Strata is about 40% faster at generating text, while llama.cpp reads long prompts about
  2x faster. Strata is RAM-bound on this PC: it keeps the experts in RAM, and with 32 GB only
  14 of the ~20 GB fit; the rest is read from the SSD per token. With 64 GB of RAM it would hold
  them all (those community results: 92-119 tok/s on 64 GB DDR5).
- **Risk:** with the 4 GB headroom, Windows has almost no spare commit memory while Strata runs.
  Opening Chrome or a game can make Strata or other apps crash. A bigger page file
  (System > About > Advanced system settings > Performance > Advanced > Virtual memory,
  for example 32 GB on D:) fixes that.
- Strata has no agent tools in a web page. Agent apps connect to its API instead:
  OpenAI `http://127.0.0.1:8081/v1`, Anthropic `http://127.0.0.1:8081` (Claude Code via
  `ANTHROPIC_BASE_URL`; see `strata connect`). Model files: `D:\Strata\models` (~39 GB).
- Only one engine can run at a time (both need the whole GPU).

**Memory matters for both engines:** with Chrome open, llama.cpp dropped from 63 to 53 tok/s.
Close big apps (Chrome, Wallpaper Engine) while using the model.

## Refine results (2026-12-18)

Threads (-t 6/7/16), one thread per core, `--prio 2` and `--poll 100` were all within noise of
the default. `--moe-cache-cpu-share` was slower (56 and 38 tok/s). MTP was slower too (53-57
tok/s), because it costs expert-cache VRAM and the CPU side is the bottleneck. **Chosen:**
`-b/-ub 4096` with a 900 MiB expert cache: prompt reading 1,540 -> 2,170 tok/s (+41%) for about
2-4% less generation speed.

## What Tune tests

1. **GPU/RAM split** (`--n-cpu-moe N`): the expert weights of the first N of 40 layers stay in
   RAM and everything else goes on the GPU. It moves layers onto the GPU until 500 MiB of VRAM
   headroom is left or the speed drops. Windows silently spills into shared memory instead of
   failing, so the speed check matters.
2. **MTP speculative decoding** (`--spec-type draft-mtp`), using the prediction head built
   into the model. Kept only if it's faster on your PC.
3. **Larger micro-batch** (`-ub 2048`): much faster prompt processing when experts live in RAM.
4. **GPU expert cache** (`--moe-cache-mib`): trades a few fixed expert layers for a cache of
   the most-used experts.

It always uses an 8-bit KV cache (`-ctk/-ctv q8_0`, with f16 as fallback) and a single slot
(`-np 1`). The vision encoder stays on the CPU, and the ~11 GB "engram" table is read from
disk on demand.

## What the SSD does (scripts\Optimize-Qwen4.cmd)

Measured on this PC on 2026-12-17, all with the same tuned GPU split (details in
`tuning-results.md`):

| How the CPU-side weights load | Prompt tok/s | Generation tok/s | RAM free |
|---|---:|---:|---:|
| mmap (before) | 1,295 | 52.2 | 0.6 GB |
| `--load-mode none` | 1,580 | 61.0 | 7.1 GB |
| **`--load-mode dio` (chosen)** | **1,555** | **63.0** | **6.9 GB** |
| `none` without pinned memory | 450 | 43.5 | 7.0 GB |

1. **Load mode `dio` (chosen).** The expert weights that stay on the CPU are read once from
   the NVMe SSD with direct I/O, instead of being memory-mapped. llama.cpp can then repack
   them into a faster CPU layout, and Windows doesn't keep a second copy in its file cache.
   That gave about 20% faster generation and about 6 GB more free RAM than mmap. Loading takes
   about 15 s.
2. **SSD prompt cache** (`--cache-disk`). Prompts of 1,024 tokens or more that drop out of the
   2 GB RAM prompt cache are saved to disk. When you come back to that chat or agent session,
   they load back instead of being processed again, even after a restart. Tested here: a
   17,000-token prompt takes 8.5 s to process; after a server restart it loaded from the SSD in
   0.65 s (480 MB), so the reply started about 8x sooner. The cache lives on the C: NVMe drive, in
   `%LOCALAPPDATA%\qwen4-prompt-cache`, because G: is a hard disk. It is capped at 20 GB, and
   deleting the folder is safe. `scripts\Stop-Qwen4.cmd` and `scripts\Start-Qwen4.cmd` stop the server cleanly
   so it saves the prompts still in RAM as well. If the PC shuts down while the server is
   running, only those RAM-only prompts are lost; the ones on disk stay.
3. **N-gram ("engram") table on the SSD.** This is on by default (lazy mode). The ~11 GB second
   model file is read from the SSD a few KB per token instead of sitting in RAM. It saves RAM
   but doesn't add speed. Keep Docker's model store (`C:\Users\<you>\.docker\models`) on an
   NVMe SSD.
4. **Not used here:** llama.cpp can also stream MoE experts straight from the SSD, but only when
   the experts don't fit in RAM (more than 1.2x free memory). With 32 GB of RAM the model fits,
   and RAM is faster than the SSD.

Optimize keeps the fastest load mode that leaves at least 1.5 GB of RAM free, and adds its
results to `tuning-results.md`. Re-run it after a llama.cpp update or a RAM upgrade.
