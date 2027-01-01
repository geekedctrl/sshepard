# Shared SSH terminals, one hidden worker per host. The agent and the user type into the same shell.
#   bridge.ps1 run <host> '<command>' [-Why '<reason>'] [-Timeout 100]   run a command and print its result
#   bridge.ps1 project [title|add|note '<text>' | done|now|todo|remove <n>]   the shared plan
# Hosts are the Host entries of ~/.ssh/config. Risky commands (sudo, rm, reboot ...) wait for the user to approve in the page.
#   bridge.ps1 ask <host> '<command>'                  put a command in the terminal for the user to run
#   bridge.ps1 wait <host> [-Timeout 100]              wait for the result of the last run or ask
#   bridge.ps1 open <host> | close <host> | list
#   bridge.ps1 ui [-Port 8722] [-Tailnet] [-NoBrowser]  web page with the terminals, opened with a one-time key;
#                                                      -Tailnet also lets your own Tailscale devices in (tailscale serve --bg --http=8723 http://127.0.0.1:8722)
#                                                      -NoBrowser starts the server without opening the page; run ui again to open it
# Exit codes: the command's own, or 3 = the user must type something, 124 = timeout, 255 = bridge problem.
# Use single quotes around the command, or PowerShell expands $VAR locally.
# Runs in Windows PowerShell 5.1 too; only the worker needs pwsh 7.
param(
    [Parameter(Position = 0)][ValidateSet('run', 'ask', 'wait', 'open', 'close', 'list', 'ui', 'project', 'worker')][string]$Action = 'list',
    [Parameter(Position = 1)][string]$HostName,
    [Parameter(Position = 2)][string]$Command,
    [int]$Timeout = 100,
    [int]$Idle = 900,
    [int]$Port = 8722,
    [int]$Cols = 100,
    [int]$Rows = 32,
    [string]$Why,
    [switch]$Tailnet,
    [switch]$NoBrowser
)
$ErrorActionPreference = 'Stop'
# The page needs pwsh 7; the Windows PowerShell 5.1 that started this hands the same command over.
if ($Action -eq 'ui' -and $PSVersionTable.PSVersion.Major -lt 7) {
    $pwshArgs = @('-NoProfile', '-File', $PSCommandPath, 'ui', '-Port', $Port)
    if ($Tailnet) { $pwshArgs += '-Tailnet' }
    if ($NoBrowser) { $pwshArgs += '-NoBrowser' }
    & pwsh @pwshArgs
    exit $LASTEXITCODE
}
# Only plain names from the ssh config, so a host argument cannot become an ssh option or a file path.
function Get-Hosts($file) {
    @(Get-Content $file -ErrorAction SilentlyContinue |
        Where-Object { $_ -match '^\s*Host\s+(.+)$' } | ForEach-Object { $Matches[1] -split '\s+' } |
        Where-Object { $_ -match '^[A-Za-z0-9][A-Za-z0-9._-]*$' } | Select-Object -Unique)
}
$hosts = @(Get-Hosts "$HOME\.ssh\config")
$dir = "$env:TEMP\obs-bridge"
$utf8 = [Text.UTF8Encoding]::new($false)
New-Item -ItemType Directory -Force $dir | Out-Null
$projectFile = "$HOME\.obs-bridge\project.json"

if ($Action -notin 'list', 'ui', 'project' -and $HostName -cnotin $hosts) { "unknown host. Use one of: $($hosts -join ', ')"; exit 2 }

function Read-Json($path) {
    foreach ($try in 1..5) {
        if (-not (Test-Path $path)) { return }
        try { return [IO.File]::ReadAllText($path) | ConvertFrom-Json } catch { Start-Sleep -Milliseconds 30 }   # being replaced
    }
}
function New-Hex {
    $b = [byte[]]::new(32)
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    -join ($b | ForEach-Object { $_.ToString('x2') })
}
function Get-Hash($text) {
    -join ([Security.Cryptography.SHA256]::Create().ComputeHash($utf8.GetBytes("$text")) | ForEach-Object { $_.ToString('x2') })
}
function Test-Key($key) {
    if (-not (Test-Path "$dir\ui.keyhash")) { return $false }
    (Get-Hash "$key") -ceq [IO.File]::ReadAllText("$dir\ui.keyhash").Trim()
}
function Get-Worker($name) {
    $state = Read-Json "$dir\$name.state"
    if (-not $state) { return }
    $p = Get-Process -Id $state.pid -ErrorAction SilentlyContinue
    if ($p -and $p.StartTime.Ticks -eq [long]$state.start) { $state }   # start time guards against a reused PID
}
function Get-Project {
    $p = Read-Json $projectFile
    if ($p) { $p } else { [pscustomobject]@{ title = ''; note = ''; steps = @() } }
}
function Set-Project($verb, $value, $who) {
    if ((Test-Path $projectFile) -and -not (Read-Json $projectFile)) { return }   # unreadable: do not overwrite the plan
    $p = Get-Project; $steps = @($p.steps); $n = 0
    $inRange = [int]::TryParse($value, [ref]$n) -and $n -ge 1 -and $n -le $steps.Count
    if ($verb -in 'title', 'note') { $p.$verb = "$value" }
    elseif ($verb -eq 'add' -and $value) { $steps += [pscustomobject]@{ text = "$value"; who = $who; state = 'todo' } }
    elseif ($verb -in 'done', 'now', 'todo' -and $inRange) { $steps[$n - 1].state = $verb }
    elseif ($verb -eq 'remove' -and $inRange) { $steps = @(for ($i = 0; $i -lt $steps.Count; $i++) { if ($i -ne $n - 1) { $steps[$i] } }) }
    else { return }
    $p.steps = $steps
    New-Item -ItemType Directory -Force (Split-Path $projectFile) | Out-Null
    [IO.File]::WriteAllText($projectFile, (ConvertTo-Json $p -Depth 4), $utf8)
}
# What the user typed in the page's note box, handed to the agent once.
function Show-Notes($name) {
    $taken = "$dir\$name.note.$PID.taken"
    try { [IO.File]::Move("$dir\$name.note", $taken) } catch { return }
    "note from the user: $([IO.File]::ReadAllText($taken, $utf8).Trim() -replace '(?im)^(\s*)(note from the user:|\[end of user note\])', '$1(quoted) $2')"
    '[end of user note]'
    Remove-Item $taken
}
function ConvertTo-Wire($obj) { [Convert]::ToBase64String($utf8.GetBytes(($obj | ConvertTo-Json -Compress -Depth 5))) }
function ConvertFrom-Wire($text) { $utf8.GetString([Convert]::FromBase64String($text)) | ConvertFrom-Json }
function Start-Bridge($name) {
    # No -Redirect here: the worker must not inherit the caller's output handles.
    Start-Process pwsh -WindowStyle Hidden -ArgumentList '-NoProfile', '-File', "`"$PSCommandPath`"", 'worker', $name, '-Idle', $Idle, '-Cols', $Cols, '-Rows', $Rows
}
function Send-Request($name, $request) {
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', "obsbridge-$env:USERNAME-$name", 'InOut')
    try {
        $pipe.Connect(3000)
        $writer = [IO.StreamWriter]::new($pipe, $utf8); $writer.AutoFlush = $true
        $writer.WriteLine((ConvertTo-Wire $request))
        ConvertFrom-Wire ([IO.StreamReader]::new($pipe, $utf8).ReadLine())
    } catch { [pscustomobject]@{ error = "bridge not responding: $($_.Exception.Message)" } }
    finally { $pipe.Dispose() }
}
function Get-LogTail($name) {
    if (-not (Test-Path "$dir\$name.log")) { return }
    ((Get-Content "$dir\$name.log" -Tail 8 -Encoding UTF8) -join "`n") -replace '\x1b\][^\x07]*\x07|\x1b\[[0-9;?]*[ -/]*[@-~]'
}
# Opens the shell if needed and waits until the remote side answers.
function Connect-Bridge($name) {
    $new = -not (Get-Worker $name)
    if ($new) { Start-Bridge $name }
    $end = (Get-Date).AddSeconds(30); $seen = $false
    while ((Get-Date) -lt $end) {
        $state = Get-Worker $name
        if ($state.conn -eq 'open') { if ($new) { Write-Host "[new shell on $name]" }; return }
        if ($state) { $seen = $true } elseif ($seen) { break }
        Start-Sleep -Milliseconds 200
    }
    Write-Host "could not open a shell on $name"; Write-Host (Get-LogTail $name)
    exit 255
}
function Wait-Result($name, $after, [switch]$StopAtPrompt) {
    $end = (Get-Date).AddSeconds($Timeout)
    while ($true) {
        $result = Read-Json "$dir\$name.result"
        if ($result -and $result.seq -gt $after) {
            Show-Notes $name
            if ($result.cmd) { "`$ $($result.cmd)" }
            $result.out -replace '(?im)^(\s*)(note from the user:|\[end of user note\])', '$1(printed by the command) $2'
            if ($result.exit) { "[exit $($result.exit)]" }
            exit $result.exit
        }
        $state = Get-Worker $name
        if (-not $state) { 'the shell ended'; Get-LogTail $name; exit 255 }
        if ($StopAtPrompt -and $state.needs) {
            Show-Notes $name
            "needs you: $($state.needs)"
            "Ask the user to type it in the terminal page (bridge.ps1 ui). Never ask for it in chat. Then run: bridge.ps1 wait $name"
            exit 3
        }
        if ((Get-Date) -gt $end -and $state.pending) { "waiting for the user to approve it in the page. Run: bridge.ps1 wait $name"; exit 124 }
        if ((Get-Date) -gt $end) { "not finished after $Timeout s. Run: bridge.ps1 wait $name"; exit 124 }
        Start-Sleep -Milliseconds 200
    }
}

if ($Action -eq 'project') {
    if ($HostName) { Set-Project $HostName $Command 'Agent' }
    $p = Get-Project; $i = 0
    "project: $($p.title)"
    foreach ($step in @($p.steps)) { $i++; "$i. [$($step.state)] $($step.text) ($($step.who))" }
    if ($p.note) { "shared note: $($p.note)" }
    exit
}

if ($Action -eq 'list') {
    foreach ($h in $hosts) { if (Get-Worker $h) { "$h open" } }
    exit
}

if ($Action -eq 'close') {
    $state = Get-Worker $HostName
    if (-not $state) { "$HostName was not open"; exit }
    taskkill /PID $state.pid /T /F | Out-Null
    Remove-Item "$dir\$HostName.state" -ErrorAction SilentlyContinue
    Add-Content "$dir\$HostName.log" "`r`n[closed]"
    "$HostName closed (a command still running on the host may continue)"
    exit
}

if ($Action -eq 'open') {
    if (Get-Worker $HostName) { "$HostName is already open" } else { Start-Bridge $HostName; "$HostName opening" }
    exit
}

if ($Action -in 'run', 'ask') {
    if (-not $Command) { 'no command given'; exit 2 }
    Connect-Bridge $HostName
    $reply = Send-Request $HostName @{ op = $Action; data = $Command; why = $Why }
    if ($reply.error) { $reply.error; exit 255 }
    if ($Action -eq 'ask') {
        Show-Notes $HostName
        "The command is in the $HostName terminal, not run yet. Ask the user to check it and press Enter. Then run: bridge.ps1 wait $HostName"
        exit
    }
    Wait-Result $HostName $reply.seq -StopAtPrompt
}

if ($Action -eq 'wait') {
    $state = Get-Worker $HostName
    if (-not $state) { "$HostName is not open"; exit 255 }
    Wait-Result $HostName $state.waitAfter
}

if ($Action -eq 'worker') {
    # One server instance, so a second worker for the same host fails here and exits.
    $server = [IO.Pipes.NamedPipeServerStream]::new("obsbridge-$env:USERNAME-$HostName", 'InOut', 1, 'Byte', 'Asynchronous, CurrentUserOnly')
    $state = [ordered]@{ pid = $PID; start = "$((Get-Process -Id $PID).StartTime.Ticks)"; conn = 'connecting'; paused = $false
        running = $null; needs = $null; pending = $null; waitAfter = 0; history = @(); cols = $Cols; rows = $Rows; cwd = $null }
    function Save-State {
        $tmp = "$dir\$HostName.state.tmp"
        [IO.File]::WriteAllText($tmp, ($state | ConvertTo-Json -Compress -Depth 4), $utf8)
        try { [IO.File]::Move($tmp, "$dir\$HostName.state", $true) } catch { $script:dirtyState = $true }   # a reader holds it; retry
    }
    Remove-Item "$dir\$HostName.result" -ErrorAction SilentlyContinue
    Remove-Item "$dir\$HostName.session" -ErrorAction SilentlyContinue
    Remove-Item "$dir\$HostName.fail" -ErrorAction SilentlyContinue
    $log = [IO.FileStream]::new("$dir\$HostName.log", 'Create', 'Write', 'ReadWrite')
    Save-State

    # Bash reports the start (with the command) and end (with the exit code) of every command in invisible
    # OSC codes. The random id stops remote output from faking them.
    $id = [guid]::NewGuid().ToString('N')
    $rc = @'
rm -f "$BASH_SOURCE"
[ -f ~/.bashrc ] && . ~/.bashrc
set +H
unset HISTFILE
HISTCONTROL=
stty cols @COLS@ rows @ROWS@
export PAGER=cat GIT_PAGER=cat SYSTEMD_PAGER=cat
__bs() { printf '\033]7777;@ID@;S;%s\007' "$(HISTTIMEFORMAT= history 1 | base64 | tr -d '\n')"; }
PS0='$(__bs)'
PS1='\u@\h:\w\$ '
PS2=$'\001\033]7777;@ID@;C;\007\002> '
unset PROMPT_COMMAND
__pc() { __st=$?; printf '\033]7777;@ID@;D;%s\007' "$(printf %s "$PWD" | base64 | tr -d '\012')"; printf '\033]7777;@ID@;E;%s\007' "$__st"; }
PROMPT_COMMAND=__pc
'@ -replace '@ID@', $id -replace '@COLS@', $Cols -replace '@ROWS@', $Rows -replace "`r"
    $b64 = [Convert]::ToBase64String($utf8.GetBytes($rc + "`n"))

    $psi = [Diagnostics.ProcessStartInfo]::new("$env:SystemRoot\System32\OpenSSH\ssh.exe")
    '-T', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3', $HostName,
    "f=`$(mktemp) && echo $b64 | base64 -d > `$f && TERM=xterm-256color exec script -qfc `"bash --rcfile `$f -i`" /dev/null" |
        ForEach-Object { $psi.ArgumentList.Add($_) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $psi.RedirectStandardOutput = $psi.RedirectStandardError = $true
    $psi.StandardInputEncoding = $psi.StandardErrorEncoding = $utf8
    $ssh = [Diagnostics.Process]::Start($psi)
    $errors = $ssh.StandardError.ReadToEndAsync()

    $bytes = [byte[]]::new(16384); $chars = [char[]]::new(16386)
    $decoder = $utf8.GetDecoder()
    $read = $ssh.StandardOutput.BaseStream.ReadAsync($bytes, 0, $bytes.Length)
    $connect = $server.WaitForConnectionAsync()
    $text = ''                                    # decoded output not yet scanned for codes
    $output = [Text.StringBuilder]::new()         # output of the current command
    $recent = ''; $agentWhy = $null; $agentCmd = $null; $askCmd = $null; $current = $null; $halfTyped = $false; $seq = 0
    $lastOutput = $lastUse = Get-Date
    $mark = [regex]"\x1b\]7777;$id;([SECD]);([^\x07]*)\x07"

    function Get-Clean($s) {
        $s = $s -replace '\x1b\][^\x07]*\x07|\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b[()][0-9A-Za-z]|\x1b[=>78]' -replace "`r+`n", "`n"
        $s = $s -replace '(?m)^[^\n]*\r(?=[^\n])'          # progress bars: keep what is left on screen
        while ($s -match '[^\n\x08]\x08') { $s = $s -replace '[^\n\x08]\x08' }
        $s -replace '[\x00-\x08\x0b-\x1f]'
    }
    function Add-Session($by, $cmd, $why, $code, $approved, $rejected, $out) {
        $line = [ordered]@{ time = [DateTime]::UtcNow.ToString('o'); by = $by; cmd = $cmd; why = $why; exit = $code
            approved = [bool]$approved; rejected = [bool]$rejected; out = "$out".Substring(0, [Math]::Min(4000, "$out".Length)) }
        try { [IO.File]::AppendAllText("$dir\$HostName.session", ((ConvertTo-Json -Compress -InputObject $line) + "`n"), $utf8) } catch {}   # a lost report line beats a lost shell
    }
    function Write-Result($code, $cmd, $out) {
        [IO.File]::WriteAllText("$dir\$HostName.result.tmp", (@{ seq = $seq; exit = $code; cmd = $cmd; out = $out } | ConvertTo-Json -Compress), $utf8)
        try { [IO.File]::Move("$dir\$HostName.result.tmp", "$dir\$HostName.result", $true) } catch { Start-Sleep -Milliseconds 100; [IO.File]::Move("$dir\$HostName.result.tmp", "$dir\$HostName.result", $true) }
    }
    function Stop-Pending($code, $text, [switch]$Rejected) {
        $p = $state.pending; $state.pending = $null; $script:seq++
        $state.history = @($state.history + @{ seq = $seq; by = 'agent'; cmd = $p.cmd; why = $p.why; exit = $code; rejected = [bool]$Rejected } | Select-Object -Last 40)
        Write-Result $code $null $text
        Add-Session 'agent' $p.cmd $p.why $code $false $Rejected $text
        Save-State
    }
    # shortcut: catches common mistakes, not a determined program (aliases, scripts and encodings get past it).
    function Get-Risk($command) {
        $risky = '(?im)(?:^|[;&|({`]|\$\(|\b(?:xargs|then|do|nohup|time)\b|\s-exec|\belse|\b(?:ba|da|z)?sh\s+(?:-\w+\s+)*-\w*c\s+["''])\s*(?:\w+=\S*\s+)*(?:(?:env|nice|command|exec|timeout|stdbuf)\s+(?:(?:-\S+|\d\S*|\w+=\S*)\s+)*)*\\?(?:/\S*/)?(sudo|su|doas|rm|rmdir|shred|reboot|shutdown|poweroff|halt|mkfs[.\w]*|dd|kill|pkill|killall|truncate|systemctl\s+(?:-\S+\s+)*(?:stop|restart|reload|disable|mask)|apt(?:-get)?\s+(?:-\S+\s+)*(?:remove|purge|upgrade|dist-upgrade)|docker\s+(?:rm|rmi|system\s+prune)|git\s+(?:reset\s+--hard|clean|push\s[^\n]*(?:-f\b|--force)))(?![\w-])|\bfind\b[^\n;|&]*\s(-delete)\b'
        if ($command -match $risky) { "$($Matches[1])$($Matches[2])" }
    }
    function Start-Agent($raw, $why, $approved) {
        $command = $raw -replace "`r" -replace '[\x00-\x08\x0b-\x1f\x7f]'
        # Braces make several lines report as one command.
        if ($command.Contains("`n")) { $command = "{ $command`n}" }
        $state.waitAfter = $seq
        $script:agentCmd = $raw; $script:agentWhy = $why; $script:agentApproved = [bool]$approved
        [void]$output.Clear()
        # Only the page's copy gets the reason line: tag the command as the agent's and repeat the prompt under it.
        $mark = "`e]7778;agent`a"
        if ($why) {
            $prompt = ($recent -replace '\x1b\][^\x07]*\x07' -split "`n")[-1]
            $mark = "`r`e[K`e[90m$why`e[0m`r`n$mark$prompt"
        }
        $b = $utf8.GetBytes($mark); $log.Write($b, 0, $b.Length); $log.Flush()
        Send-Keys "`e[200~$command`e[201~`r"
        $state.running = @{ by = 'agent'; cmd = $raw; why = $why; since = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
        Save-State
    }
    function Complete-Command($code) {
        $out = (Get-Clean $output.ToString()).TrimEnd("`n")
        if ($out.Length -gt 8000) {
            [IO.File]::WriteAllText("$dir\$HostName.out", $out, $utf8)
            $out = $out.Substring(0, 4000) + "`n... $($out.Length - 8000) characters cut, full output in $dir\$HostName.out ...`n" + $out.Substring($out.Length - 4000)
        }
        $script:seq++
        $state.history = @($state.history + @{ seq = $seq; by = $current.by; cmd = $current.cmd; why = $current.why; exit = $code } | Select-Object -Last 40)
        if ($current.tracked) { Write-Result $code $(if ($current.by -eq 'you') { $current.cmd }) $out }
        Add-Session $current.by $current.cmd $current.why $code ($current.by -eq 'agent' -and $agentApproved) $false $out
        $script:current = $null; $script:agentCmd = $null; $script:agentApproved = $false
        $state.running = $null; $state.needs = $null
        [void]$output.Clear()
        Save-State
    }
    function Send-Keys($s) {
        $b = $utf8.GetBytes($s)
        $ssh.StandardInput.BaseStream.Write($b, 0, $b.Length)
        $ssh.StandardInput.BaseStream.Flush()
    }
    function Invoke-Request($req) {
        $script:lastUse = Get-Date
        if ($req.op -in 'input', 'approve', 'reject', 'pause' -and -not (Test-Key $req.key)) { return @{ error = 'not authorized' } }
        if ($req.op -eq 'input') {
            # Keystrokes are never logged: they can be passwords.
            Send-Keys $req.data
            if (-not $current -and $req.data -notmatch '^\x1b\[[0-9;?>]*[cRnt]$') { $script:halfTyped = $req.data -notmatch '[\r\x03\x15]$' }
            if ($req.data -match '[\x03\x15]') { $script:askCmd = $null }   # the user threw the line away
            $script:lastOutput = Get-Date
            if ($state.needs) { $state.needs = $null; Save-State }
            return @{ ok = $true }
        }
        if ($req.op -eq 'pause') { $state.paused = [bool]$req.data; Save-State; return @{ ok = $true } }
        if ($req.op -eq 'approve' -or $req.op -eq 'reject') {
            if (-not $state.pending) { return @{ error = 'nothing is waiting for approval' } }
            # The page names the command it showed, so a late click cannot decide a newer one.
            $shown, $reason = "$($req.data)" -split "`n", 2
            if ($shown -ne "$($state.pending.since)") { return @{ error = 'that request is gone. Check the command shown now.' } }
            if ($req.op -eq 'reject') {
                Stop-Pending 126 "the user rejected this command. Reason: $(if ($reason) { $reason } else { 'none given' })" -Rejected
                return @{ ok = $true }
            }
            if ($current -or $agentCmd -or $halfTyped) { return @{ error = 'the terminal is in use. Finish or clear your line first.' } }
            $p = $state.pending; $state.pending = $null
            Start-Agent $p.cmd $p.why $true
            return @{ ok = $true }
        }
        if ($state.paused) { return @{ error = 'the user paused the agent. Wait, or ask the user to resume.' } }
        if ($state.conn -ne 'open') { return @{ error = 'still connecting' } }
        if ($current -or $agentCmd) { return @{ error = "busy: a command is still running. Run: bridge.ps1 wait $HostName" } }
        if ($state.pending) { return @{ error = "busy: a command is waiting for approval. Run: bridge.ps1 wait $HostName" } }
        if ($halfTyped) { return @{ error = 'the user has a half-typed line in this terminal. Ask them to press Enter or Ctrl+C.' } }
        $why = "$($req.why)" -replace '[\x00-\x1f\x7f-\x9f]', ' '
        if ($why.Length -gt 200) { $why = $why.Substring(0, 200) }
        $state.waitAfter = $seq
        if ($req.op -eq 'ask') {
            $command = $req.data -replace "`r" -replace '[\x00-\x08\x0b-\x1f\x7f]'
            if ($command.Contains("`n")) { $command = "{ $command`n}" }
            $script:askCmd = $command
            $script:halfTyped = $true   # only the user may press Enter on it
            Send-Keys "`e[200~$command`e[201~"
        } else {
            $rule = if (Test-Path "$HOME\.obs-bridge\strict\$HostName") { 'every command' } else { Get-Risk $req.data }
            if ($rule) {
                $state.pending = @{ cmd = $req.data; why = $why; rule = $rule; since = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
            } else {
                Start-Agent $req.data $why $false
            }
        }
        Save-State
        @{ ok = $true; seq = $seq }
    }

    while ($true) {
        [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]($read, $connect), 200)

        if ($read.IsCompleted) {
            $count = $read.Result
            if ($count -eq 0) { break }
            $log.Write($bytes, 0, $count); $log.Flush()
            $text += [string]::new($chars, 0, $decoder.GetChars($bytes, 0, $count, $chars, 0))
            $lastOutput = Get-Date
            if ($state.needs) { $state.needs = $null; Save-State }
            $recent = $text.Substring([Math]::Max(0, $text.Length - 600))
            while ($m = $mark.Match($text)) {
                if (-not $m.Success) { break }
                $before = $text.Substring(0, $m.Index); $text = $text.Substring($m.Index + $m.Length)
                if ($current -or $agentCmd) { [void]$output.Append($before) }
                switch ($m.Groups[1].Value) {
                    'S' {
                        $line = ($utf8.GetString([Convert]::FromBase64String($m.Groups[2].Value)) -replace '^\s*\d+\*?\s+').TrimEnd()
                        $current = if ($agentCmd) { @{ by = 'agent'; cmd = $agentCmd; why = $agentWhy; tracked = $true } }
                                   else { @{ by = 'you'; cmd = $line; tracked = [bool]$askCmd } }
                        $askCmd = $null; $halfTyped = $false
                        [void]$output.Clear()
                        $state.running = @{ by = $current.by; cmd = $current.cmd; why = $current.why; since = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }; Save-State
                    }
                    'E' {
                        $halfTyped = $false
                        if ($state.conn -ne 'open') { $state.conn = 'open'; Save-State }
                        elseif ($current) { Complete-Command ([int]$m.Groups[2].Value) }
                        elseif ($agentCmd) {   # syntax error: no start code, so drop the echoed input line
                            $current = @{ by = 'agent'; cmd = $agentCmd; why = $agentWhy; tracked = $true }
                            $rest = $output.ToString() -replace '^[^\n]*\n'
                            [void]$output.Clear().Append($rest)
                            Complete-Command ([int]$m.Groups[2].Value)
                        }
                    }
                    'D' { $state.cwd = $utf8.GetString([Convert]::FromBase64String($m.Groups[2].Value)); Save-State }
                    'C' {
                        if ($agentCmd -and -not $current) {
                            Send-Keys ([string][char]3)
                            $current = @{ by = 'agent'; cmd = $agentCmd; why = $agentWhy; tracked = $true }
                            [void]$output.Clear().Append('incomplete command: check quotes and brackets')
                            Complete-Command 2
                        }
                    }
                }
            }
            # Keep back only what could be the start of a code split between two reads.
            $esc = $text.LastIndexOf([char]27)
            $keep = if ($esc -ge 0 -and $text.Length - $esc -lt 8000 -and $text.IndexOf([char]7, $esc) -lt 0) { $esc } else { $text.Length }
            if ($current -or $agentCmd) { [void]$output.Append($text.Substring(0, $keep)) }
            $text = $text.Substring($keep)
            # shortcut: output of one command stays in memory up to 2 MB; the middle is dropped beyond that.
            if ($output.Length -gt 2MB) { [void]$output.Remove(4000, $output.Length - 1MB) }
            $read = $ssh.StandardOutput.BaseStream.ReadAsync($bytes, 0, $bytes.Length)
        }

        if ($connect.IsCompleted) {
            try {
                $request = [IO.StreamReader]::new($server, $utf8, $false, 1024, $true).ReadLine()
                if ($request) {
                    $reply = Invoke-Request (ConvertFrom-Wire $request)
                    $w = [IO.StreamWriter]::new($server, $utf8, 1024, $true)
                    $w.WriteLine((ConvertTo-Wire $reply)); $w.Dispose()
                    $server.WaitForPipeDrain()
                }
            } catch {}   # the caller may be gone; the shell stays
            $server.Disconnect()
            $connect = $server.WaitForConnectionAsync()
        }

        # A quiet command whose last line looks like a question needs the user.
        if ($current -and -not $state.needs -and ((Get-Date) - $lastOutput).TotalMilliseconds -gt 1200) {
            $from = [Math]::Max(0, $output.Length - 2000)
            $tail = (Get-Clean $output.ToString($from, $output.Length - $from)) -split "`n" | Select-Object -Last 1
            if ($tail -match '(?i)(password|passphrase|passcode|verification code|\bPIN\b|\[y/n\]|\(yes/no|continue\?)[^\n]{0,80}$|[:?]\s*$') {
                $state.needs = $tail.Trim(); Save-State
            }
        }
        if ($dirtyState) { $dirtyState = $false; Save-State }
        if (-not $current -and -not $agentCmd -and -not $state.pending -and ((Get-Date) - $lastUse).TotalSeconds -gt $Idle -and ((Get-Date) - $lastOutput).TotalSeconds -gt $Idle) { break }
    }

    if ($current -or $agentCmd) {
        if (-not $current) { $current = @{ by = 'agent'; cmd = $agentCmd; why = $agentWhy; tracked = $true } }
        [void]$output.Append("`n[shell ended]")
        Complete-Command 255
    }
    if ($state.pending) { Stop-Pending 255 'the shell ended before the command was approved' }
    if (-not $ssh.HasExited) { [void]$ssh.WaitForExit(2000) }   # stdout can close a moment before ssh exits
    $why = if ($ssh.HasExited -and $errors.Wait(2000)) { $errors.Result.Trim() }
    # The page shows this in place of the terminal when the shell never got past the connect.
    if ($state.conn -ne 'open') { [IO.File]::WriteAllText("$dir\$HostName.fail", $(if ($why) { $why } else { 'ssh ended without a message.' }), $utf8) }
    $end =$utf8.GetBytes("`r`n$why`r`n[shell ended]`r`n")
    $log.Write($end, 0, $end.Length); $log.Dispose()
    if (-not $ssh.HasExited) { $ssh.Kill($true) }
    Remove-Item "$dir\$HostName.state" -ErrorAction SilentlyContinue
    exit
}

# ui
. "$PSScriptRoot\extras.ps1"
. "$PSScriptRoot\addhost.ps1"
$web = "$PSScriptRoot\web"
# The key is saved (DPAPI, this Windows user only) so a browser that has it stays unlocked after restarts.
# A new browser still gets it through a one-time link (see Open-Page).
$keyFile = "$HOME\.obs-bridge\ui.key"
$key = try { [Net.NetworkCredential]::new('', (ConvertTo-SecureString ([IO.File]::ReadAllText($keyFile).Trim()))).Password } catch {}
if ("$key" -notmatch '^[0-9a-fA-F]{16,}$') {   # quoted: an empty try result would skip the block
    $key = New-Hex
    New-Item -ItemType Directory -Force (Split-Path $keyFile) | Out-Null
    [IO.File]::WriteAllText($keyFile, (ConvertFrom-SecureString (ConvertTo-SecureString $key -AsPlainText -Force)), $utf8)
}
$tokens = @{}
function Open-Page {
    $t = New-Hex
    $tokens[$t] = (Get-Date).AddSeconds(60)
    Start-Process "http://localhost:$Port/auth?k=$t"
}
function Get-Locked { $utf8.GetBytes([IO.File]::ReadAllText("$web\locked.html", $utf8).Replace('{{SCRIPT}}', [Net.WebUtility]::HtmlEncode($PSCommandPath))) }
$origins = "http://localhost:$Port", "http://127.0.0.1:$Port"
$listener = [Net.HttpListener]::new()
foreach ($o in $origins) { $listener.Prefixes.Add("$o/") }
# The Host check stops a website that points its own name at 127.0.0.1 from reading the terminals.
$local = "localhost:$Port", "127.0.0.1:$Port"
$remote = @(); $login = $null
if ($Tailnet) {
    $ts = tailscale status --json | ConvertFrom-Json
    $login = $ts.User."$($ts.Self.UserID)".LoginName
    # Without a login, a request with no login header would match it.
    if (-not $login) { 'could not read your Tailscale login; not starting with -Tailnet'; exit 255 }
    $name = $ts.Self.DNSName.TrimEnd('.')
    # One port up: Serve and this listener cannot both hold the same port.
    $remote = "${name}:$($Port + 1)", "$($name.Split('.')[0]):$($Port + 1)"
    $origins += $remote | ForEach-Object { "http://$_" }
}
try { $listener.Start() } catch {
    try {
        Invoke-WebRequest -UseBasicParsing -Method Post -Headers @{ Origin = "http://localhost:$Port" } "http://localhost:$Port/unlock" | Out-Null
        'already running: opened the page in your browser'; exit 0
    } catch { "port $Port is in use"; exit 255 }
}
[IO.File]::WriteAllText("$dir\ui.keyhash", (Get-Hash $key), $utf8)
if (-not $NoBrowser) { Open-Page }
"open $($origins[0])"
if ($Tailnet) { "from your devices signed in as ${login}: http://$($remote[0])" }
'The key stops other programs from casually using the page. A program running as you can still get around it.'
if ($Tailnet) { 'Local programs can fake the Tailscale header, so -Tailnet trusts them too.' }
$types = @{ '/' = 'index.html', 'text/html'; '/xterm.js' = 'xterm.js', 'text/javascript'; '/xterm.css' = 'xterm.css', 'text/css' }
$list = $null; $project = $null; $listAt = [datetime]::MinValue
# Add host talks to servers for up to 30 s, so it runs in its own runspace. One request at a time keeps its scan memory safe.
$ahRun = [powershell]::Create()
[void]$ahRun.AddScript('param($f) . $f').AddArgument("$PSScriptRoot\addhost.ps1").Invoke(); $ahRun.Commands.Clear()
$ahQueue = [Collections.Queue]::new(); $ahJob = $null
function Step-AddHost {
    if ($script:ahJob -and $script:ahJob.handle.IsCompleted) {
        $job = $script:ahJob; $script:ahJob = $null
        try {
            try { $reply = $ahRun.EndInvoke($job.handle)[-1] } catch { $reply = @{ code = 500; body = "$($_.Exception.InnerException.Message)" } }
            $ahRun.Commands.Clear()
            if ($job.path -eq '/addhost/save' -and $reply.code -eq 200) { $script:hosts = @(Get-Hosts $sshConfig) }   # the new host is listed at once
            $bytes = $utf8.GetBytes([string]$reply.body)
            $job.rs.StatusCode = $reply.code
            $job.rs.ContentType = $(if ($reply.code -eq 200) { 'application/json' } else { 'text/plain' }) + '; charset=utf-8'
            $job.rs.OutputStream.Write($bytes, 0, $bytes.Length); $job.rs.Close()
        } catch {}   # the page went away
    }
    if (-not $script:ahJob -and $ahQueue.Count) {
        $job = $ahQueue.Dequeue()
        [void]$ahRun.AddCommand('Invoke-AddHost').AddArgument($job.path).AddArgument($job.raw)
        $job.handle = $ahRun.BeginInvoke(); $script:ahJob = $job
    }
}
while ($true) {
    $pending = $listener.GetContextAsync()
    while (-not $pending.Wait(100)) { Invoke-Pump; Step-AddHost }   # short waits let Ctrl+C through
    $ctx = $pending.Result
    Invoke-Pump; Step-AddHost
    try {
        $rq = $ctx.Request; $rs = $ctx.Response
        $rs.Headers.Add('Referrer-Policy', 'no-referrer')
        $rs.Headers.Add('Cache-Control', 'no-store')
        $rs.Headers.Add('Content-Security-Policy', "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src data:; frame-ancestors 'none'")
        $body = [byte[]]::new(0); $type = 'text/plain'
        $path = $rq.Url.AbsolutePath; $h = $rq.QueryString['h']
        # Tailscale Serve connects from this PC, sets the login header itself and drops any the client sends.
        $allowed = $rq.IsLocal -and ($rq.UserHostName -in $local -or ($rq.UserHostName -in $remote -and $rq.Headers['Tailscale-User-Login'] -eq $login))
        $cookieOk = @($rq.Cookies | Where-Object { $_.Name -ceq "obsk$Port" -and $_.Value -ceq $key }).Count -gt 0
        $authorized = $allowed -and ($cookieOk -or $rq.UserHostName -in $remote)
        if ($rq.HttpMethod -eq 'POST' -and $path -ne '/input') { $listAt = [datetime]::MinValue }   # show the change at once
        if (-not $allowed) { $rs.StatusCode = 403 }
        elseif ($path -eq '/auth') {
            $t = $rq.QueryString['k']
            if ($t -and $tokens[$t] -and $tokens[$t] -gt (Get-Date)) {
                $tokens.Remove($t)
                $rs.Headers.Add('Set-Cookie', "obsk$Port=$key; HttpOnly; SameSite=Strict; Path=/; Max-Age=31536000")
                $rs.StatusCode = 302; $rs.RedirectLocation = '/'
            } else { $rs.StatusCode = 401; $body = Get-Locked; $type = 'text/html' }
        }
        elseif ($path -eq '/unlock') {
            if ($rq.HttpMethod -ne 'POST' -or $rq.Headers['Origin'] -cnotin $origins) { $rs.StatusCode = 403 } else { Open-Page }
        }
        elseif (-not $authorized) {
            if ($path -eq '/') { $body = Get-Locked; $type = 'text/html' } else { $rs.StatusCode = 401 }
        }
        elseif ($types[$path]) {
            $content = [IO.File]::ReadAllText("$web\$($types[$path][0])", $utf8)
            $body = $utf8.GetBytes($content); $type = $types[$path][1]
        }
        elseif ($path -eq '/hosts') { $body = $utf8.GetBytes((ConvertTo-Json -InputObject $hosts -Compress)); $type = 'application/json' }
        elseif ($path -eq '/project' -and $rq.HttpMethod -eq 'POST' -and $rq.Headers['Origin'] -cin $origins) {
            Set-Project $rq.QueryString['op'] ([IO.StreamReader]::new($rq.InputStream, $utf8).ReadToEnd()) 'You'
        }
        elseif ($path -eq '/editconfig' -or $path -like '/addhost/*') {
            if ($rq.HttpMethod -ne 'POST' -or $rq.Headers['Origin'] -cnotin $origins) { $rs.StatusCode = 403 }
            else {
                $ahQueue.Enqueue(@{ path = $path; raw = [IO.StreamReader]::new($rq.InputStream, $utf8).ReadToEnd(); rs = $rs })
                continue   # answered by Step-AddHost when the work is done
            }
        }
        elseif ($h -cnotin $hosts) { $rs.StatusCode = 404 }
        elseif ($path -eq '/data') {
            # Checking every host is the slow part, so do it twice a second, not on every poll.
            if (((Get-Date) - $listAt).TotalMilliseconds -gt 500) {
                $list = @(foreach ($name in $hosts) {
                    $s = Get-Worker $name
                    @{ host = $name; state = $(if ($s) { $s.conn } else { 'closed' }); needs = [bool]($s.needs -or $s.pending); approve = [bool]$s.pending }
                })
                $project = Get-Project; $listAt = Get-Date
            }
            # Output goes as base64 bytes so a character split between two polls stays whole.
            $gen = ''; $chunk = ''; $off = [long]$rq.QueryString['off']
            if (Test-Path "$dir\$h.log") {
                $file = [IO.FileStream]::new("$dir\$h.log", 'Open', 'Read', 'ReadWrite')
                try {
                    $gen = "$((Get-Item "$dir\$h.log").CreationTimeUtc.Ticks)-$((Read-Json "$dir\$h.state").start)"
                    if ($rq.QueryString['gen'] -cne $gen -or $off -gt $file.Length) { $off = [Math]::Max(0, $file.Length - 200000) }
                    [void]$file.Seek($off, 'Begin')
                    $buffer = [byte[]]::new([Math]::Min(200000, $file.Length - $off))
                    $n = $file.Read($buffer, 0, $buffer.Length)
                    $chunk = [Convert]::ToBase64String($buffer, 0, $n); $off += $n
                } finally { $file.Dispose() }
            }
            $worker = Get-Worker $h
            $health = if ($rq.QueryString['health'] -eq '1' -and $worker.conn -eq 'open') { Get-Health $h }
            $payload = @{ hosts = $list; state = $worker; gen = $gen; off = $off; chunk = $chunk; script = $PSCommandPath; project = $project; noteWaiting = (Test-Path "$dir\$h.note")
                strict = [bool](Test-Path "$HOME\.obs-bridge\strict\$h"); health = $health; upload = (Get-Upload $h) }
            if (-not $worker -and (Test-Path "$dir\$h.fail")) { $payload.connectError = [IO.File]::ReadAllText("$dir\$h.fail", $utf8).Trim() }
            $json = $payload | ConvertTo-Json -Compress -Depth 5
            $body = $utf8.GetBytes($json); $type = 'application/json'
        }
        elseif ($path -eq '/report') {
            $lines = @()
            if (Test-Path "$dir\$h.session") { $sr = [IO.StreamReader]::new([IO.FileStream]::new("$dir\$h.session", 'Open', 'Read', 'ReadWrite'), $utf8); try { $lines = @($sr.ReadToEnd() -split "`n" | Where-Object { $_.Trim() }) } finally { $sr.Dispose() } }
            $body = $utf8.GetBytes('[' + ($lines -join ',') + ']'); $type = 'application/json'
        }
        elseif ($rq.HttpMethod -ne 'POST' -or $rq.Headers['Origin'] -cnotin $origins) { $rs.StatusCode = 403 }
        elseif ($path -eq '/strict') {
            $file = "$HOME\.obs-bridge\strict\$h"
            if ([IO.StreamReader]::new($rq.InputStream, $utf8).ReadToEnd() -eq '1') { New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null; [IO.File]::WriteAllText($file, '', $utf8) }
            else { Remove-Item $file -ErrorAction SilentlyContinue }
        }
        elseif ($path -eq '/upload') { Start-Upload $h $rq.QueryString['name'] $rq.QueryString['mode'] $rq $rs (Get-Worker $h).cwd; continue }
        elseif ($path -in '/open', '/close') {
            # A shell opened by hand waits an hour for an agent instead of 15 minutes.
            $size = @{ Cols = [Math]::Min(200, [Math]::Max(40, [int]$rq.QueryString['cols'])); Rows = [Math]::Min(60, [Math]::Max(20, [int]$rq.QueryString['rows'])) }
            $body = $utf8.GetBytes((& $PSCommandPath $path.Substring(1) $h -Idle 3600 @size) -join "`n")
        }
        elseif ($path -eq '/note') {
            $note = [IO.StreamReader]::new($rq.InputStream, $utf8).ReadToEnd()
            if ($note.Trim()) { [IO.File]::AppendAllText("$dir\$h.note", "$note`n", $utf8) }
        }
        elseif ($path -in '/input', '/pause', '/approve', '/reject') {
            $data = [IO.StreamReader]::new($rq.InputStream, $utf8).ReadToEnd()
            if ($path -eq '/pause') { $data = $data -eq '1' }
            $reply = Send-Request $h @{ op = $path.Substring(1); data = $data; key = $key }
            if ($reply.error) { $rs.StatusCode = 409; $body = $utf8.GetBytes($reply.error) }
        }
        else { $rs.StatusCode = 404 }
        $rs.ContentType = "$type; charset=utf-8"
        $rs.OutputStream.Write($body, 0, $body.Length)
        $rs.Close()
    } catch {
        "page request failed: $_"
        try { $ctx.Response.StatusCode = 500; $ctx.Response.Close() } catch {}
    }
}
