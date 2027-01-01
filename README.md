<p align="center"><img src="web/logo.svg" width="96" alt="sshepard logo"></p>

# sshepard

Shared SSH terminals. You and an AI agent type into the same shell on each host. A hidden worker keeps one shell per host open, and a local web page shows those shells.

[![sshepard in 29 seconds: you type the password, the agent never sees it. Click for the video with sound](video.gif)](video.mp4)

[Watch with sound](video.mp4)

![The agent asks to run rm, the user rejects it with a reason, and the folder stays](demo.gif)

## Install

```powershell
git clone https://github.com/geekedctrl/sshepard "$HOME\sshepard"
```

## Requirements

- Windows, with PowerShell 7 (`pwsh`). `bridge.ps1` runs in Windows PowerShell 5.1, but the worker and the page server need pwsh 7. The script switches to pwsh by itself for `ui`.
- OpenSSH client (`%SystemRoot%\System32\OpenSSH\ssh.exe`).
- On each host: `bash` and `script`. Optional: `df`, `awk`, `nvidia-smi` for the health strip.
- Key-based SSH login to each host. Hosts are the `Host` entries in `~/.ssh/config`. The bridge never types passwords.

## Start

```powershell
.\bridge.ps1 ui
```

The server opens your browser with a one-time link. The page then stores a key cookie on this PC, and the key is saved (encrypted for your Windows user) in `~/.obs-bridge/ui.key`, so `http://localhost:8722` keeps working in that browser after restarts. Delete that file and restart to make a new key. Use `-NoBrowser` to skip opening the browser, `-Port` to change the port (default 8722), and `-Tailnet` to let your own Tailscale devices in (see below).

To give an agent access, open the page and use "Copy agent prompt", then paste the prompt into the agent's chat.

## Add host

"Add host" at the bottom of the sidebar walks you through a new server: name and address (checked with a TCP connect), key choice, the server's fingerprint (you confirm it), a one-time password window if the key is not on the server yet, a key test, and the entry in `~/.ssh/config`. The page never asks for the password. A visible console window takes it, and the key goes onto the server from there.

- The key is `~/.ssh/id_ed25519` (created only if missing) or a new `~/.ssh/id_ed25519_<name>`. Existing keys are never overwritten.
- Trusted host keys are appended to `~/.ssh/known_hosts`. The config is only appended to, after a backup `config.bak-<time>`.
- "Edit host" in a connection error card opens `~/.ssh/config` in Notepad.

## MCP server

`mcp.ps1` gives an agent the bridge as tools: `hosts`, `run`, `run_many` (one command on several hosts at once), `ask`, `wait`, `close`. It calls `bridge.ps1`, so risky commands still wait for your approval. Add it to Claude Code once:

```powershell
claude mcp add --scope user sshepard -- pwsh -NoProfile -File "$HOME\sshepard\mcp.ps1"
```

Other MCP clients: run `pwsh -NoProfile -File <path>\mcp.ps1` as a stdio server. It handles one call at a time.

## CLI

The full list is in the header comment of `bridge.ps1`. Short form:

```
bridge.ps1 run <host> '<command>' [-Why '<reason>'] [-Timeout 100]
bridge.ps1 ask <host> '<command>'     put a command in the terminal for you to run
bridge.ps1 wait <host> [-Timeout 100]
bridge.ps1 open <host> | close <host> | list
bridge.ps1 project [title | add | note '<text>' | done | now | todo | remove <n>]
bridge.ps1 ui [-Port 8722] [-Tailnet] [-NoBrowser]
```

Exit codes: the command's own code, or 3 (you must type something), 124 (timeout), 255 (bridge problem).

## Features

1. Stop button: sends Ctrl+C to the shell. A program that ignores it keeps running.
2. Health strip: disk, memory and GPU use of the current host, with "checked N s ago".
3. Search in output: Ctrl+Shift+F. Enter goes to older matches, Shift+Enter to newer.
4. Approval with the keyboard: a risky command waits for you. Approve with the mouse, or with Ctrl+Shift+Enter while the approval box is visible.
5. Approve every command on one host: the menu switch, per host. Strict mode asks before each command on that host. The switch is stored as a file under `~/.obs-bridge/strict`.
6. Current folder: the shell reports its folder, and the page shows it.
7. Session report: Save session report from the menu writes Markdown. Command output is left out unless you switch it on.
8. File drop: drag a file onto the page, or use Upload a file in the menu. The file goes to the folder your shell is in. Limit 500 MB per file. A file with the same name asks you to keep both or replace it.
9. Access key: the page needs a key cookie and is locked until you open it from the terminal. The limits are listed below.

## What it does not protect against

- Approval catches mistakes only. It is not a security boundary.
- A program running as you can read the saved key (`~/.obs-bridge/ui.key`) and change the key hash (`%TEMP%\obs-bridge\ui.keyhash`), the pipe and the strict files, so it can get past the key.
- A command can be written to get past the approval rules.
- `-Tailnet` trusts a Tailscale header that a local program can fake.
- Logs and session files in `%TEMP%\obs-bridge` can hold secrets, such as passwords or keys that appear in command output.

## Third-party code

`web/xterm.js` and `web/xterm.css` come from xterm.js under the MIT license. The license text is in `web/xterm.LICENSE`.

## License

MIT. See [LICENSE](LICENSE). xterm.js keeps its own license in [web/xterm.LICENSE](web/xterm.LICENSE).
