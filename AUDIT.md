# Audit of the Qwen4 local-inference scripts (2026-12-18)

Scope: every script and setting change from 2026-12-17/18. That covers the llama.cpp
tuning (Tune / Optimize / Refine), the web chat agent tools on `:8080` and their cross-site
protection, the Strata setup and default-engine switching, `Set-PageFile`, OpenCode /
`Open-Agent`, and the benchmarks.

How it was checked:
- Every script was read in full.
- All `.ps1` files went through the PowerShell 5.1 parser: 0 errors, ASCII only.
- `llama-server --help` (b13432) was read for the CORS, tools, API-key and endpoint defaults.
- The live OpenCode service was probed with a foreign `Origin` header.
- Listening sockets were listed.

The audit itself started no model server; the llama.cpp findings came from the b13432 help text
and the earlier session's live test. After the fixes, everything was tested on a throwaway copy of
the script and config on port 8090 (see "Fix status").

## Fix status (2026-12-18)

**M1, M2 and M3 are fixed, and so are N1, N2 and N5. L1-L10 and N3-N4 are open.**

| # | Fix | Tested |
|---|---|---|
| M1 | `Start-LlamaServer` always adds `--cors-origins localhost` (every start: Run, Tune/Optimize/Refine tests) | Before the fix, a server without the flag answered `Origin: https://evil.example` on `/slots` with `200` and `Access-Control-Allow-Origin: https://evil.example`. After it, the same request gets `403` on `/slots`, `/v1/models` and `/metrics`, tools on or off. The chat page still loads (`200`) |
| M2 | With agent tools on, `--api-key-file %LOCALAPPDATA%\qwen4\llama-api-key.txt` (a random 192-bit key made at the first start, kept outside the repo folder). The script sends it only to its own llama-server URL. `Run` prints it to paste into the chat's settings | No key or a wrong key: `401` on `/v1/models`, `/slots`, `GET /tools` and `POST /tools`. With the key: `200`. With the key plus a foreign `Origin` or a rebinding `Host`: `403`. `/health` and the chat page stay public. `Status` (`/metrics`) and `Bench-OpenAI.ps1` work with the key |
| M3 | A non-default `-LlamaBuild` needs `-LlamaSha256` and `-CudartSha256`, or an explicit `-AllowUnverified`. A mismatched zip is deleted | `-LlamaBuild b99999` stops before any download, with an explanation |
| N1 | Comment corrected (about 3,200 tokens) | - |
| N2 | `Bench-OpenAI.ps1` converted to CRLF | - |
| N5 | `Bench-OpenAI.ps1` reads the key from `$env:QWEN4_API_KEY` or the key file (port 8080) | Bench run with the key from the environment: OK |

Not changed for M2: the tools still run directly on Windows, with the user's rights, relative to
`%USERPROFILE%`. A narrower `-ToolsDir` or `--tools-runtime docker:<image>` remains the
recommendation for untrusted input (prompt injection). `/slots` stays on: with the API key and
the localhost-only CORS it is no longer readable from other sites or by unauthenticated programs.

Since the audit, every script except `Start-All.cmd` and `Close-All.cmd` has moved to `scripts\`.
The file names below are unchanged.

Line numbers refer to the scripts as audited, before the fixes. The fixes added about 40 lines to
`Qwen4-Llama.ps1`, so later lines have moved down; the function names still match.

Severity: **Medium** means a real risk under realistic conditions. **Low** means a bug or a
narrow risk. **Nit** means cosmetic.

## Summary

| # | Severity | Area | Finding |
|---|---|---|---|
| M1 | Medium (**fixed**) | llama.cpp web server | With agent tools **off**, llama-server uses its default CORS (`*`, credentials echoed) and leaves `/slots` on, so any website can read the current conversation and use the model |
| M2 | Medium (**fixed**) | Agent tools | `--tools all` has no API key. Any local process can call the tool endpoint and run shell commands as the user, and the approval step exists only in the web page |
| M3 | Medium (**fixed**) | llama.cpp install | `-LlamaBuild <other>` downloads and runs binaries **without** checksum verification (only a warning) |
| L1 | Low | Strata install | `Install-Strata.cmd` runs `install.ps1` with `-ExecutionPolicy Bypass` and does not re-check its hash. The checksum file comes from the same source |
| L2 | Low | Set-PageFile | The free-space check refuses a re-run once the D: page file exists |
| L3 | Low | Set-PageFile | Uses `Get-WmiObject`/`Set-WmiInstance` (fails under PowerShell 7); drive D: is hard-coded |
| L4 | Low | Engine switching | `Stop-StrataServer` only stops Strata if `/health` answers, so a Strata that is still loading keeps the GPU |
| L5 | Low | Tune / Optimize | The final server start after Tune ignores the agent-tools setting, and Optimize's fallback start drops the prompt cache and agent args |
| L6 | Low | Status / Stop | Use `-Port` 8080 by default, not the port saved in the config |
| L7 | Low | Refine | The VRAM floor is looser than documented, and the second baseline is accepted below the margin |
| L8 | Low | Arg quoting | `ConvertTo-ArgString` doesn't double a trailing backslash inside quotes |
| L9 | Low | Open-Agent | If llama.cpp is the default engine, it loads llama.cpp (slow), then fails |
| L10 | Low | Docker script | `-Mode Reset` deletes `LLAMA_SERVER_VERSION` even if the user set it |
| N1-N5 | Nit | various | See the end |

No secrets were found in the scripts. Strata's local API key sits in plain text in
`%USERPROFILE%\.config\opencode\opencode.json`. That is normal for OpenCode, but that file must
never be committed (it is not in this repo).

## Medium

### M1. Cross-site access to llama-server when the agent tools are off (fixed)

`Qwen4-Llama.ps1`, `New-ServerArgs` (line 361) and `Invoke-Run`.

llama-server b13432 defaults to `--cors-origins *` with `--cors-credentials` on. Its help says
"the Origin header will be echoed back, and credentials will always be allowed". It also
defaults to `--slots` (on). Only `--tools`, `--agent`, the MCP options and `--ui-mcp-proxy`
narrow CORS to localhost. The scripts never pass `--cors-origins`, so llama-server is open to
cross-site requests whenever it runs without `--tools`:

- after `Agent-Off-Qwen4.cmd`;
- for every test server that Tune / Optimize / Refine start (a few minutes each).

**Scenario.** You visit a malicious page while llama.cpp is running with tools off. Its script
can then:
- `fetch('http://127.0.0.1:8080/slots')` and read the prompt currently in the slot (your
  conversation);
- read `/metrics`;
- send its own completions to your GPU.

Recent Chromium versions may ask before a public site can reach a local address, which would
block this. The scripts should not rely on that.

**Fix.** Always add `--cors-origins localhost` (the built-in chat is same-origin, so it keeps
working) and consider `--no-slots`. Put both in `New-ServerArgs` so they also cover the test
servers.

### M2. Agent tools: no authentication, and commands run on the host (key fixed)

`Qwen4-Llama.ps1` lines 590-616 and 986-988.

The cross-site protection works. With `--tools all`, llama-server limits CORS to localhost and
refuses foreign `Origin`/`Host` headers with 403, which was tested on 2026-12-18. Three gaps
remain:

1. **No API key.** Any process on the PC, under any user account, can POST to the tools
   endpoint on `127.0.0.1:8080`. The "review before you approve" step lives in the web page, not
   in the server. So a local program, a second Windows user or a sandboxed app with loopback
   access can run `exec_shell_command` as the user without any prompt. (Confirmed after the fix:
   without the key, `POST /tools` now returns 401.)
2. **Host runtime with a broad working folder.** Tools run directly on Windows
   (`--tools-runtime` defaults to none), relative to `%USERPROFILE%`, and absolute paths reach
   the whole disk.
3. **Prompt injection.** Text in a file or a web page the model reads can steer it toward tool
   calls. The human approval in the web page is the only barrier.

**Fix.**
- Pass `--api-key-file <file outside the repo>` and enter the key in the chat's settings.
- Set a narrow `-ToolsDir` (a projects folder).
- Leave the tools off when you don't need them.
- If the chat is for code work, consider `--tools-runtime docker:<image>`, or a tool list without
  `exec_shell_command`.

### M3. Unverified download for a non-default llama.cpp build (fixed)

`Qwen4-Llama.ps1` lines 114-118 and 247-252.

The SHA-256 digests are pinned for b13432 only. With `-LlamaBuild b13500`, `Install-LlamaCpp`
logs "No known checksum ... skipping verification", extracts the zip and then runs
`llama-server.exe`. The download is HTTPS from GitHub, so the risk is limited to a compromised
release or account. It is still code execution without a check.

**Fix.** Refuse unless a `-LlamaSha256` / `-CudartSha256` pair is supplied, or an explicit
`-AllowUnverified` switch is given.

## Low

**L1. Strata installer.** `Install-Strata.cmd` runs `D:\Strata-dl\install.ps1` with
`-ExecutionPolicy Bypass`. The hash was checked by hand: it matches `SHA256SUMS.txt`, re-checked
during this audit (`231b6323...6dde9`). The .cmd does not re-check it before running, though,
and both files come from the same release, which proves integrity but not authenticity. Strata
is a small third-party project that locks ~14 GB of RAM and pushes Windows commit close to the
limit. The README documents that risk.
**Fix:** verify the hash in the .cmd before running the installer, and pin the expected digest.

**L2. Set-PageFile re-run refused.** `Set-PageFile.ps1:143` requires `SizeMiB + 10 GB` free on
D:. Once `D:\pagefile.sys` (32 GB) exists, that space no longer counts as free, so a re-run
(for example to repeat the live switch-on after a reboot) can fail with "D: has only ... MB
free".
**Fix:** add the size of an existing `D:\pagefile.sys` to `$free`.

**L3. Set-PageFile portability.** `Get-WmiObject`/`Set-WmiInstance` exist only in Windows
PowerShell 5.1. The .cmd calls `powershell.exe`, so it works as shipped, but `pwsh -File
Set-PageFile.ps1` fails. Drive `D:` is hard-coded in several places (state checks, diagnosis,
`\??\D:\pagefile.sys`).
**Fix:** use the CIM cmdlets and add a `-Drive` parameter.

**L4. Strata stop depends on `/health`.** `Stop-StrataServer` (line 659) returns early unless
`/health` answers. If Strata is still loading, `Start-LlamaServer` goes ahead with the GPU and RAM
in use, and llama.cpp then fails or spills into shared memory.
**Fix:** call `strata launch --stop --preset ...` whenever Strata is installed. It is cheap when
nothing is running.

**L5. Inconsistent final starts.**
- Tune's final start (line 842) does not add `--tools all` or the tools working folder, even when
  the config has `agentTools: true`.
- Optimize's fallback (lines 957-958) restarts without the prompt cache and without the agent
  args.

The next `Start-Qwen4.cmd` fixes both. Until then, the running server differs from the saved
config.
**Fix:** start through one shared function, the one `Invoke-Run` uses.

**L6. Status and Stop ignore the saved port.** Only `Invoke-Run` reads `port` from the config.
`Status`, and the `/health` check in `Stop`, use the `-Port` default (8080).
**Fix:** read the config port in the main block for every mode.

**L7. Refine VRAM floor.** The repo's notes say Refine "never accepts less free VRAM than the
baseline". The code (line 1060) is `VramFloor = Min(VramMarginMiB, baselineFree - 64)`: it only
**relaxes** the 500 MiB floor when the baseline itself is below it. In addition, the second
baseline is forced eligible (line 1090), and in the 12:35 run it had only 495 MiB free.
The behaviour is reasonable; the description is wrong.
**Fix:** correct the wording, or use `Max(...)` if the stricter rule was intended.

**L8. Trailing backslash in quoted arguments.** `ConvertTo-ArgString` (line 286) quotes arguments
that contain spaces but does not double a trailing backslash. For example, `-PromptCacheDir "D:\my
cache\"` becomes `"D:\my cache\"`, which Windows parses as an escaped quote, so the argument
swallows the next one.
**Fix:** double the run of trailing backslashes before the closing quote.

**L9. Open-Agent with llama.cpp as the default.** When Strata is down, `Open-Agent.ps1` (line 19)
runs `-Mode Run`. If the default engine is llama.cpp, that loads llama.cpp for ~15-60 s and then
reports "Strata did not come up".
**Fix:** check `defaultEngine` first, or call `-Mode EngineStrata` after asking.

**L10. Docker script Reset.** `docker-model-runner/Qwen4-DMR.ps1:815` deletes the
`LLAMA_SERVER_VERSION` user variable whenever it exists. The help text says "if this script set
them".
**Fix:** record that the script set it, or compare it with the value it wrote.

## Nits

- **N1 (fixed).** `Bench-OpenAI.ps1:30` says the prompt is "about 1,300 tokens". It is ~3,190 (see the
  README table).
- **N2 (fixed).** `Bench-OpenAI.ps1` had LF line endings while the other scripts use CRLF. It still works.
  `.gitattributes` now enforces CRLF for `*.ps1`/`*.cmd`.
- **N3.** The startup shortcut is named "Qwen4 llama-server" and its description says it starts
  llama-server, but it starts the default engine (Strata at the moment).
- **N4.** `Invoke-Strata` and `Open-Agent.ps1` build `cmd.exe /c` command lines by string
  concatenation. This works for the current arguments, including paths with spaces, because cmd
  keeps a single quoted executable path. It would break if an argument ever contained a quote.
  `cmd /d /s /c ""<exe>" args"` is more robust.
- **N5 (fixed).** `Bench-OpenAI.ps1 -ApiKey` takes the key on the command line, where other local
  processes can see it. Read it from an environment variable instead.

## Checked and fine

- **Binding.** llama-server gets `--host 127.0.0.1`. Strata is launched on loopback with its own
  API key. The OpenCode service listens on `127.0.0.1:28894` only, its API answers
  `UnauthorizedError: Authentication required` without sign-in (other paths only return the
  static web app), and it sends no CORS allow header to a
  foreign origin (all tested). OpenCode `share` is `disabled`, and `pair --remote` is never used.
- **Stopping.** `Stop-LlamaServer` kills only `llama-server.exe` processes started from this
  folder's build, and sends Ctrl+Break only to servers that log to this folder's
  `llama-server.log`. The hidden `SendBreak` helper ignores the break itself and has a 30 s / 120 s
  timeout before a forced stop.
- **Default download.** b13432 and its cudart zip are pinned by SHA-256 and fetched over HTTPS.
- **Set-PageFile.** It asks for elevation through UAC and changes nothing without it. It keeps C:
  system-managed, `-Undo` restores Windows' default, it writes a transcript, and it reports the
  NTSTATUS of the live switch-on (`0x00000000` on 2026-12-18).
- **Open-Agent.** It only opens a URL that matches `http://127.0.0.1:<port>/auth/connect/...`.
- **Close-Agent** (added 2026-12-18 after the audit, reviewed the same way). It runs
  `opencode service stop` and checks `service status` afterwards. It never force-kills:
  `opencode` windows the user opened in a terminal are only listed. It does not stop the model
  engine. It passed the parser check but was not run, so as not to close the OpenCode session in
  use. Nit: it builds its `cmd.exe /c` lines the same way as Open-Agent (N4).
- **Start-All / Close-All** (added after the audit). `Start-All` makes Strata the default engine
  and starts it (skipped if port 8081 already answers), then runs `Open-Agent`. `Close-All` runs
  `Close-Agent`, then `Qwen4-Llama.ps1 -Mode Stop`. Neither adds a new network listener or a new
  privilege. Both were tested from their own console windows: start-up took 69 s, everything
  closed, and both exited with code 0.
- **Open-Agent hang (fixed with that change).** `Open-Agent` read `opencode service start`
  through a pipe. The background service inherits that pipe, so the script waited until the
  service exited. Its output now goes to a temp file, read with `cmd /s /c` and correct quoting.
- **Parsing.** All eight `.ps1` files parse without errors in PowerShell 5.1 and are ASCII-only.

## Notes on the benchmark numbers

- The llama.cpp vs Strata table compares **different quantizations**: llama.cpp ran UD-Q4_K_M
  from Docker's store, and Strata ran UD-Q4_K_XL from its own store. Read it as "this engine with
  this file on this PC", not as a like-for-like engine comparison.
- Tune / Optimize / Refine use the server's own timings (`timings.prompt_per_second`,
  `predicted_per_second`, `ignore_eos`, 192 or 256 tokens). `Bench-OpenAI.ps1` times on the client
  side (time to first token, then tokens per second). The two sets of numbers are close but not
  identical.
- Free RAM shifts results a lot on a 32 GB machine. Chrome open vs closed changed llama.cpp from
  63 to 53 tok/s and Strata from 81 to 59 tok/s. The run notes say which state each number was
  taken in.
- Run-to-run noise measured by Refine: about 2-3%. Differences smaller than that are not
  meaningful.
