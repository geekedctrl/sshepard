# Health probe, file upload and background pump for bridge.ps1 (dot-sourced; runs under pwsh 7)
$script:healthState = @{}
$script:uploadState = @{}
$script:uploadDead = New-Object System.Collections.ArrayList

$script:healthCmd = @'
df -Pk . 2>/dev/null | awk 'NR==2{print "disk",$3,$2}'; awk '/^MemTotal/{t=$2}/^MemAvailable/{a=$2}END{if(t)print "mem",t-a,t}' /proc/meminfo 2>/dev/null; nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits 2>/dev/null | awk -F', ' 'NR==1{print "gpu",$1,$2}'
'@
$script:healthCmd = $script:healthCmd.Replace("`r", '')

# Placeholders @DIR@ @NAME@ @MODE@ @SIZE@ are filled with base64 or checked values only
$script:uploadScript = @'
d=$(printf %s '@DIR@' | base64 -d) && cd -- "$d" || exit 20
f=$(printf %s '@NAME@' | base64 -d) || exit 21
if [ -d "./$f" ]; then exit 23; fi
if [ -e "./$f" ] && [ '@MODE@' = ask ]; then exit 17; fi
if [ -e "./$f" ] && [ '@MODE@' = keep ]; then
  s=$f; e=
  case $f in ?*.?*) s=${f%.*}; e=.${f##*.} ;; esac
  i=1
  while [ -e "./$s ($i)$e" ]; do i=$((i+1)); done
  f="$s ($i)$e"
fi
t=$(mktemp ./.upload.XXXXXX) || exit 21
trap 'rm -f -- "$t"' EXIT
cat > "$t"
[ "$(wc -c < "$t")" -eq @SIZE@ ] || exit 22
chmod "=rw" "$t"
if [ '@MODE@' = replace ]; then mv -f -- "$t" "./$f"; else mv -n -- "$t" "./$f"; [ ! -e "$t" ] || exit 17; fi
printf '%s\n' "$f"
'@
$script:uploadScript = $script:uploadScript.Replace("`r", '')

function Start-Ssh($h, $remote) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = "$env:SystemRoot\System32\OpenSSH\ssh.exe"
  foreach ($a in @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', $h, $remote)) { $psi.ArgumentList.Add($a) }
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  return [System.Diagnostics.Process]::Start($psi)
}

function Get-Text($t) {
  try { return [string]$t.Result } catch { return '' }
}

function Get-B64Text($s) {
  [Convert]::ToBase64String($utf8.GetBytes([string]$s))
}

function Read-Health($text, $now) {
  $out = @{ disk = $null; mem = $null; gpu = $null; at = $now }
  foreach ($line in ($text -split "`n")) {
    if ($line -match '^(disk|mem|gpu) (\d+) (\d+)\s*$') {
      $out[$matches[1]] = @{ used = [long]$matches[2]; total = [long]$matches[3] }
    }
  }
  if ($null -eq $out.disk -and $null -eq $out.mem -and $null -eq $out.gpu) { return $null }
  return $out
}

function Get-Health($h) {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  if (-not $script:healthState.ContainsKey($h)) { $script:healthState[$h] = @{ data = $null; proc = $null; start = 0; done = 0 } }
  $st = $script:healthState[$h]
  if ($null -eq $st.proc -and ($now - $st.done) -gt 30000) {
    $st.start = $now
    try {
      $st.proc = Start-Ssh $h $script:healthCmd
      $st.proc.StandardInput.Close()
      $st.out = $st.proc.StandardOutput.ReadToEndAsync()
      $st.err = $st.proc.StandardError.ReadToEndAsync()
    } catch {
      $st.proc = $null
      $st.data = $null
      $st.done = $now
    }
  }
  return $st.data
}

function Invoke-HealthPump {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  foreach ($h in @($script:healthState.Keys)) {
    $st = $script:healthState[$h]
    if ($null -eq $st.proc) { continue }
    if ($st.proc.HasExited -and $st.out.IsCompleted -and $st.err.IsCompleted) {
      $st.data = Read-Health (Get-Text $st.out) $now
      $st.done = $now
    } elseif (($now - $st.start) -gt 15000) {
      try { $st.proc.Kill() } catch {}
      $st.data = $null
      $st.done = $now
    } else {
      continue
    }
    try { $st.proc.Dispose() } catch {}
    $st.proc = $null
  }
}

function Send-UploadReply($response, $code, $text) {
  if ($null -eq $response) { return }
  try {
    $bytes = $utf8.GetBytes([string]$text)
    $response.StatusCode = $code
    $response.ContentType = 'text/plain; charset=utf-8'
    $response.ContentLength64 = $bytes.Length
    $response.OutputStream.Write($bytes, 0, $bytes.Length)
    $response.Close()
  } catch {}
}

function Stop-Upload($h) {
  $cur = $script:uploadState[$h]
  if ($null -ne $cur) {
    if ($null -ne $cur.proc) {
      try { $cur.proc.Kill() } catch {}
      try { $cur.proc.Dispose() } catch {}
    }
    if ($null -ne $cur.src) { try { $cur.src.Dispose() } catch {} }
    Send-UploadReply $cur.resp 409 'Cancelled'
    if ($cur.status -eq 'receiving') { [void]$script:uploadDead.Add($cur) }
  }
  if ($null -ne $cur -and $cur.file) { Remove-Item -LiteralPath $cur.file -Force -ErrorAction SilentlyContinue }
  $script:uploadState.Remove($h)
}

function Start-UploadTransfer($cur, $h) {
  $cur.status = 'sending'
  $cur.message = ''
  $cur.closed = $false   # Keep and Replace send a second time
  try {
    $text = $script:uploadScript.Replace('@DIR@', (Get-B64Text $cur.dir)).Replace('@NAME@', (Get-B64Text $cur.name)).Replace('@MODE@', $cur.mode).Replace('@SIZE@', [string]$cur.size)
    $cmd = 'bash -c "$(echo ' + (Get-B64Text $text) + ' | base64 -d)"'
    $p = Start-Ssh $h $cmd
    $cur.proc = $p
    $cur.out = $p.StandardOutput.ReadToEndAsync()
    $cur.err = $p.StandardError.ReadToEndAsync()
    $cur.src = [System.IO.File]::OpenRead($cur.file)
    $cur.copy = $cur.src.CopyToAsync($p.StandardInput.BaseStream)
  } catch {
    $cur.status = 'failed'
    $cur.message = 'Could not start ssh'
  }
}

function Complete-Upload($cur) {
  $code = $cur.proc.ExitCode
  $lines = @((Get-Text $cur.out) -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
  $errs = @((Get-Text $cur.err) -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
  $first = ''
  if ($errs.Count -gt 0) { $first = $errs[0] }
  try { $cur.proc.Dispose() } catch {}
  $cur.proc = $null
  if ($null -ne $cur.src) {
    try { $cur.src.Dispose() } catch {}
    $cur.src = $null
  }
  $final = $cur.name
  if ($lines.Count -gt 0) { $final = $lines[$lines.Count - 1] }
  if ($code -eq 0) {
    $cur.status = 'done'
    $cur.message = "Saved as $final in $($cur.dir)"
    Remove-Item -LiteralPath $cur.file -Force -ErrorAction SilentlyContinue
  } elseif ($code -eq 17) {
    $cur.status = 'exists'
    $cur.message = 'A file with this name is already there.'
  } else {
    $cur.status = 'failed'
    $msg = $first
    if ($code -eq 20) { $msg = 'The folder is not reachable' }
    elseif ($code -eq 21) { $msg = 'Cannot write to that folder' }
    elseif ($code -eq 22) { $msg = 'The transfer was incomplete' }
    elseif ($code -eq 23) { $msg = 'A folder has that name' }
    elseif ($msg -eq '') { $msg = "Upload failed (exit $code)" }
    $cur.message = $msg
  }
}

function Start-Upload($h, $name, $mode, $request, $response, $cwd) {
  $cur = $script:uploadState[$h]
  if ($mode -eq 'cancel') {
    Stop-Upload $h
    Send-UploadReply $response 200 'ok'
    return
  }
  if ($mode -eq 'keep' -or $mode -eq 'replace') {
    if ($null -eq $cur -or $cur.status -ne 'exists') { Send-UploadReply $response 409 'Nothing to keep or replace'; return }
    $cur.mode = $mode
    Start-UploadTransfer $cur $h
    Send-UploadReply $response 200 'ok'
    return
  }
  if ($mode -ne 'ask') { Send-UploadReply $response 400 'Unknown mode'; return }
  if ($null -ne $cur -and ($cur.status -eq 'receiving' -or $cur.status -eq 'sending')) { Send-UploadReply $response 409 'An upload is already running for this host'; return }
  if ([string]::IsNullOrEmpty($name) -or $name.Length -gt 200 -or $name -eq '.' -or $name -eq '..' -or $name -match '[\x00-\x1f\x7f/\\]') { Send-UploadReply $response 400 'Bad file name'; return }
  if ([string]::IsNullOrEmpty($cwd)) { Send-UploadReply $response 409 'Close and reopen the bridge, then try again'; return }
  $len = $request.ContentLength64
  if ($len -lt 0) { Send-UploadReply $response 411 'Length required'; return }
  if ($len -gt 524288000) { Send-UploadReply $response 413 'File is larger than 500 MB'; return }
  Stop-Upload $h   # drops the temp file of an earlier upload that ended without a transfer
  $path = "$dir\upload-$h-$([guid]::NewGuid().ToString('N')).tmp"
  try {
    $fs = [System.IO.FileStream]::new($path, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
  } catch {
    Send-UploadReply $response 500 'Cannot write the temp file'
    return
  }
  $cur = @{ name = $name; size = $len; dir = $cwd; file = $path; mode = 'ask'; status = 'receiving'; message = ''; fs = $fs; task = $null; resp = $response; proc = $null; src = $null; copy = $null; out = $null; err = $null; closed = $false }
  $script:uploadState[$h] = $cur
  $cur.task = $request.InputStream.CopyToAsync($fs)
}

function Get-Upload($h) {
  $cur = $script:uploadState[$h]
  if ($null -eq $cur) { return $null }
  return @{ name = $cur.name; size = $cur.size; dir = $cur.dir; status = $cur.status; message = $cur.message }
}

function Invoke-UploadPump {
  foreach ($h in @($script:uploadState.Keys)) {
    $cur = $script:uploadState[$h]
    try {
      if ($cur.status -eq 'receiving' -and $cur.task.IsCompleted) {
        $resp = $cur.resp
        $cur.resp = $null
        $got = -1
        if ($null -ne $cur.fs) {
          $got = $cur.fs.Length
          $cur.fs.Dispose()
          $cur.fs = $null
        }
        if ($cur.task.IsFaulted -or $cur.task.IsCanceled) {
          $cur.status = 'failed'
          $cur.message = 'The transfer was interrupted'
          Send-UploadReply $resp 400 'Transfer interrupted'
        } elseif ($got -ne $cur.size) {
          $cur.status = 'failed'
          $cur.message = 'The transfer was incomplete'
          Send-UploadReply $resp 400 'Transfer incomplete'
        } else {
          Send-UploadReply $resp 200 'ok'
          Start-UploadTransfer $cur $h
        }
      } elseif ($cur.status -eq 'sending') {
        if ($null -ne $cur.copy -and $cur.copy.IsCompleted -and -not $cur.closed) {
          $cur.closed = $true
          try { $cur.src.Dispose() } catch {}
          try { $cur.proc.StandardInput.Close() } catch {}
        }
        if ($cur.proc.HasExited -and $cur.out.IsCompleted -and $cur.err.IsCompleted) { Complete-Upload $cur }
      }
    } catch {
      $cur.status = 'failed'
      $cur.message = 'Upload failed'
    }
  }
}

function Invoke-DeadPump {
  foreach ($c in @($script:uploadDead)) {
    if ($c.task.IsCompleted) {
      if ($null -ne $c.fs) { try { $c.fs.Dispose() } catch {} }
      [void]$script:uploadDead.Remove($c)
    }
  }
}

function Invoke-Pump {
  try { Invoke-HealthPump } catch {}
  try { Invoke-UploadPump } catch {}
  try { Invoke-DeadPump } catch {}
}
