# =====================================================================
#  rdmesh setup - Windows 10 / 11.
#  Easiest: double-click windows\setup.bat (it asks for admin rights).
#  Or from an ELEVATED PowerShell:
#     powershell -NoProfile -ExecutionPolicy Bypass -File windows\setup.ps1 [-Name NAME] [-NoSync] [-NewMesh]
#  Safe to re-run any time.
#  ASCII-only on purpose (Windows PowerShell 5.1 + non-ASCII = broken quotes).
# =====================================================================
param([string]$Name = '', [switch]$NoSync, [switch]$NewMesh)
$ErrorActionPreference = 'Stop'
$NameGiven = [bool]$Name

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Bundle = Split-Path -Parent $Here
$RdHome = Join-Path $env:USERPROFILE '.rdmesh'
$BinDir = Join-Path $RdHome 'bin'
$RdCli = Join-Path $BinDir 'rdmesh.ps1'
$SshDir = Join-Path $env:USERPROFILE '.ssh'
$KeyFile = Join-Path $SshDir 'rdmesh_ed25519'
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

$Me = [Security.Principal.WindowsIdentity]::GetCurrent()
$MySid = $Me.User.Value
if (-not (New-Object Security.Principal.WindowsPrincipal $Me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Please run setup as Administrator: double-click windows\setup.bat' -ForegroundColor Red; exit 1
}
if (-not (Test-Path (Join-Path $Bundle 'mesh.conf')) -or -not (Test-Path (Join-Path $Here 'rdmesh.ps1'))) {
    Write-Host 'Run me from inside the rdmesh folder (windows\setup.ps1).' -ForegroundColor Red; exit 1
}

# Joining an existing mesh needs ITS key. If this folder lists other machines but has no
# keys\, setup would create a second, unrelated key: those machines would reject this one.
if (-not (Test-Path (Join-Path $Bundle 'keys\rdmesh_ed25519')) -and -not $NewMesh -and (Test-Path (Join-Path $Bundle 'machines.conf'))) {
    $myIp = ''
    $tsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path $tsExe) { $myIp = "$(Invoke-Quiet { & $tsExe ip -4 2>$null | Select-Object -First 1 })".Trim() }
    $myName = ''
    $sf = Join-Path $RdHome 'self'
    if (Test-Path $sf) { $myName = ((Get-Content -LiteralPath $sf -Raw) -replace '\s', '') }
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
        Write-Host '(Starting a completely separate mesh instead? Run setup.ps1 with -NewMesh)'
        exit 1
    }
}

# ---------------------------------------------------------------------
Step "1/7  Installing rdmesh into $RdHome"
New-Item -ItemType Directory -Force -Path $BinDir, (Join-Path $RdHome 'run') | Out-Null
Copy-Item -LiteralPath (Join-Path $Here 'rdmesh.ps1') -Destination $RdCli -Force
Set-Content -LiteralPath (Join-Path $BinDir 'rdmesh.cmd') -Encoding ASCII `
    -Value '@powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0rdmesh.ps1" %*'
Get-ChildItem -LiteralPath $BinDir | Unblock-File -ErrorAction SilentlyContinue   # drop "downloaded from internet" mark
$conf = Join-Path $RdHome 'mesh.conf'
if (Test-Path $conf) { Ok 'kept your existing mesh.conf' } else { Copy-Item (Join-Path $Bundle 'mesh.conf') $conf; Ok 'mesh.conf installed' }
$mc = Join-Path $RdHome 'machines.conf'
if (Test-Path $mc) { $n = & $RdCli _merge (Join-Path $Bundle 'machines.conf'); Ok "machines.conf merged ($n new machine(s) from this folder)" }
else { Copy-Item (Join-Path $Bundle 'machines.conf') $mc; Ok 'machines.conf installed' }
$up = [Environment]::GetEnvironmentVariable('Path', 'User'); if (-not $up) { $up = '' }
if (($up -split ';') -notcontains $BinDir) {
    [Environment]::SetEnvironmentVariable('Path', ($up.TrimEnd(';') + ';' + $BinDir).TrimStart(';'), 'User')
}
Ok "command 'rdmesh' available in NEW terminal windows"
function Get-Cfg($k) { "$(& $RdCli _get $k)".Trim() }

# ---------------------------------------------------------------------
Step '2/7  OpenSSH client + server (built into Windows; replaces PuTTY/plink)'
$sshExe = Join-Path $env:WINDIR 'System32\OpenSSH\ssh.exe'
if (-not (Test-Path $sshExe)) {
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
    RfbPort = $vncPort; AcceptHttpConnections = 0; AlwaysShared = 1 }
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
    } catch { return 'closed' } finally { $c.Close() }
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
$keySrc = Join-Path $Bundle 'keys\rdmesh_ed25519'
if (-not (Test-Path $keySrc)) {
    New-Item -ItemType Directory -Force -Path (Split-Path $keySrc) | Out-Null
    # one raw argument string so the empty passphrase -N "" survives every PowerShell version
    $p = Start-Process -FilePath $keygen -ArgumentList ('-q -t ed25519 -N "" -C rdmesh-mesh-key -f "' + $keySrc + '"') -NoNewWindow -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw 'ssh-keygen failed' }
    $NewKey = $true
    Ok "generated a NEW mesh key in $(Split-Path $keySrc) (this is your first machine)"
}
function Set-PrivateAcl($path) {
    # Windows ssh refuses keys other users can read ("UNPROTECTED PRIVATE KEY FILE")
    Invoke-Quiet { & icacls.exe $path /inheritance:r /grant:r "*${MySid}:F" /grant:r '*S-1-5-18:F' /grant:r '*S-1-5-32-544:F' | Out-Null }
}
New-Item -ItemType Directory -Force -Path $SshDir | Out-Null
if (Test-Path $KeyFile) { Set-PrivateAcl $KeyFile }
[IO.File]::WriteAllText($KeyFile, ([IO.File]::ReadAllText($keySrc) -replace "`r`n", "`n"))
Set-PrivateAcl $KeyFile
if (Test-Path "$keySrc.pub") { $pub = (Get-Content -LiteralPath "$keySrc.pub" -Raw).Trim() }
else { $pub = "$(Invoke-Quiet { & $keygen -y -f $KeyFile })".Trim() }
[IO.File]::WriteAllText("$KeyFile.pub", $pub + "`n")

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
$selfFile = Join-Path $RdHome 'self'
if (-not $Name -and (Test-Path $selfFile)) { $Name = ((Get-Content -LiteralPath $selfFile -Raw) -replace '\s', '') }
if (-not $Name -and $tsIp) {
    foreach ($line in (Get-Content -LiteralPath $mc)) {
        $f = (($line -replace '#.*$', '').Trim()) -split '\s+'
        if ($f.Count -ge 4 -and $f[2] -eq $tsIp) { $Name = $f[0]; break }
    }
}
if (-not $Name) { $Name = ($env:COMPUTERNAME.ToLower() -replace '[^a-z0-9._-]', '-') }
if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "bad machine name '$Name' - use -Name with letters, digits . _ -" }
$addr = if ($tsIp) { $tsIp } else { $env:COMPUTERNAME }
# Is this name already used by ANOTHER machine? (first setup here + same name, different address)
$takenBy = $null
foreach ($line in (Get-Content -LiteralPath $mc)) {
    $f = (($line -replace '#.*$', '').Trim()) -split '\s+'
    if ($f.Count -ge 4 -and $f[0] -eq $Name) { $takenBy = $f[2]; break }
}
if ($takenBy -and $takenBy -ne $addr -and -not (Test-Path $selfFile)) {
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
[IO.File]::WriteAllText($selfFile, $Name)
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
    $lnk.WorkingDirectory = $env:USERPROFILE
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
try { Copy-Item -LiteralPath $mc -Destination (Join-Path $Bundle 'machines.conf') -Force; Ok "updated machines.conf in $Bundle too - carry THIS folder to the next machine" }
catch { Warn "couldn't write $Bundle\machines.conf - copy $mc into the folder you carry" }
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
    Write-Host "     $(Split-Path $keySrc)" -ForegroundColor Yellow
    Write-Host ' Copy this WHOLE folder (including keys\) to every other machine and run' -ForegroundColor Yellow
    Write-Host ' setup there. keys\ is a password - never put it on GitHub or a public drive.' -ForegroundColor Yellow
}
if ($script:Warnings.Count -gt 0) {
    Write-Host ''
    Write-Host ' Things to look at:'
    foreach ($w in $script:Warnings) { Write-Host "   - $w" }
}
Write-Host '====================================================================='
