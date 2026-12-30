# =====================================================================
#  rdmesh - remote-desktop mesh CLI & installer (Windows side).
#
#    powershell -ExecutionPolicy Bypass -File rdmesh.ps1 setup [OPTIONS]
#    rdmesh connect [NAME]       view NAME's screen   (no NAME = pick from a list)
#    rdmesh disconnect [NAME]    close viewer + tunnel (no NAME = all)
#    rdmesh share on|off         start / stop sharing THIS screen (TightVNC service)
#    rdmesh status               what is running on this machine
#    rdmesh list                 machines in the mesh (+ local tunnel ports)
#    rdmesh check [--all]        test every connection from here (--all = every pair)
#    rdmesh sync [--force]       merge machines.conf with every machine, push it back
#
#  Installed by 'rdmesh.ps1 setup' to %USERPROFILE%\.rdmesh\bin (rdmesh.cmd is the shim).
#  Targets Windows PowerShell 5.1. Keep this file ASCII-only: PS 5.1 reads
#  BOM-less files as ANSI, and non-ASCII characters can break string parsing.
# =====================================================================
$ErrorActionPreference = 'Stop'

$IsWin = ($PSVersionTable.PSEdition -eq 'Desktop') -or ($IsWindows -eq $true)
$UserHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$RdHome = if ($env:RDMESH_HOME) { $env:RDMESH_HOME } else { [IO.Path]::Combine($UserHome, '.rdmesh') }
$ConfFile = [IO.Path]::Combine($RdHome, 'mesh.conf')
$MachinesFile = [IO.Path]::Combine($RdHome, 'machines.conf')
$RunDir = [IO.Path]::Combine($RdHome, 'run')
$KeyFile = if ($env:RDMESH_KEY) { $env:RDMESH_KEY } else { [IO.Path]::Combine($UserHome, '.ssh', 'rdmesh_ed25519') }
$NameRe = '^[A-Za-z0-9][A-Za-z0-9._-]*$'

# Prefer Windows' own OpenSSH (not Git-for-Windows ssh, which handles paths differently)
$SshExe = 'ssh'; $ScpExe = 'scp'
if ($IsWin) {
    foreach ($d in @('System32', 'Sysnative')) {
        $p = Join-Path $env:WINDIR "$d\OpenSSH\ssh.exe"
        if (Test-Path $p) { $SshExe = $p; $ScpExe = Join-Path $env:WINDIR "$d\OpenSSH\scp.exe"; break }
    }
}

# ------------------------------------------------------------------ config
$DefaultMeshConf = @'
# =====================================================================
#  rdmesh settings - KEY=value, one per line, '#' starts a comment.
#
#  setup copies this file to   ~/.rdmesh/mesh.conf          (Linux)
#                              %USERPROFILE%\.rdmesh\mesh.conf (Windows)
#  Edit the INSTALLED copy to change one machine, then re-run setup
#  if you changed a hotkey.
# =====================================================================

# Port the VNC server listens on. It only ever listens on 127.0.0.1,
# so it is reachable only through an SSH tunnel.
VNC_PORT=5900

# Local tunnel ports on the viewing machine:
#   1st machine in machines.conf -> 15901, 2nd -> 15902, ...
# (Never 5900: a machine that is itself sharing on 5900 could otherwise
#  end up looking at its own screen.)
TUNNEL_BASE_PORT=15900

# Max seconds to wait for a tunnel to come up.
# (Replaces the fixed "timeout /t 6" - connect now waits until the
#  tunnel is actually ready, however long that takes, up to this limit.)
TUNNEL_WAIT=20

# no  = (default) THIS machine can only be viewed while it is sharing:
#       someone sitting at it presses Ctrl+Alt+S first, Ctrl+Alt+X stops it.
#       Anyone trying to connect before that gets "not sharing its screen".
# yes = connecting to THIS machine starts sharing here automatically
#       (only for unattended machines nobody sits at).
ALLOW_REMOTE_START=no

# yes = desktop notifications for connect / disconnect / share on / share off,
#       and on a machine whose sharing gets turned on by a remote connection.
# no  = silent. Error pop-ups still appear when something fails.
NOTIFY=no

# Linux only: if this machine is running a Wayland session, switch GDM
# to Xorg (x11vnc cannot capture Wayland). Takes effect after logout.
FORCE_XORG=yes

# ---- Linux hotkeys (xbindkeys syntax) --------------------------------
HOTKEY_SHARE_ON=control+alt+s
HOTKEY_SHARE_OFF=control+alt+x
HOTKEY_CONNECT=control+alt+c
HOTKEY_DISCONNECT=control+alt+d

# ---- Windows hotkeys (shortcut syntax) -------------------------------
WIN_HOTKEY_SHARE_ON=CTRL+ALT+S
WIN_HOTKEY_SHARE_OFF=CTRL+ALT+X
WIN_HOTKEY_CONNECT=CTRL+ALT+C
WIN_HOTKEY_DISCONNECT=CTRL+ALT+D

# ---- Viewer programs ("auto" = detect; or give a full path) ----------
LINUX_VIEWER=auto
WIN_VIEWER=auto
'@

$Cfg = @{}
function Import-MeshConf {
    $script:Cfg = @{
        VNC_PORT = '5900'; TUNNEL_BASE_PORT = '15900'; TUNNEL_WAIT = '20'; ALLOW_REMOTE_START = 'no'
        WIN_HOTKEY_SHARE_ON = 'CTRL+ALT+S'; WIN_HOTKEY_SHARE_OFF = 'CTRL+ALT+X'
        WIN_HOTKEY_CONNECT = 'CTRL+ALT+C'; WIN_HOTKEY_DISCONNECT = 'CTRL+ALT+D'; WIN_VIEWER = 'auto'; NOTIFY = 'no'
    }
    if (Test-Path -LiteralPath $ConfFile) {
        foreach ($line in (Get-Content -LiteralPath $ConfFile)) {
            $l = ($line -replace '#.*$', '').Trim()
            if ($l -match '^([A-Z_][A-Z0-9_]*)\s*=\s*(.*)$') { $script:Cfg[$Matches[1]] = $Matches[2].Trim().Trim('"') }
        }
    }
}
Import-MeshConf

$Self = ''
$SelfFile = [IO.Path]::Combine($RdHome, 'self')
if (Test-Path -LiteralPath $SelfFile) { $Self = ((Get-Content -LiteralPath $SelfFile -Raw) -replace '\s', '') }

function Get-Machines {
    $list = New-Object System.Collections.ArrayList
    if (Test-Path -LiteralPath $MachinesFile) {
        foreach ($line in (Get-Content -LiteralPath $MachinesFile)) {
            $l = ($line -replace '#.*$', '').Trim()
            if (-not $l) { continue }
            $f = $l -split '\s+'
            if ($f.Count -lt 4 -or $f[0] -notmatch $NameRe) { Write-Warning "machines.conf: skipping bad line: $l"; continue }
            [void]$list.Add([pscustomobject]@{ Name = $f[0]; OS = $f[1].ToLower(); Addr = $f[2]; User = $f[3]; Index = $list.Count })
        }
    }
    return , $list
}
function Get-TunnelPort($m) { [int]$Cfg.TUNNEL_BASE_PORT + $m.Index + 1 }
function Get-Target($m) { "$($m.User)@$($m.Addr)" }

# ------------------------------------------------------------------ output
$Gui = $false; $Remote = $false; $Pause = $false
function Show-Popup($text, $icon, $secs) {
    try { [void](New-Object -ComObject WScript.Shell).Popup($text, $secs, 'rdmesh', $icon) } catch { }
}
function Say($msg) {
    # info message; a pop-up only if NOTIFY=yes (errors always pop up via Fail)
    Write-Host "rdmesh: $msg"
    if ($Gui -and $IsWin -and $Cfg.NOTIFY -eq 'yes') { Show-Popup $msg 64 2 }
}
function Fail($msg, $code) {
    if (-not $code) { $code = 1 }
    if ($Remote) { [Console]::Error.WriteLine($msg); exit $code }
    Write-Host "rdmesh: ERROR: $msg" -ForegroundColor Red
    if ($Gui -and $IsWin) { Show-Popup $msg 16 0 }
    elseif ($Pause) { [void](Read-Host 'Press Enter to close') }
    exit $code
}

# ------------------------------------------------------------------ ssh
# BatchMode=yes: never sit on a hidden password prompt - fail fast with a reason.
# accept-new:    no "are you sure (yes/no)?" on first contact; a CHANGED key still fails.
$SshOpts = @('-i', $KeyFile, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes',
    '-o', 'StrictHostKeyChecking=accept-new', '-o', 'ConnectTimeout=10',
    '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3')

function Assert-Key { if (-not (Test-Path -LiteralPath $KeyFile)) { Fail "mesh key not found at $KeyFile - run setup on this machine" } }

function Invoke-Exe($exe, [string[]]$argv) {
    # native call with stdout+stderr captured; EAP=Continue so stderr text is not fatal in PS 5.1
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $exe @argv 2>&1 | ForEach-Object { "$_" } }
    finally { $ErrorActionPreference = $old }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = (@($out) -join "`n") }
}
function Get-RemoteCommand($m, $sub) {
    if ($m.OS -eq 'windows') { "powershell -NoProfile -ExecutionPolicy Bypass -File .rdmesh\bin\rdmesh.ps1 $sub" }
    else { ".rdmesh/bin/rdmesh $sub" }
}
function Invoke-Remote($m, $sub) { Invoke-Exe $SshExe ($SshOpts + @((Get-Target $m), (Get-RemoteCommand $m $sub))) }

function Get-SshReason($name, $text) {
    if ($text -match 'Permission denied') { return "$name rejected the mesh key - run setup on $name with the same keys folder" }
    if ($text -match 'Could not resolve|not known') { return "can't resolve $name's HOST - check machines.conf" }
    if ($text -match 'Connection refused') { return "SSH server is not running on $name" }
    if ($text -match 'timed out|No route|unreachable') { return "$name is unreachable (offline, asleep, or Tailscale not connected)" }
    if ($text -match 'IDENTIFICATION HAS CHANGED') { return "$name's SSH host key changed - run: ssh-keygen -R <its HOST>" }
    if ($text -match 'No such file|cannot find|does not exist|not recognized') { return "rdmesh is not set up on $name yet" }
    if ($text -match 'UNPROTECTED PRIVATE KEY|bad permissions') { return 'key file permissions too open on this machine - re-run setup here' }
    return ((@($text -split "`n" | Where-Object { $_.Trim() }) | Select-Object -Last 2) -join ' / ')
}

# ------------------------------------------------------------------ processes
function Get-ProcsByCmdline($exeName, $like) {
    # -> objects with .Id and .Cmd for processes named $exeName whose command line is -like $like
    if ($IsWin) {
        return @(Get-CimInstance Win32_Process -Filter "Name='$exeName'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -like $like } | ForEach-Object { [pscustomobject]@{ Id = $_.ProcessId; Cmd = $_.CommandLine } })
    }
    $base = [IO.Path]::GetFileNameWithoutExtension($exeName)
    return @(Get-Process -Name $base -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like $like } | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Cmd = $_.CommandLine } })
}
function Get-PidsByCmdline($exeName, $like) { return @(Get-ProcsByCmdline $exeName $like | ForEach-Object { $_.Id }) }
function Get-TunnelPids($name) {
    if ($name) { return Get-PidsByCmdline 'ssh.exe' "*tunnel-$name.log*" }
    return Get-PidsByCmdline 'ssh.exe' '*tunnel-*.log*'
}
function Get-TunnelLocalPort($name) {
    # local port of the RUNNING tunnel (the list order may have changed since it was opened)
    foreach ($p in @(Get-ProcsByCmdline 'ssh.exe' "*tunnel-$name.log*")) {
        if ($p.Cmd -match '-L "?127\.0\.0\.1:(\d+):') { return [int]$Matches[1] }
    }
    return $null
}
function Get-ViewerExe {
    $v = $Cfg.WIN_VIEWER
    if ($v -eq 'auto') {
        $v = $null
        foreach ($d in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
            if ($d) { $p = Join-Path $d 'TightVNC\tvnviewer.exe'; if (Test-Path $p) { $v = $p; break } }
        }
    }
    return $v
}

# ------------------------------------------------------------------ tunnel + viewer
function Test-LocalPort([int]$port) {
    $c = New-Object Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect('127.0.0.1', $port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(300)) { $c.EndConnect($ar); return $true }
        return $false
    }
    catch { return $false } finally { $c.Close() }
}
function ConvertTo-Arg($a) { if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a } }

function Start-Tunnel($m, $rport) {
    $port = Get-TunnelPort $m
    # port taken (e.g. by a tunnel opened before the list was reordered)? use the next free one
    for ($k = 0; $k -lt 50 -and (Test-LocalPort $port); $k++) { $port++ }
    $log = [IO.Path]::Combine($RunDir, "tunnel-$($m.Name).log")
    Set-Content -LiteralPath $log -Value '' -Encoding ASCII
    $argv = $SshOpts + @('-N', '-o', 'ExitOnForwardFailure=yes', '-E', $log,
        '-L', "127.0.0.1:${port}:127.0.0.1:$rport", (Get-Target $m))
    # one pre-quoted string: Start-Process does not quote array items that contain spaces
    $sp = @{ FilePath = $SshExe; ArgumentList = (($argv | ForEach-Object { ConvertTo-Arg $_ }) -join ' '); PassThru = $true }
    if ($IsWin) { $sp['WindowStyle'] = 'Hidden' }
    $proc = Start-Process @sp
    # wait until the tunnel really listens, instead of a fixed 6-second sleep (problem 7)
    $deadline = (Get-Date).AddSeconds([int]$Cfg.TUNNEL_WAIT)
    while ((Get-Date) -lt $deadline) {
        if (Test-LocalPort $port) { return $port }
        if ($proc.HasExited) { break }
        Start-Sleep -Milliseconds 250
    }
    if (-not $proc.HasExited) { try { $proc.Kill() } catch { } ; Start-Sleep -Milliseconds 300 }
    $why = (@(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue) -join "`n")
    if (-not $why) { $why = "timed out after $($Cfg.TUNNEL_WAIT)s" }
    Fail ("tunnel to $($m.Name) failed: " + (Get-SshReason $m.Name $why))
}

function Start-Viewer($port) {
    $v = Get-ViewerExe
    if (-not $v) { Fail 'TightVNC Viewer not found - re-run setup (or set WIN_VIEWER in mesh.conf)' }
    [void](Start-Process -FilePath $v -ArgumentList "127.0.0.1::$port" -PassThru)
}

function Select-Machine($ms) {
    $others = @($ms | Where-Object { $_.Name -ne $Self })
    if ($others.Count -eq 0) { Fail 'no other machines in machines.conf yet - run setup on them, then: rdmesh sync' }
    Write-Host ''
    Write-Host '  Connect to which machine?' -ForegroundColor Cyan
    for ($i = 0; $i -lt $others.Count; $i++) {
        Write-Host ('   {0}) {1,-16} {2,-8} {3}' -f ($i + 1), $others[$i].Name, $others[$i].OS, $others[$i].Addr)
    }
    $pick = Read-Host '  number (Enter = cancel)'
    $n = 0
    if ([int]::TryParse("$pick", [ref]$n) -and $n -ge 1 -and $n -le $others.Count) { return $others[$n - 1].Name }
    return $null
}

# ------------------------------------------------------------------ commands
function Invoke-Connect($name) {
    Assert-Key
    $ms = Get-Machines
    if (-not $name) { $name = Select-Machine $ms; if (-not $name) { return } }
    $m = @($ms | Where-Object { $_.Name -eq $name }) | Select-Object -First 1
    if (-not $m) { Fail "unknown machine '$name' (see: rdmesh list)" }
    if ($m.Name -eq $Self) { Fail "'$name' is this machine" }
    Write-Host "rdmesh: connecting to $($m.Name) ($(Get-Target $m)) ..."

    # 1) make sure the target is sharing (starts x11vnc / TightVNC there if allowed)
    $r = Invoke-Remote $m 'share on --remote'
    if ($r.Text -notmatch 'RDMESH_SHARE_OK') {
        if ($r.Code -eq 255) { Fail ("cannot reach $($m.Name): " + (Get-SshReason $m.Name $r.Text)) }
        if ($r.Code -eq 127 -or $r.Text -match 'No such file|not recognized|does not exist') { Fail "rdmesh is not set up on $($m.Name) - run setup there" }
        $msg = ((@($r.Text -split "`n" | Where-Object { $_.Trim() }) | Select-Object -Last 3) -join ' / ').Trim()
        if ($msg -notlike "*$($m.Name)*") { $msg = "$($m.Name): $msg" }
        Fail $msg
    }
    # 2) tunnel - reuse one that is already up (to the port the target reported)
    $rport = $Cfg.VNC_PORT
    if ($r.Text -match 'RDMESH_SHARE_OK port=(\d+)') { $rport = $Matches[1] }
    $port = Get-TunnelLocalPort $m.Name
    if (-not $port) { $port = Start-Tunnel $m $rport }
    # 3) viewer
    Start-Viewer $port
    Write-Host "rdmesh: viewer opened for $($m.Name) (127.0.0.1::$port)"
}

function Invoke-Disconnect($name) {
    $ms = Get-Machines
    if ($name) {
        $targets = @($ms | Where-Object { $_.Name -eq $name })
        if ($targets.Count -eq 0) { Fail "unknown machine '$name'" }
    }
    else { $targets = @($ms) }
    $viewerName = 'tvnviewer.exe'
    $v = Get-ViewerExe; if ($v) { $viewerName = [IO.Path]::GetFileName($v) }
    $killed = $false
    foreach ($m in $targets) {
        $ports = @((Get-TunnelLocalPort $m.Name), (Get-TunnelPort $m)) | Where-Object { $_ } | Select-Object -Unique
        foreach ($vp in $ports) {
            foreach ($p in (Get-PidsByCmdline $viewerName "*127.0.0.1::$vp*")) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue; $killed = $true }
        }
        foreach ($p in (Get-TunnelPids $m.Name)) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue; $killed = $true }
    }
    if (-not $name) { foreach ($p in (Get-TunnelPids '')) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue; $killed = $true } }
    if ($killed) { if ($name) { Say "disconnected from $name" } else { Say 'disconnected' } } else { Say 'nothing to disconnect' }
}

function Invoke-Share($action) {
    $me = if ($Self) { $Self } else { 'this machine' }
    if (-not $IsWin) { Fail 'share on/off (TightVNC) only works on Windows' 6 }
    $svc = Get-Service -Name tvnserver -ErrorAction SilentlyContinue
    if (-not $svc) { Fail "TightVNC Server is not installed on $me - run setup there" 6 }
    if ($action -eq 'on') {
        if ($svc.Status -ne 'Running') {
            if ($Remote -and $Cfg.ALLOW_REMOTE_START -ne 'yes') {
                # consent: only a person at THIS machine can start sharing it
                Fail "$me is not sharing its screen - someone at $me has to press $($Cfg.WIN_HOTKEY_SHARE_ON) first" 3
            }
            try { Start-Service -Name tvnserver } catch { Fail "could not start the TightVNC service on ${me}: $($_.Exception.Message)" 7 }
            if (-not $Remote) { Say 'screen sharing ON' }
        }
        elseif (-not $Remote) { Say 'screen sharing is already ON' }
        if ($Remote) {
            # report the port TightVNC really listens on (set from VNC_PORT by setup)
            $port = $Cfg.VNC_PORT
            $rp = Get-ItemProperty -Path 'HKLM:\SOFTWARE\TightVNC\Server' -Name RfbPort -ErrorAction SilentlyContinue
            if ($rp -and $rp.RfbPort) { $port = $rp.RfbPort }
            Write-Output "RDMESH_SHARE_OK port=$port"
        }
    }
    else {
        if ($svc.Status -ne 'Stopped') {
            try { Stop-Service -Name tvnserver -Force } catch { Fail "could not stop the TightVNC service: $($_.Exception.Message)" 7 }
        }
        Say 'screen sharing OFF'
    }
}

function Invoke-Ping {
    $st = 'off'
    if ($IsWin) {
        $s = Get-Service -Name tvnserver -ErrorAction SilentlyContinue
        if (-not $s) { $st = 'off - TightVNC not installed' } elseif ($s.Status -eq 'Running') { $st = 'on' }
    }
    $me = if ($Self) { $Self } else { '?' }
    Write-Output "RDMESH_PONG $me share=$st"
}

function Invoke-CheckFromHere {
    $me = if ($Self) { $Self } else { '?' }
    foreach ($m in (Get-Machines)) {
        if ($m.Name -eq $Self) { continue }
        $label = "$me -> $($m.Name)"
        $r = Invoke-Remote $m 'ping'
        if ($r.Text -match 'RDMESH_PONG \S+ share=([^\r\n]*)') { Write-Output ('{0,-30} OK    (sharing {1})' -f $label, $Matches[1].Trim()) }
        elseif ($r.Code -eq 255) { Write-Output ('{0,-30} FAIL  {1}' -f $label, (Get-SshReason $m.Name $r.Text)) }
        else { Write-Output ('{0,-30} FAIL  rdmesh is not set up on {1}' -f $label, $m.Name) }
    }
}

function Invoke-Check($all) {
    Assert-Key
    Invoke-CheckFromHere
    if (-not $all) { return }
    foreach ($m in (Get-Machines)) {
        if ($m.Name -eq $Self) { continue }
        $r = Invoke-Remote $m 'check'
        $lines = @($r.Text -split "`n" | Where-Object { $_ -match ' -> ' })
        if ($lines.Count -gt 0) { $lines | ForEach-Object { Write-Output $_.TrimEnd() } }
        else { Write-Output ('{0,-30} FAIL  can''t run check there ({1})' -f "$($m.Name) -> *", (Get-SshReason $m.Name $r.Text)) }
    }
}

function Add-LineToFile($file, $text) {
    $prefix = ''
    if ((Test-Path -LiteralPath $file) -and (Get-Item -LiteralPath $file).Length -gt 0) {
        $bytes = [IO.File]::ReadAllBytes($file)
        if ($bytes[$bytes.Length - 1] -ne 10) { $prefix = [Environment]::NewLine }
    }
    [IO.File]::AppendAllText($file, $prefix + $text + [Environment]::NewLine)
}

function Format-MachineLine($m) { '{0,-17} {1,-9} {2,-18} {3,-14} {4}' -f $m.Name, $m.OS, $m.Addr, $m.User, $m.Stamp }

function Add-MachinesFrom($file) {
    # Merge $file into machines.conf; returns how many entries were added/updated.
    # Unknown machine -> added. Known machine -> replaced only by a NEWER stamp (5th column,
    # written by that machine's own setup). Safe in any order, even when several machines sync at once.
    $incoming = [ordered]@{}
    foreach ($line in (Get-Content -LiteralPath $file)) {
        $l = ($line -replace '#.*$', '').Trim()
        if (-not $l) { continue }
        $f = $l -split '\s+'
        if ($f.Count -lt 4 -or $f[0] -notmatch $NameRe) { continue }
        $t = [long]0; if ($f.Count -ge 5 -and $f[4] -match '^\d+$') { $t = [long]$f[4] }
        if (-not $incoming.Contains($f[0]) -or $t -gt $incoming[$f[0]].Stamp) {
            $incoming[$f[0]] = [pscustomobject]@{ Name = $f[0]; OS = $f[1].ToLower(); Addr = $f[2]; User = $f[3]; Stamp = $t }
        }
    }
    $out = New-Object System.Collections.Generic.List[string]
    $seen = @{}; $changed = 0
    if (Test-Path -LiteralPath $MachinesFile) {
        foreach ($line in (Get-Content -LiteralPath $MachinesFile)) {
            $l = ($line -replace '#.*$', '').Trim()
            $f = $l -split '\s+'
            if (-not $l -or $f.Count -lt 4) { $out.Add($line); continue }
            $t = [long]0; if ($f.Count -ge 5 -and $f[4] -match '^\d+$') { $t = [long]$f[4] }
            $seen[$f[0]] = $true
            $in = $null; if ($incoming.Contains($f[0])) { $in = $incoming[$f[0]] }
            if ($in -and $in.Stamp -gt $t) { $out.Add((Format-MachineLine $in)); $changed++; continue }
            if ($in -and $in.Stamp -eq $t -and $in.Addr -ne $f[2]) {
                Write-Host ("  ! {0} is {1} here but {2} in another list - re-run setup on {0} to settle it" -f $f[0], $f[2], $in.Addr)
            }
            $out.Add($line)
        }
    }
    foreach ($k in $incoming.Keys) {
        if (-not $seen.ContainsKey($k)) { $out.Add((Format-MachineLine $incoming[$k])); $changed++ }
    }
    [IO.File]::WriteAllLines($MachinesFile, $out.ToArray())
    return $changed
}

function Invoke-Exchange($m, $tmp) {
    # send our list; the other machine merges it and replies with its full list, which we merge.
    # -> object with Ok, Added (new/updated here), Err
    $inc = ".rdmesh/machines.incoming.$(if ($Self) { $Self } else { 'unknown' })"
    $r = Invoke-Exe $ScpExe ($SshOpts + @('machines.conf', "$(Get-Target $m):$inc"))
    if ($r.Code -ne 0) { return [pscustomobject]@{ Ok = $false; Added = 0; Err = $r.Text } }
    $r = Invoke-Remote $m "_exchange $inc"
    $lines = @($r.Text -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
    $b = [array]::IndexOf($lines, 'RDMESH_LIST_BEGIN'); $e = [array]::IndexOf($lines, 'RDMESH_LIST_END')
    $listFile = [IO.Path]::Combine($tmp, "$($m.Name).list")
    if ($b -ge 0 -and $e -gt $b) {
        $content = @(); if ($e -gt $b + 1) { $content = $lines[($b + 1)..($e - 1)] }
        [IO.File]::WriteAllLines($listFile, [string[]]$content)
    }
    else {
        if ($r.Code -eq 255) { return [pscustomobject]@{ Ok = $false; Added = 0; Err = $r.Text } }
        # older rdmesh on the other side: let it merge, then read its list
        $r = Invoke-Remote $m "_merge $inc"
        if ($r.Code -ne 0) { return [pscustomobject]@{ Ok = $false; Added = 0; Err = $r.Text } }
        $r = Invoke-Exe $ScpExe ($SshOpts + @("$(Get-Target $m):.rdmesh/machines.conf", "$($m.Name).list"))
        if ($r.Code -ne 0) { return [pscustomobject]@{ Ok = $false; Added = 0; Err = $r.Text } }
    }
    $added = Add-MachinesFrom $listFile
    return [pscustomobject]@{ Ok = $true; Added = $added; Err = '' }
}

function Invoke-Sync($force) {
    Assert-Key
    $tmp = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'rdmesh-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    Push-Location -LiteralPath $tmp   # relative file names for scp: avoids it reading "C:" as a host name
    $ok = 0; $bad = 0
    try {
        if ($force) {
            # -force: every machine takes OUR list as-is (used to remove a machine everywhere)
            $ms = Get-Machines
            Write-Host "rdmesh: replacing the list on every machine ($($ms.Count) in it) ..."
            Copy-Item -LiteralPath $MachinesFile -Destination 'machines.conf' -Force
            foreach ($m in $ms) {
                if ($m.Name -eq $Self) { continue }
                $r = Invoke-Exe $ScpExe ($SshOpts + @('machines.conf', "$(Get-Target $m):.rdmesh/machines.conf"))
                if ($r.Code -eq 0) { Write-Host "  ok  $($m.Name)"; $ok++ }
                else { Write-Host ('  !!  {0}: {1}' -f $m.Name, (Get-SshReason $m.Name $r.Text)); $bad++ }
            }
        }
        else {
            # exchange lists with every machine we know - including ones we only learn about on
            # the way - so lists converge even when several machines sync at the same moment
            Write-Host 'rdmesh: exchanging machine lists ...'
            $visited = @{}; $visited[$Self] = $true; $more = $true
            while ($more) {
                $more = $false
                foreach ($m in (Get-Machines)) {
                    if ($visited.ContainsKey($m.Name)) { continue }
                    $visited[$m.Name] = $true; $more = $true
                    Copy-Item -LiteralPath $MachinesFile -Destination 'machines.conf' -Force   # send our latest
                    $x = Invoke-Exchange $m $tmp
                    if ($x.Ok) {
                        if ($x.Added -gt 0) { Write-Host "  ok  $($m.Name)  (+$($x.Added) new/updated from it)" } else { Write-Host "  ok  $($m.Name)" }
                        $ok++
                    }
                    else { Write-Host ('  !!  {0}: {1}' -f $m.Name, (Get-SshReason $m.Name $x.Err)); $bad++ }
                }
            }
        }
        Write-Host "rdmesh: sync done - $ok updated, $bad not reachable (run 'rdmesh sync' again later for those)"
        $script:SyncBad = $bad
    }
    finally {
        Pop-Location
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($script:SyncBad -gt 0) { exit 2 }
}

function Invoke-Status {
    $me = if ($Self) { $Self } else { '<unknown - run setup>' }
    Write-Output "machine   : $me"
    if ($IsWin) {
        $s = Get-Service -Name tvnserver -ErrorAction SilentlyContinue
        if (-not $s) { Write-Output 'sharing   : TightVNC Server NOT installed' }
        elseif ($s.Status -eq 'Running') { Write-Output "sharing   : ON  (TightVNC on 127.0.0.1:$($Cfg.VNC_PORT))" }
        else { Write-Output 'sharing   : OFF' }
    }
    $any = $false
    foreach ($m in (Get-Machines)) {
        $lp = Get-TunnelLocalPort $m.Name
        if ($lp) { Write-Output "tunnel    : -> $($m.Name)  (127.0.0.1:$lp)"; $any = $true }
    }
    if (-not $any) { Write-Output 'tunnels   : none' }
}

function Invoke-List {
    Write-Output ('   {0,-16} {1,-8} {2,-18} {3,-14} {4}' -f 'NAME', 'OS', 'HOST', 'USER', 'LOCAL PORT')
    foreach ($m in (Get-Machines)) {
        if ($m.Name -eq $Self) { $mark = ' * '; $port = '(this machine)' } else { $mark = '   '; $port = Get-TunnelPort $m }
        Write-Output ('{0}{1,-16} {2,-8} {3,-18} {4,-14} {5}' -f $mark, $m.Name, $m.OS, $m.Addr, $m.User, $port)
    }
}

# ------------------------------------------------------------------ setup (Windows 10 / 11)
function Show-SetupUsage {
    @'
  rdmesh setup - Windows 10 / 11 installer.
  Run from PowerShell or Command Prompt (automatically asks for admin rights):
      powershell -NoProfile -ExecutionPolicy Bypass -File rdmesh.ps1 setup [-Name NAME] [-NoSync] [-NewMesh]
  Safe to re-run any time.
'@ -split "`n" | ForEach-Object { Write-Output $_.TrimEnd("`r") }
}

function Invoke-Setup([string[]]$SetupArgs) {
    $Name = ''; $NoSync = $false; $NewMesh = $false; $ShowHelp = $false; $Elevated = $false
    $idx = 0
    while ($idx -lt $SetupArgs.Count) {
        $arg = "$($SetupArgs[$idx])"
        switch -Regex ($arg) {
            '^(-Name|--name)$' {
                if ($idx + 1 -ge $SetupArgs.Count) { throw "$arg needs a value" }
                $Name = "$($SetupArgs[$idx + 1])"; $idx += 2; continue
            }
            '^(-Name:|--name=)(.+)$' { $Name = $Matches[2]; $idx++; continue }
            '^(-NoSync|--no-sync)$' { $NoSync = $true; $idx++; continue }
            '^(-NewMesh|--new-mesh)$' { $NewMesh = $true; $idx++; continue }
            '^--elevated$' { $Elevated = $true; $idx++; continue }
            '^(-h|-Help|--help)$' { $ShowHelp = $true; $idx++; continue }
            default { throw "unknown setup option: $arg (try: rdmesh.ps1 setup --help)" }
        }
    }
    if ($ShowHelp) { Show-SetupUsage; return }

    function Exit-Setup([int]$code) {
        if ($Elevated) { Write-Host ''; [void](Read-Host 'Press Enter to close') }
        exit $code
    }

    $NameGiven = [bool]$Name
    $Here = Split-Path -Parent $PSCommandPath
    $Bundle = $Here
    $BinDir = Join-Path $RdHome 'bin'
    $RdCli = Join-Path $BinDir 'rdmesh.ps1'
    $SshDir = Join-Path $UserHome '.ssh'
    $fromInstalled = ([IO.Path]::GetFullPath($Here).TrimEnd('\') -ieq [IO.Path]::GetFullPath($BinDir).TrimEnd('\'))

    $Me = [Security.Principal.WindowsIdentity]::GetCurrent()
    $MySid = $Me.User.Value
    if (-not (New-Object Security.Principal.WindowsPrincipal $Me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Host 'Asking for administrator rights...'
        $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $fwdArgs = @($SetupArgs | Where-Object { $_ -ne '--elevated' })
        $fwd = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, 'setup', '--elevated') + $fwdArgs
        $argStr = ($fwd | ForEach-Object { ConvertTo-Arg $_ }) -join ' '
        try {
            $p = Start-Process -FilePath $psExe -ArgumentList $argStr -Verb RunAs -Wait -PassThru
            exit $p.ExitCode
        }
        catch {
            Write-Host 'Administrator rights are required to run setup.' -ForegroundColor Red
            exit 1
        }
    }

    try {
        $script:Warnings = @()
        $NewKey = $false

        function Step($t) { Write-Host ''; Write-Host "==> $t" -ForegroundColor Cyan }
        function Ok($t) { Write-Host "    [ok] $t" -ForegroundColor Green }
        function Note($t) { Write-Host "         $t" }
        function Warn($t) { Write-Host "    [!!] $t" -ForegroundColor Yellow; $script:Warnings += $t }
        function Invoke-Quiet([scriptblock]$sb) {
            # run native tools without PS 5.1 turning their stderr into a terminating error
            $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { & $sb } finally { $ErrorActionPreference = $old }
        }

        if ($fromInstalled -and -not (Test-Path -LiteralPath $KeyFile)) {
            Write-Host 'Run setup from your portable rdmesh folder (e.g. powershell -ExecutionPolicy Bypass -File <folder>\rdmesh.ps1 setup).' -ForegroundColor Red
            Exit-Setup 1
        }

        # Joining an existing mesh needs ITS key. If this folder lists other machines but has no
        # keys\, setup would create a second, unrelated key: those machines would reject this one.
        if ((-not $fromInstalled) -and (-not (Test-Path (Join-Path $Bundle 'keys\rdmesh_ed25519'))) -and (-not $NewMesh) -and (Test-Path (Join-Path $Bundle 'machines.conf'))) {
            $myIp = ''
            $tsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
            if (Test-Path $tsExe) { $myIp = "$(Invoke-Quiet { & $tsExe ip -4 2>$null | Select-Object -First 1 })".Trim() }
            $myName = ''
            if (Test-Path $SelfFile) { $myName = ((Get-Content -LiteralPath $SelfFile -Raw) -replace '\s', '') }
            $others = @()
            foreach ($line in (Get-Content -LiteralPath (Join-Path $Bundle 'machines.conf'))) {
                $f = (($line -replace '#.*$', '').Trim()) -split '\s+'
                if ($f.Count -ge 4 -and $f[2] -ne $myIp -and $f[0] -ne $myName) { $others += $f[0] }
            }
            if ($others.Count -gt 0) {
                Write-Host ("This folder lists machines that already form a mesh ({0}), but it has no keys folder." -f ($others -join ' ')) -ForegroundColor Red
                Write-Host 'Setup will NOT create a new key here: those machines would reject it.'
                Write-Host ''
                Write-Host '  -> Get the keys folder from the person/machine that ran setup FIRST and put it in:'
                Write-Host "       $(Join-Path $Bundle 'keys')   (two files: rdmesh_ed25519 and rdmesh_ed25519.pub)"
                Write-Host '     On any machine already in the mesh the same two files are in the .ssh folder of the user.'
                Write-Host '  -> then run this setup again.'
                Write-Host ''
                Write-Host '(Starting a completely separate mesh instead? Run rdmesh.ps1 setup with -NewMesh)'
                Exit-Setup 1
            }
        }

        # ---------------------------------------------------------------------
        Step "1/7  Installing rdmesh into $RdHome"
        New-Item -ItemType Directory -Force -Path $BinDir, $RunDir | Out-Null
        if (-not $fromInstalled) { Copy-Item -LiteralPath $PSCommandPath -Destination $RdCli -Force }
        Set-Content -LiteralPath (Join-Path $BinDir 'rdmesh.cmd') -Encoding ASCII `
            -Value '@powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0rdmesh.ps1" %*'
        Get-ChildItem -LiteralPath $BinDir | Unblock-File -ErrorAction SilentlyContinue   # drop "downloaded from internet" mark
        $conf = Join-Path $RdHome 'mesh.conf'
        if (Test-Path $conf) { Ok 'kept your existing mesh.conf' }
        elseif ((-not $fromInstalled) -and (Test-Path (Join-Path $Bundle 'mesh.conf'))) {
            Copy-Item (Join-Path $Bundle 'mesh.conf') $conf; Ok 'mesh.conf installed'
        }
        else {
            [IO.File]::WriteAllText($conf, ($DefaultMeshConf -replace "`r?`n", [Environment]::NewLine)); Ok 'mesh.conf installed'
        }
        Import-MeshConf
        $mc = Join-Path $RdHome 'machines.conf'
        if (Test-Path $mc) {
            if ((-not $fromInstalled) -and (Test-Path (Join-Path $Bundle 'machines.conf'))) {
                $n = & $RdCli _merge (Join-Path $Bundle 'machines.conf')
                Ok "machines.conf merged ($n new machine(s) from this folder)"
            }
            else { Ok 'kept your existing machines.conf' }
        }
        elseif ((-not $fromInstalled) -and (Test-Path (Join-Path $Bundle 'machines.conf'))) {
            Copy-Item (Join-Path $Bundle 'machines.conf') $mc; Ok 'machines.conf installed'
        }
        else {
            [IO.File]::WriteAllText($mc, ''); Ok 'machines.conf initialized'
        }
        $up = [Environment]::GetEnvironmentVariable('Path', 'User'); if (-not $up) { $up = '' }
        if (($up -split ';') -notcontains $BinDir) {
            [Environment]::SetEnvironmentVariable('Path', ($up.TrimEnd(';') + ';' + $BinDir).TrimStart(';'), 'User')
        }
        Ok "command 'rdmesh' available in NEW terminal windows"
        function Get-Cfg($k) { "$(& $RdCli _get $k)".Trim() }

        # ---------------------------------------------------------------------
        Step '2/7  OpenSSH client + server (built into Windows; replaces PuTTY/plink)'
        $sshSys = Join-Path $env:WINDIR 'System32\OpenSSH\ssh.exe'
        if (-not (Test-Path $sshSys)) {
            Note 'installing OpenSSH Client ...'; Add-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0' | Out-Null
        }
        if (-not (Get-Service -Name sshd -ErrorAction SilentlyContinue)) {
            Note 'installing OpenSSH Server (can take a few minutes) ...'
            Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
        }
        Set-Service -Name sshd -StartupType Automatic
        Start-Service -Name sshd
        Ok 'sshd running, starts automatically'
        if (-not (Get-NetFirewallRule -Name 'rdmesh-ssh' -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -Name 'rdmesh-ssh' -DisplayName 'rdmesh: SSH from Tailscale' -Direction Inbound `
                -Protocol TCP -LocalPort 22 -RemoteAddress '100.64.0.0/10' -Action Allow -Profile Any | Out-Null
        }
        Ok 'firewall: SSH allowed from Tailscale addresses (100.64.0.0/10)'

        # ---------------------------------------------------------------------
        Step '3/7  TightVNC (Server = share this screen, Viewer = see the others)'
        function Find-TightVnc($exe) {
            foreach ($d in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
                if ($d) { $p = Join-Path $d "TightVNC\$exe"; if (Test-Path $p) { return $p } }
            }
            return $null
        }
        if (-not (Find-TightVnc 'tvnserver.exe') -or -not (Find-TightVnc 'tvnviewer.exe')) {
            if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
                throw 'winget not found. Install TightVNC from tightvnc.com (Custom: Server + Viewer), then re-run setup.'
            }
            Note 'installing TightVNC Server + Viewer with winget ...'
            $ovr = '/quiet /norestart ADDLOCAL=Server,Viewer SERVER_REGISTER_AS_SERVICE=1 SERVER_ADD_FIREWALL_EXCEPTION=0 VIEWER_ADD_FIREWALL_EXCEPTION=0'
            Invoke-Quiet { & winget install --id GlavSoft.TightVNC -e --force --accept-package-agreements --accept-source-agreements --override $ovr }
        }
        $tvnServer = Find-TightVnc 'tvnserver.exe'
        if (-not $tvnServer -or -not (Find-TightVnc 'tvnviewer.exe')) {
            throw 'TightVNC Server/Viewer still missing. Install it from tightvnc.com (Custom: Server + Viewer), then re-run setup.'
        }
        # Server settings: listen for loopback only, no VNC password (the SSH key is the lock),
        # several viewers at once. AllowLoopback is OFF by default in TightVNC, which would
        # reject every SSH tunnel.
        $vncPort = [int](Get-Cfg 'VNC_PORT')
        $reg = 'HKLM:\SOFTWARE\TightVNC\Server'
        if (-not (Test-Path $reg)) { New-Item -Path $reg -Force | Out-Null }
        $vals = [ordered]@{ AllowLoopback = 1; LoopbackOnly = 1; UseVncAuthentication = 0; AcceptRfbConnections = 1
            RfbPort = $vncPort; AcceptHttpConnections = 0; AlwaysShared = 1 
        }
        foreach ($k in $vals.Keys) { New-ItemProperty -Path $reg -Name $k -Value $vals[$k] -PropertyType DWord -Force | Out-Null }
        if (-not (Get-Service -Name tvnserver -ErrorAction SilentlyContinue)) {
            Invoke-Quiet { & $tvnServer -install -silent }; Start-Sleep -Seconds 2
        }
        if (-not (Get-Service -Name tvnserver -ErrorAction SilentlyContinue)) { throw 'Could not register the TightVNC service (tvnserver).' }
        # Manual start: the service runs only after Ctrl+Alt+S (share on), never by itself at boot
        Set-Service -Name tvnserver -StartupType Manual
        Restart-Service -Name tvnserver -Force    # running briefly, only for the self-test below
        Start-Sleep -Seconds 2

        # let THIS user start/stop the TightVNC service without a UAC prompt (share on/off hotkeys)
        function Grant-ServiceControl($svcName, $sid) {
            $sd = @(Invoke-Quiet { & sc.exe sdshow $svcName }) | Where-Object { "$_" -match '^\s*D:' } | Select-Object -First 1
            if (-not $sd) { return $false }
            $sd = "$sd".Trim()
            if ($sd -like "*;;;$sid)*") { return $true }
            $ace = "(A;;CCLCSWRPWPDTLOCRRC;;;$sid)"       # query + start + stop + pause, no reconfigure
            $i = $sd.IndexOf('S:')
            if ($i -ge 0) { $new = $sd.Insert($i, $ace) } else { $new = $sd + $ace }
            Invoke-Quiet { & sc.exe sdset $svcName $new | Out-Null }
            return ($LASTEXITCODE -eq 0)
        }
        if (Grant-ServiceControl 'tvnserver' $MySid) { Ok 'share on/off hotkeys work without admin prompts' }
        else { Warn 'could not grant start/stop rights on the TightVNC service - share on/off will need admin' }

        # self-test: TightVNC must answer on 127.0.0.1 WITHOUT asking for a VNC password
        function Test-Rfb([int]$port) {
            $c = New-Object Net.Sockets.TcpClient
            try {
                $c.ReceiveTimeout = 3000; $c.SendTimeout = 3000
                $c.Connect('127.0.0.1', $port)
                $s = $c.GetStream()
                $buf = New-Object byte[] 12; $got = 0
                while ($got -lt 12) { $r = $s.Read($buf, $got, 12 - $got); if ($r -le 0) { break }; $got += $r }
                if ($got -lt 12) { return 'closed' }
                if ([Text.Encoding]::ASCII.GetString($buf) -notlike 'RFB 003.*') { return 'not-vnc' }
                $hello = [Text.Encoding]::ASCII.GetBytes("RFB 003.008`n"); $s.Write($hello, 0, $hello.Length)
                $cnt = $s.ReadByte()
                if ($cnt -le 0) { return 'closed' }
                $types = New-Object byte[] $cnt; $got = 0
                while ($got -lt $cnt) { $r = $s.Read($types, $got, $cnt - $got); if ($r -le 0) { break }; $got += $r }
                if ($types -contains 1) { return 'none' }
                if ($types -contains 2) { return 'password' }
                return ('types ' + ($types -join ','))
            }
            catch { return 'closed' } finally { $c.Close() }
        }
        $rfb = Test-Rfb $vncPort
        switch -Wildcard ($rfb) {
            'none' { Ok "TightVNC answers on 127.0.0.1:$vncPort without a password - tunnels will work" }
            'password' { Warn 'TightVNC still asks for a VNC password: open "TightVNC Service - Configuration" > Server tab > untick "Require VNC authentication"' }
            'closed' { Warn 'TightVNC refused a local test connection: TightVNC Service - Configuration > Access Control > tick "Allow loopback connections"' }
            default { Warn "TightVNC answered in an unexpected way ($rfb)" }
        }
        Stop-Service -Name tvnserver -Force
        Ok "sharing is OFF - this screen can only be viewed after $(Get-Cfg 'WIN_HOTKEY_SHARE_ON') is pressed here"

        # ---------------------------------------------------------------------
        Step '4/7  Tailscale'
        $ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
        if (-not (Test-Path $ts)) {
            if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { throw 'Install Tailscale from tailscale.com/download, log in, then re-run setup.' }
            Note 'installing Tailscale with winget ...'
            Invoke-Quiet { & winget install --id Tailscale.Tailscale -e --accept-package-agreements --accept-source-agreements }
        }
        $tsIp = ''
        for ($i = 0; $i -lt 36; $i++) {
            if (Test-Path $ts) { $tsIp = "$(Invoke-Quiet { & $ts ip -4 2>$null | Select-Object -First 1 })".Trim() }
            if ($tsIp -match '^\d+\.\d+\.\d+\.\d+$') { break }
            $tsIp = ''
            if ($i -eq 0) {
                Note 'Log in to Tailscale with the SAME account as your other machines (browser / tray icon) ...'
                if (Test-Path $ts) { Invoke-Quiet { Start-Process -FilePath $ts -ArgumentList 'up' -WindowStyle Hidden } }
            }
            Start-Sleep -Seconds 5
        }
        if ($tsIp) { Ok "Tailscale IP: $tsIp (problem 3)" } else { Warn 'Tailscale is not logged in yet - log in from the tray icon, then re-run setup' }

        # ---------------------------------------------------------------------
        Step '5/7  Mesh SSH key (this is what removes every password prompt)'
        $keygen = Join-Path $env:WINDIR 'System32\OpenSSH\ssh-keygen.exe'
        function Set-PrivateAcl($path) {
            # Windows ssh refuses keys other users can read ("UNPROTECTED PRIVATE KEY FILE")
            Invoke-Quiet { & icacls.exe $path /inheritance:r /grant:r "*${MySid}:F" /grant:r '*S-1-5-18:F' /grant:r '*S-1-5-32-544:F' | Out-Null }
        }
        New-Item -ItemType Directory -Force -Path $SshDir | Out-Null
        if (-not $fromInstalled) {
            $keySrc = Join-Path $Bundle 'keys\rdmesh_ed25519'
            if (-not (Test-Path $keySrc)) {
                New-Item -ItemType Directory -Force -Path (Split-Path $keySrc) | Out-Null
                # one raw argument string so the empty passphrase -N "" survives every PowerShell version
                $p = Start-Process -FilePath $keygen -ArgumentList ('-q -t ed25519 -N "" -C rdmesh-mesh-key -f "' + $keySrc + '"') -NoNewWindow -Wait -PassThru
                if ($p.ExitCode -ne 0) { throw 'ssh-keygen failed' }
                $NewKey = $true
                Ok "generated a NEW mesh key in $(Split-Path $keySrc) (this is your first machine)"
            }
            if (Test-Path $KeyFile) { Set-PrivateAcl $KeyFile }
            [IO.File]::WriteAllText($KeyFile, ([IO.File]::ReadAllText($keySrc) -replace "`r`n", "`n"))
            Set-PrivateAcl $KeyFile
            if (Test-Path "$keySrc.pub") { $pub = (Get-Content -LiteralPath "$keySrc.pub" -Raw).Trim() }
            else { $pub = "$(Invoke-Quiet { & $keygen -y -f $KeyFile })".Trim() }
            [IO.File]::WriteAllText("$KeyFile.pub", $pub + "`n")
        }
        else {
            Set-PrivateAcl $KeyFile
            if (Test-Path "$KeyFile.pub") { $pub = (Get-Content -LiteralPath "$KeyFile.pub" -Raw).Trim() }
            else { $pub = "$(Invoke-Quiet { & $keygen -y -f $KeyFile })".Trim(); [IO.File]::WriteAllText("$KeyFile.pub", $pub + "`n") }
        }

        function Add-KeyLine($file, $line) {
            # rewrite as UTF-8 (no BOM): a UTF-16 authorized_keys made with "echo >" in PS 5.1 never works
            $lines = @()
            if (Test-Path $file) { $lines = @(Get-Content -LiteralPath $file | Where-Object { "$_".Trim() -ne '' }) }
            if ($lines -contains $line) { return }
            [IO.File]::WriteAllLines($file, [string[]]($lines + $line))
        }
        Add-KeyLine (Join-Path $SshDir 'authorized_keys') $pub
        # Admin accounts: Windows sshd IGNORES ~\.ssh\authorized_keys and reads this file instead,
        # which must be owned/readable only by Administrators + SYSTEM.
        $adminAk = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
        New-Item -ItemType Directory -Force -Path (Split-Path $adminAk) | Out-Null
        Add-KeyLine $adminAk $pub
        Invoke-Quiet { & icacls.exe $adminAk /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null }
        Ok 'key installed and trusted (user + administrators_authorized_keys)'

        # ---------------------------------------------------------------------
        Step '6/7  Registering this machine in machines.conf'
        if (-not $Name -and (Test-Path $SelfFile)) { $Name = ((Get-Content -LiteralPath $SelfFile -Raw) -replace '\s', '') }
        if (-not $Name -and $tsIp) {
            foreach ($line in (Get-Content -LiteralPath $mc)) {
                $f = (($line -replace '#.*$', '').Trim()) -split '\s+'
                if ($f.Count -ge 4 -and $f[2] -eq $tsIp) { $Name = $f[0]; break }
            }
        }
        if (-not $Name) { $Name = ($env:COMPUTERNAME.ToLower() -replace '[^a-z0-9._-]', '-') }
        if ($Name -notmatch $NameRe) { throw "bad machine name '$Name' - use -Name with letters, digits . _ -" }
        $addr = if ($tsIp) { $tsIp } else { $env:COMPUTERNAME }
        # Is this name already used by ANOTHER machine? (first setup here + same name, different address)
        $takenBy = $null
        foreach ($line in (Get-Content -LiteralPath $mc)) {
            $f = (($line -replace '#.*$', '').Trim()) -split '\s+'
            if ($f.Count -ge 4 -and $f[0] -eq $Name) { $takenBy = $f[2]; break }
        }
        if ($takenBy -and $takenBy -ne $addr -and -not (Test-Path $SelfFile)) {
            if ($NameGiven) { throw "The name '$Name' is already used by another machine ($takenBy) - pick another: -Name SOMETHING" }
            $base = $Name; $k = 2
            while (@(Get-Content -LiteralPath $mc | Where-Object { ((($_ -replace '#.*$', '').Trim()) -split '\s+')[0] -eq "$base-$k" }).Count -gt 0) { $k++ }
            $Name = "$base-$k"
            Warn "the name '$base' is already used by another machine ($takenBy) - this machine is '$Name' (choose with -Name)"
        }
        $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()   # newer stamp wins when lists are merged
        $entry = '{0,-17} {1,-9} {2,-18} {3,-14} {4}' -f $Name, 'windows', $addr, $env:USERNAME, $stamp
        $lines = @(Get-Content -LiteralPath $mc); $found = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $f = (($lines[$i] -replace '#.*$', '').Trim()) -split '\s+'
            if ($f[0] -eq $Name) { $lines[$i] = $entry; $found = $true }
        }
        if (-not $found) { $lines += $entry }
        [IO.File]::WriteAllLines($mc, [string[]]$lines)
        [IO.File]::WriteAllText($SelfFile, $Name)
        Ok "this machine is '$Name' ($($env:USERNAME)@$addr)"

        # ---------------------------------------------------------------------
        Step '7/7  Hotkeys (Start-menu shortcuts)'
        $wsh = New-Object -ComObject WScript.Shell
        $scDir = Join-Path ([Environment]::GetFolderPath('Programs')) 'rdmesh'
        New-Item -ItemType Directory -Force -Path $scDir | Out-Null
        $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $defs = @(
            @{ File = 'rdmesh - connect.lnk'; Args = 'connect --pause'; Key = (Get-Cfg 'WIN_HOTKEY_CONNECT'); Hidden = $false },
            @{ File = 'rdmesh - disconnect.lnk'; Args = 'disconnect --gui'; Key = (Get-Cfg 'WIN_HOTKEY_DISCONNECT'); Hidden = $true },
            @{ File = 'rdmesh - share on.lnk'; Args = 'share on --gui'; Key = (Get-Cfg 'WIN_HOTKEY_SHARE_ON'); Hidden = $true },
            @{ File = 'rdmesh - share off.lnk'; Args = 'share off --gui'; Key = (Get-Cfg 'WIN_HOTKEY_SHARE_OFF'); Hidden = $true }
        )
        foreach ($d in $defs) {
            $lnk = $wsh.CreateShortcut((Join-Path $scDir $d.File))
            $lnk.TargetPath = $psExe
            $style = if ($d.Hidden) { 'Hidden' } else { 'Normal' }
            $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle $style -File `"$RdCli`" $($d.Args)"
            $lnk.WorkingDirectory = $UserHome
            $lnk.WindowStyle = if ($d.Hidden) { 7 } else { 1 }
            $lnk.Hotkey = $d.Key
            $lnk.Description = "rdmesh $($d.Args)"
            $lnk.Save()
            Ok ('{0,-14} -> rdmesh {1}' -f $d.Key, ($d.Args -replace ' --(pause|gui)', ''))
        }
        # old shortcuts with the same hotkey (e.g. the connect.bat / disconnect.bat ones) would fight with these
        function ConvertTo-HotkeyId($k) { ((("$k".ToUpper() -replace 'CONTROL', 'CTRL') -split '\+' | ForEach-Object { $_.Trim() } | Sort-Object) -join '+') }
        $ours = @($defs | ForEach-Object { ConvertTo-HotkeyId $_.Key })
        $places = @('Desktop', 'CommonDesktopDirectory', 'StartMenu', 'CommonStartMenu') |
        ForEach-Object { [Environment]::GetFolderPath($_) } | Where-Object { $_ -and (Test-Path $_) }
        foreach ($f in @(Get-ChildItem -Path $places -Filter '*.lnk' -Recurse -ErrorAction SilentlyContinue)) {
            if ($f.DirectoryName -eq $scDir) { continue }
            $hk = ''; try { $hk = $wsh.CreateShortcut($f.FullName).Hotkey } catch { }
            if ($hk -and ($ours -contains (ConvertTo-HotkeyId $hk))) {
                Warn "old shortcut uses the same hotkey ($hk) - delete it: $($f.FullName)"
            }
        }
        Note 'PuTTY/plink and connect.bat / disconnect.bat are no longer needed.'

        # ---------------------------------------------------------------------
        if (-not $NoSync) {
            Step 'Sharing the machine list with the rest of the mesh'
            & $RdCli sync
            if ($LASTEXITCODE -ne 0) {
                Warn "some machines could not be reached during sync (the '!!' lines above). 'rejected the mesh key' = that machine has a DIFFERENT keys folder; 'unreachable' = it is offline or not in YOUR Tailscale network. Fix that, then run: rdmesh sync"
            }
        }

        # The folder you carry to the next machine must know this machine (and everyone
        # sync just learned about), otherwise machine #2 would never find machine #1.
        if (-not $fromInstalled) {
            try { Copy-Item -LiteralPath $mc -Destination (Join-Path $Bundle 'machines.conf') -Force; Ok "updated machines.conf in $Bundle too - carry THIS folder to the next machine" }
            catch { Warn "couldn't write $Bundle\machines.conf - copy $mc into the folder you carry" }
        }
        Write-Host ''
        & $RdCli list

        Write-Host ''
        Write-Host '====================================================================='
        Write-Host " rdmesh is set up on '$Name'."
        Write-Host ''
        Write-Host ' Hotkeys (on this machine):'
        Write-Host ("   {0,-14} connect to another machine (pick from a list)" -f (Get-Cfg 'WIN_HOTKEY_CONNECT'))
        Write-Host ("   {0,-14} disconnect everything" -f (Get-Cfg 'WIN_HOTKEY_DISCONNECT'))
        Write-Host ("   {0,-14} start sharing this screen" -f (Get-Cfg 'WIN_HOTKEY_SHARE_ON'))
        Write-Host ("   {0,-14} stop sharing this screen" -f (Get-Cfg 'WIN_HOTKEY_SHARE_OFF'))
        Write-Host ' New terminal:  rdmesh list | connect NAME | status | check --all | sync'
        Write-Host (' Others can view this screen only while you share it ({0} ... {1}).' -f (Get-Cfg 'WIN_HOTKEY_SHARE_ON'), (Get-Cfg 'WIN_HOTKEY_SHARE_OFF'))
        if ($NewKey) {
            Write-Host ''
            Write-Host ' FIRST MACHINE: a new mesh key was created in' -ForegroundColor Yellow
            Write-Host "     $(Join-Path $Bundle 'keys')" -ForegroundColor Yellow
            Write-Host ' Copy this WHOLE folder (including keys\) to every other machine and run' -ForegroundColor Yellow
            Write-Host ' setup there. keys\ is a password - never put it on GitHub or a public drive.' -ForegroundColor Yellow
        }
        if ($script:Warnings.Count -gt 0) {
            Write-Host ''
            Write-Host ' Things to look at:'
            foreach ($w in $script:Warnings) { Write-Host "   - $w" }
        }
        Write-Host '====================================================================='
        Exit-Setup 0
    }
    catch {
        Write-Host ("rdmesh: ERROR: " + $_.Exception.Message) -ForegroundColor Red
        Exit-Setup 1
    }
}

function Show-Usage {
    @'
  rdmesh - remote-desktop mesh CLI (Windows side).

    powershell -ExecutionPolicy Bypass -File rdmesh.ps1 setup [OPTIONS]
    rdmesh connect [NAME]       view NAME's screen   (no NAME = pick from a list)
    rdmesh disconnect [NAME]    close viewer + tunnel (no NAME = all)
    rdmesh share on|off         start / stop sharing THIS screen (TightVNC service)
    rdmesh status               what is running on this machine
    rdmesh list                 machines in the mesh (+ local tunnel ports)
    rdmesh check [--all]        test every connection from here (--all = every pair)
    rdmesh sync [--force]       merge machines.conf with every machine, push it back
'@ -split "`n" | ForEach-Object { Write-Output $_.TrimEnd("`r") }
}

# ------------------------------------------------------------------ main
$argv = @($args)
$Gui = $argv -contains '--gui'
$Remote = $argv -contains '--remote'
$Pause = $argv -contains '--pause'
$argv = @($argv | Where-Object { @('--gui', '--remote', '--pause') -notcontains $_ })
$cmd = if ($argv.Count -gt 0) { "$($argv[0])" } else { 'help' }
$a1 = if ($argv.Count -gt 1) { "$($argv[1])" } else { '' }

if ($cmd -eq 'setup') {
    $rest = if ($argv.Count -gt 1) { [string[]]@($argv[1..($argv.Count - 1)] | ForEach-Object { "$_" }) } else { [string[]]@() }
    Invoke-Setup $rest

    # >>> brand.ps1 hook - runs at the end of setup. Fail-soft on purpose:
    # a branding failure must never abort an install or a re-run.
    $rdBrand = Join-Path $PSScriptRoot 'brand.ps1'
    if (-not (Test-Path -LiteralPath $rdBrand)) { $rdBrand = Join-Path (Join-Path $RdHome 'bin') 'brand.ps1' }
    if (Test-Path -LiteralPath $rdBrand) {
        try { & $rdBrand -Apply } catch { Write-Host 'brand.ps1: skipped (sharing still works, names stay stock)' }
    }
    # <<< brand.ps1 hook
    exit 0
}
if ($cmd -in @('help', '-h', '--help')) { Show-Usage; exit 0 }

if (-not (Test-Path -LiteralPath $RunDir)) { New-Item -ItemType Directory -Path $RunDir -Force | Out-Null }

switch ($cmd) {
    { $_ -in 'connect', 'c' } { Invoke-Connect $a1; break }
    { $_ -in 'disconnect', 'd' } { Invoke-Disconnect $a1; break }
    'share' {
        if ($a1 -eq 'on' -or $a1 -eq 'off') { Invoke-Share $a1 } else { Show-Usage; exit 1 }
        break
    }
    'status' { Invoke-Status; break }
    { $_ -in 'list', 'ls' } { Invoke-List; break }
    'check' { Invoke-Check ($a1 -eq '--all'); break }
    'sync' { Invoke-Sync ($a1 -eq '--force'); break }
    'ping' { Invoke-Ping; break }
    '_merge' { Add-MachinesFrom $a1; break }       # used by setup / old syncs
    '_exchange' {
        # used by sync on other machines
        [void](Add-MachinesFrom $a1)
        Write-Output 'RDMESH_LIST_BEGIN'; Get-Content -LiteralPath $MachinesFile; Write-Output 'RDMESH_LIST_END'
        break
    }
    '_get' { $Cfg[$a1]; break }                     # used by setup
    default { Show-Usage; exit 1 }
}
