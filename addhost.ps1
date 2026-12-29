# Add host from the page: name and address check, key choice, host key trust, the key test, and the ssh config block.
# Dot-sourced by the ui section of bridge.ps1. Run as a script with -ahMode password, it is the console window that takes
# the server password once.
param(
    [string]$ahMode,
    [string]$ahName,
    [string]$ahAddress,
    [string]$ahUser,
    [string]$ahPort,
    [string]$ahKey
)
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
# The ssh files. Tests override these after dot-sourcing this file.
$sshConfig = "$HOME\.ssh\config"
$knownHosts = "$HOME\.ssh\known_hosts"
$sshDir = "$env:SystemRoot\System32\OpenSSH"
$addhostScript = "$PSScriptRoot\addhost.ps1"
$script:scans = @{}   # name -> address, port, line, fingerprint. Only the scan fills it; the page never sends a key line.
$script:made = @{}    # key paths this server made, so Back and Next can retry a 'new' key

function Test-AhName($v) { "$v" -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z' }
function Test-AhAddress($v) { "$v" -cmatch '^[A-Za-z0-9][A-Za-z0-9.:-]{0,253}\z' }
function Test-AhUser($v) { "$v" -cmatch '^[A-Za-z_][A-Za-z0-9_.-]{0,31}\z' }
function Test-AhPort($v) { $n = 0; [int]::TryParse("$v", [ref]$n) -and $n -ge 1 -and $n -le 65535 }
function Get-AhConfigHosts { @(Get-Content $sshConfig -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\s*Host\s+(.+)$' } | ForEach-Object { $Matches[1] -split '\s+' } | Where-Object { $_ }) }
function Get-AhKeyPath($choice, $name) { if ($choice -eq 'existing') { "$HOME\.ssh\id_ed25519" } else { "$HOME\.ssh\id_ed25519_$name" } }

# Returns the first problem as a plain sentence, or nothing. Runs on every route.
function Get-AhError($req) {
    if (-not (Test-AhName $req.name)) { return 'The name can use letters, numbers, dot, dash and underscore, and must start with a letter or number.' }
    if (Get-AhConfigHosts | Where-Object { $_ -ieq "$($req.name)" }) { return "$($req.name) is already in your SSH config." }
    if (-not (Test-AhAddress $req.address)) { return 'The address must be a host name or an IP address.' }
    if (-not (Test-AhUser $req.user)) { return 'The user name can use letters, numbers, dot, dash and underscore.' }
    if (-not (Test-AhPort $req.port)) { return 'The SSH port must be a number from 1 to 65535.' }
    if ($req.keyChoice -notin 'existing', 'new') { return 'Choose how this PC proves who it is.' }
    $null
}
# Runs a program with arguments as a list (no shell), reads its output async, and kills it on timeout.
function Invoke-AhProcess($exe, $argv, $stdin, $seconds) {
    $psi = [Diagnostics.ProcessStartInfo]::new($exe)
    foreach ($a in $argv) { $psi.ArgumentList.Add([string]$a) }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
    try { if ($null -ne $stdin) { $p.StandardInput.Write($stdin) }; $p.StandardInput.Close() } catch {}
    if (-not $p.WaitForExit($seconds * 1000)) { $p.Kill(); return @{ code = -1; out = ''; err = 'timed out' } }
    $p.WaitForExit()
    @{ code = $p.ExitCode; out = $outTask.Result; err = $errTask.Result.Trim() }
}
# Key login with this PC's key, the same check the worker relies on. -F NUL keeps the user's config out of it.
function Invoke-AhSshTest($req) {
    $keyPath = Get-AhKeyPath $req.keyChoice $req.name
    $argv = @('-F', 'NUL', '-o', "UserKnownHostsFile=`"$knownHosts`"", '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
        '-o', 'IdentitiesOnly=yes', '-o', 'ConnectTimeout=8', '-i', $keyPath, '-p', "$($req.port)", '--',
        "$($req.user)@$($req.address)", 'command -v bash script base64 >/dev/null && echo OK')
    $r = Invoke-AhProcess "$sshDir\ssh.exe" $argv $null 10
    $ok = ($r.code -eq 0 -and $r.out -match '(?m)^OK\s*$')
    $msg = if ($ok) { '' } elseif ($r.code -eq -1) { 'The login timed out after 10 seconds.' } elseif ($r.err) { $r.err } else { 'The login failed.' }
    @{ ok = [bool]$ok; error = $msg }
}
function New-AhReply($obj) { @{ code = 200; body = (ConvertTo-Json -InputObject $obj -Compress) } }
function New-AhFail($text, $code = 400) { @{ code = $code; body = "$text" } }

# One request in, {code, body} out. The caller writes the reply. Plain-text errors, JSON replies.
function Invoke-AddHost($path, $raw) {
    if ($path -eq '/editconfig') {
        if (-not (Test-Path $sshConfig)) { New-Item -ItemType Directory -Force (Split-Path $sshConfig) | Out-Null; [IO.File]::WriteAllText($sshConfig, '', $utf8) }
        Start-Process notepad.exe -ArgumentList "`"$sshConfig`""
        return New-AhReply @{}
    }
    $req = $null
    try { $req = "$raw" | ConvertFrom-Json } catch {}
    if (-not $req) { return New-AhFail 'The request is not valid JSON.' }
    $err = Get-AhError $req
    if ($err) { return New-AhFail $err }
    switch ($path) {
        '/addhost/check' {
            $client = [Net.Sockets.TcpClient]::new()
            try {
                $up = $client.ConnectAsync("$($req.address)", [int]$req.port)
                if (-not $up.Wait(3000) -or -not $client.Connected) { return New-AhFail "No answer from $($req.address) on port $($req.port) within 3 seconds. Check the address and port." }
                return New-AhReply @{ reachable = $true }
            } catch { return New-AhFail "Could not reach $($req.address) on port $($req.port)." }
            finally { $client.Dispose() }
        }
        '/addhost/scan' {
            # Windows ssh-keyscan cannot talk to OpenSSH 10 servers, so ssh itself records the key in a throwaway file.
            $seen = [IO.Path]::GetTempFileName()
            try {
                $r = Invoke-AhProcess "$sshDir\ssh.exe" @('-F', 'NUL', '-o', "UserKnownHostsFile=`"$seen`"", '-o', 'GlobalKnownHostsFile=NUL',
                    '-o', 'StrictHostKeyChecking=accept-new', '-o', 'HashKnownHosts=no', '-o', 'HostKeyAlgorithms=ssh-ed25519',
                    '-o', 'BatchMode=yes', '-o', 'PubkeyAuthentication=no', '-o', 'PasswordAuthentication=no',
                    '-o', 'KbdInteractiveAuthentication=no', '-o', 'ConnectTimeout=8', '-p', "$($req.port)", '--',
                    "$($req.user)@$($req.address)", 'true') $null 15
                $line = @([IO.File]::ReadAllText($seen) -split "`r?`n" | Where-Object { $_ -cmatch '^\S+ ssh-ed25519 [A-Za-z0-9+/=]+\z' })[0]
            } finally { Remove-Item $seen -ErrorAction SilentlyContinue }
            if (-not $line) { return New-AhFail "No ed25519 key came back from $($req.address) on port $($req.port). Check the address and port." }
            $tmp = [IO.Path]::GetTempFileName()
            try {
                [IO.File]::WriteAllText($tmp, "$line`n", $utf8)
                $fp = Invoke-AhProcess "$sshDir\ssh-keygen.exe" @('-lf', $tmp) $null 10
            } finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
            $fingerprint = ''
            if ($fp.code -eq 0 -and $fp.out -match '(SHA256:\S+)') { $fingerprint = $Matches[1] }
            if (-not $fingerprint) { return New-AhFail 'Could not read the fingerprint of the server key.' 500 }
            $script:scans[$req.name] = @{ address = "$($req.address)"; port = "$($req.port)"; line = $line; fingerprint = $fingerprint }
            return New-AhReply @{ fingerprint = $fingerprint; line = $line }
        }
        '/addhost/trust' {
            $scan = $script:scans[$req.name]
            if (-not $scan -or $scan.address -cne "$($req.address)" -or $scan.port -cne "$($req.port)") { return New-AhFail 'Scan the server again first. The address or port changed.' }
            New-Item -ItemType Directory -Force (Split-Path $knownHosts) | Out-Null
            $text = if (Test-Path $knownHosts) { [IO.File]::ReadAllText($knownHosts) } else { '' }
            if (-not (($text -split "`r?`n") -contains $scan.line)) {
                $prefix = if ($text -and -not $text.EndsWith("`n")) { "`n" } else { '' }
                [IO.File]::AppendAllText($knownHosts, $prefix + $scan.line + "`n", $utf8)
            }
            $keyPath = Get-AhKeyPath $req.keyChoice $req.name
            if (Test-Path $keyPath) {
                if ($req.keyChoice -eq 'new' -and -not $script:made[$keyPath]) { return New-AhFail "$keyPath already exists. Pick another name." }
            } else {
                New-Item -ItemType Directory -Force (Split-Path $keyPath) | Out-Null
                $k = Invoke-AhProcess "$sshDir\ssh-keygen.exe" @('-q', '-t', 'ed25519', '-N', '', '-f', $keyPath) $null 30
                if ($k.code -ne 0 -or -not (Test-Path $keyPath)) { return New-AhFail "Could not make the key. $($k.err)" 500 }
                $script:made[$keyPath] = $true
            }
            $t = Invoke-AhSshTest $req
            return New-AhReply @{ keyWorks = [bool]$t.ok }
        }
        '/addhost/password' {
            $keyPath = Get-AhKeyPath $req.keyChoice $req.name
            if (-not (Test-Path "$keyPath.pub")) { return New-AhFail 'The key is not ready. Go back to the Trust step.' }
            $script:window = Start-Process pwsh -PassThru -ArgumentList '-NoProfile', '-File', "`"$addhostScript`"", '-ahMode', 'password', '-ahName', $req.name,
                '-ahAddress', $req.address, '-ahUser', $req.user, '-ahPort', "$($req.port)", '-ahKey', "`"$keyPath`""
            return New-AhReply @{}
        }
        '/addhost/test' {
            # No login attempts while the password window is open: a server counts each failure and can block this PC.
            if ($script:window -and -not $script:window.HasExited) { return New-AhReply @{ ok = $false } }
            $t = Invoke-AhSshTest $req
            return New-AhReply @{ ok = $t.ok; error = $t.error; done = [bool]$script:window }
        }
        '/addhost/save' {
            $t = Invoke-AhSshTest $req
            if (-not $t.ok) { return New-AhFail "The key login does not work yet. $($t.error)" }
            $leaf = Split-Path (Get-AhKeyPath $req.keyChoice $req.name) -Leaf
            $block = (@('', "Host $($req.name)", "    HostName $($req.address)", "    User $($req.user)", "    Port $($req.port)",
                "    IdentityFile ~/.ssh/$leaf", '    IdentitiesOnly yes') -join "`n") + "`n"
            New-Item -ItemType Directory -Force (Split-Path $sshConfig) | Out-Null
            $backup = ''; $text = ''
            if (Test-Path $sshConfig) {
                $text = [IO.File]::ReadAllText($sshConfig)
                $backup = "$sshConfig.bak-$(Get-Date -Format yyyyMMddHHmmss)"
                Copy-Item $sshConfig $backup
            }
            $prefix = if ($text -and -not $text.EndsWith("`n")) { "`n" } else { '' }
            [IO.File]::AppendAllText($sshConfig, $prefix + $block, $utf8)
            return New-AhReply @{ block = $block; backup = $backup }
        }
        default { return New-AhFail 'Unknown request.' 404 }
    }
}

# Password window: started by /addhost/password, visible on this PC. Only the key line goes to ssh's stdin;
# the password prompt is ssh's own, on the console.
if ($ahMode -eq 'password') {
    try {
        $choice = if ($ahKey -ieq (Get-AhKeyPath 'new' $ahName)) { 'new' } else { 'existing' }
        $req = [pscustomobject]@{ name = $ahName; address = $ahAddress; user = $ahUser; port = $ahPort; keyChoice = $choice }
        $err = Get-AhError $req
        if (-not $err -and $ahKey -ine (Get-AhKeyPath $choice $ahName)) { $err = 'The key path is not one of the two allowed keys.' }
        if (-not $err -and -not (Test-Path "$ahKey.pub")) { $err = 'The public key file is missing.' }
        if ($err) { throw $err }
        $pub = [IO.File]::ReadAllText("$ahKey.pub").Trim()
        if ($pub -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]+( [^\s]+)?\z') { throw 'The public key file does not look right.' }
        # The remote $k is not expanded here: the command is one single-quoted string.
        $remote = 'umask 077; mkdir -p ~/.ssh; [ -s ~/.ssh/authorized_keys ] && [ -n "$(tail -c1 ~/.ssh/authorized_keys)" ] && printf "\n" >> ~/.ssh/authorized_keys; read -r k; grep -qxF "$k" ~/.ssh/authorized_keys 2>/dev/null || printf "%s\n" "$k" >> ~/.ssh/authorized_keys'
        $argv = @('-F', 'NUL', '-o', "UserKnownHostsFile=`"$knownHosts`"", '-o', 'StrictHostKeyChecking=yes', '-o', 'PubkeyAuthentication=no',
            '-o', 'ConnectTimeout=15', '-p', $ahPort, '--', "$ahUser@$ahAddress", $remote)
        $psi = [Diagnostics.ProcessStartInfo]::new("$sshDir\ssh.exe")
        foreach ($a in $argv) { $psi.ArgumentList.Add([string]$a) }
        $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true
        $p = [Diagnostics.Process]::Start($psi)
        $p.StandardInput.Write("$pub`n"); $p.StandardInput.Close()
        $p.WaitForExit()
        if ($p.ExitCode -ne 0) { throw "ssh stopped with exit code $($p.ExitCode)." }
        'Done. The key is on the server. This window closes.'
        exit 0
    } catch {
        "Failed: $($_.Exception.Message)"
        [void](Read-Host 'Press Enter to close')
        exit 1
    }
}
