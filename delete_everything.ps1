# 1. Stop rdmesh tunnels, VNC, and Tailscale processes/services
Get-CimInstance Win32_Process -Filter "Name='ssh.exe'" -ErrorAction SilentlyContinue |
Where-Object { $_.CommandLine -like '*tunnel-*.log*' } |
ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

foreach ($p in @('tvnserver', 'tvnviewer', 'sessmgr', 'sessview', 'tailscale-ipn', 'tailscaled')) {
    Get-Process -Name $p -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

$tsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
if (Test-Path $tsExe) { & $tsExe logout 2>$null }

foreach ($svc in @('SessMgr', 'tvnserver', 'Tailscale')) {
    if (Get-Service -Name $svc -ErrorAction SilentlyContinue) {
        Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
    }
}
foreach ($svc in @('SessMgr', 'tvnserver')) {
    if (Get-Service -Name $svc -ErrorAction SilentlyContinue) { & sc.exe delete $svc | Out-Null }
}

# 2. Uninstall Tailscale and TightVNC via MSI
$tvnBak = Get-ChildItem $env:ProgramFiles -Directory -Filter 'TightVNC.bak-*' -ErrorAction SilentlyContinue | Select-Object -First 1
if ($tvnBak -and -not (Test-Path "$env:ProgramFiles\TightVNC")) {
    Move-Item -LiteralPath $tvnBak.FullName -Destination "$env:ProgramFiles\TightVNC" -Force
}

$unKeys = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue
foreach ($pattern in @('^Tailscale$', 'TightVNC|Session Support Components')) {
    $app = $unKeys | Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -match $pattern } | Select-Object -First 1
    if ($app) { Start-Process msiexec.exe -ArgumentList "/x `"$($app.PSChildName)`" /qn /norestart" -Wait }
}

# 3. Remove leftover folders, shortcuts, and registry keys
$dirs = @(
    "$env:ProgramFiles\TightVNC",
    "$env:ProgramFiles\Common Files\Microsoft Shared\Session",
    "$env:ProgramData\SessionSupport",
    "$env:ProgramFiles\Tailscale",
    "$env:ProgramData\Tailscale",
    "$env:LOCALAPPDATA\Tailscale",
    "$env:USERPROFILE\.rdmesh",
    "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\rdmesh",
    "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\TightVNC",
    "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Session"
)
foreach ($d in $dirs) {
    if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
}
Get-ChildItem $env:ProgramFiles -Directory -Filter 'TightVNC.bak-*' -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
Get-ChildItem "$env:ProgramFiles\Common Files\Microsoft Shared" -Directory -Filter 'Session.bak-*' -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

foreach ($rk in @('HKLM:\SOFTWARE\TightVNC', 'HKLM:\SOFTWARE\WOW6432Node\TightVNC', 'HKLM:\SOFTWARE\Session Manager')) {
    if (Test-Path $rk) { Remove-Item -Path $rk -Recurse -Force -ErrorAction SilentlyContinue }
}

# 4. Clean User PATH, rdmesh-ssh firewall rule, and rdmesh SSH key only
$binDir = Join-Path $env:USERPROFILE '.rdmesh\bin'
$oldPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if ($oldPath) {
    $newPath = (($oldPath -split ';') | Where-Object { $_ -and ($_ -ine $binDir) }) -join ';'
    [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
}

Remove-NetFirewallRule -Name 'rdmesh-ssh' -ErrorAction SilentlyContinue

$pubFile = Join-Path $env:USERPROFILE '.ssh\rdmesh_ed25519.pub'
$pubKey = if (Test-Path -LiteralPath $pubFile) { (Get-Content -LiteralPath $pubFile -Raw).Trim() } else { '' }
foreach ($ak in @(
        (Join-Path $env:USERPROFILE '.ssh\authorized_keys'),
        (Join-Path $env:ProgramData 'ssh\administrators_authorized_keys')
    )) {
    if (Test-Path -LiteralPath $ak) {
        $kept = @(Get-Content -LiteralPath $ak | Where-Object {
                $line = "$_".Trim()
                $line -and ($line -ne $pubKey) -and ($line -notmatch 'rdmesh-mesh-key')
            })
        if ($kept.Count -gt 0) { [IO.File]::WriteAllLines($ak, [string[]]$kept) }
        else { Remove-Item -LiteralPath $ak -Force }
    }
}
Remove-Item -LiteralPath (Join-Path $env:USERPROFILE '.ssh\rdmesh_ed25519') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $pubFile -Force -ErrorAction SilentlyContinue