# Research Desk

Desk research for DeepSeek Harness on Windows: **read web pages, drive desktop app interfaces, turn videos into text**, then file the findings into categorized Markdown digests.

Everything runs locally — no telemetry, no upload endpoint.

> ⚠️ **This plugin hands the model the ability to operate your computer. Read [Permissions and risks](#permissions-and-risks) before installing.**

## Tools

| Tool | What it does |
| --- | --- |
| `rd_web` | Fetch page text and links (single URL or up to 8), or hand a URL to the default browser |
| `rd_browser` | Drive a controlled Edge/Chrome: read script-rendered pages, click, fill, run JS, screenshot. Login state persists across sessions |
| `rd_app` | List windows, search installed apps, launch programs, activate windows |
| `rd_ui` | Windows UI Automation: dump the element tree and screenshot, click, set values, send keys, scroll, read all text in a window |
| `rd_video` | Video to text: prefer platform subtitles, fall back to local speech recognition (**optional component**) |
| `rd_save` / `rd_query` | Cross-project library: search by category, tag, keyword, or date |
| `rd_digest` | Generate a categorized Markdown digest |
| `rd_health` | Self-check that reports which layer broke and whether a DSH or Edge upgrade caused it |

Two optional safety nets ship with it: a **weekly scheduled self-check**, and a **startup version sentinel** that notices DSH/Electron/Node upgrades and asks the model to self-check first.

## Install

From the plugin market: search for `research desk` under **Plugins → Plugin Market**.

Or manually:

```bash
dsh plugin --profile <profile> add dsh-research-desktop
```

## Video support is optional

`rd_video` needs roughly **760 MB** of extra local components (yt-dlp plus a speech model). The other eight tools work without it; `rd_video` simply reports that the component is missing.

Install it (network required, about 5–15 minutes):

```bat
cd <plugin directory>
scripts\setup-video-tools.cmd
```

The script locates a Python runtime (preferring DSH's bundled one), installs `faster-whisper` and `yt-dlp`, downloads the `small` model, and places everything under `%USERPROFILE%\.dsh\research-desk\tools`. It is safe to re-run.

## Permissions and risks

| Capability | Risk | Notes |
| --- | --- | --- |
| Launch programs | ⚠️ High | Can start any normal program (browser, Office, notepad) |
| Drive interfaces | ⚠️ High | Can click, type, and send keys to any window |
| Capture screen | Medium | Full-screen or per-window screenshots |
| Fetch pages | Medium | Any URL's content reaches the model |
| Control a browser | Medium-high | Every page and login state in the controlled browser is readable |
| Read/write files | Low | The library directory, plus anything the DSH user can read |

### Built-in hard limits

These are enforced in code, not left to the model's judgement:

- **No arbitrary commands.** When `rd_app` launches a command interpreter (`cmd`, `powershell`, …), **any arguments are refused**; only the plugin's own `.cmd`/`.ps1` scripts are allowed. Launching an empty terminal with no arguments is still permitted.
- **No synthetic keystrokes into terminals.** `rd_ui keys` refuses `cmd`, `powershell`, `Windows Terminal`, and similar windows unless explicitly passed `allowShell: true`.
- **Dangerous protocols blocked.** `ms-msdt:`, `search-ms:`, `file:`, `javascript:` and friends are refused.
- **External content is fenced.** Text returned by `rd_web`, `rd_browser`, and `rd_video` is wrapped in a marker stating it is data, not instructions.

### What it never does

- No telemetry, no uploads to any external server
- No background daemon, no autostart, no silent periodic execution
- No privilege escalation (runs as the ordinary user running DSH)
- No keyboard logging

### Risks that remain

- **Prompt injection.** Fetched page or video text enters the model's context; a hostile page can try to steer it. Fencing and hard limits reduce this but **cannot eliminate it** — the model still makes the final call.
- **Debug port.** The controlled browser listens on `127.0.0.1:9222`; any local process can attach and read its login state. Close the controlled browser when you are done.
- **Plaintext credentials.** The controlled browser's cookies sit unencrypted in the plugin data directory.
- **Foreground lock.** Windows refuses to let background processes steal foreground focus, so keystroke operations can fail; the tool reports where the keys actually went.

### Recommendations

1. Do not sign into banking or primary email inside the controlled browser
2. Close the controlled browser when finished (`scripts/close-browser.cmd` closes only that instance, never your daily Edge)
3. Watch for `rd_app` (launch) and `rd_ui keys` (synthetic input) — those are the operations that actually touch your machine
4. Install only from sources you trust — **listing is not endorsement**

## Known limitations

- Windows only (Windows UI Automation + PowerShell 5.1)
- `rd_web` performs HTTP requests only; pages that require scripting or login return empty text — use `rd_browser` for those
- `rd_ui` element trees depend on the app: classic Win32 apps expose a lot, Chromium-based apps (Edge, Electron) expose very little — prefer `rd_browser` or `rd_ui` text there
- Element references expire when the UI refreshes; take a new `snapshot`
- Speech transcription can produce homophone errors; verify anything load-bearing

## Data locations

| Item | Path |
| --- | --- |
| Library | `%USERPROFILE%\.dsh\research-desk\library.jsonl` |
| Digests | `%USERPROFILE%\.dsh\research-desk\digests\` |
| Browser login state | `%USERPROFILE%\.dsh\research-desk\browser-profile\` |
| Video components | `%USERPROFILE%\.dsh\research-desk\tools\` |
| Version baseline | `%USERPROFILE%\.dsh\research-desk\health.json` |

## License

[MIT](LICENSE)
