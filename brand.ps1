<#
=====================================================================
 brand.ps1 - make the TightVNC layer of rdmesh look like a Windows
             OS component. Windows side only. Linux is untouched.
=====================================================================
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$Verify,
    [switch]$Restore,
    [switch]$Force,
    [switch]$Hook,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# ---------------------------------------------------------------- names
$SrvOld = 'tvnserver.exe'; $SrvNew = 'sessmgr.exe'
$VwOld = 'tvnviewer.exe'; $VwNew = 'sessview.exe'
$SvcOld = 'tvnserver'; $SvcNew = 'SessMgr'
$SvcDnOld = 'TightVNC Server'
$SvcDnNew = 'Session Manager Service'
$SvcDescNew = 'Maintains console session state and serves desktop composition to local clients.'
$ExeDescSrv = 'Session Manager'
$ExeDescVw = 'Session Viewer'
$Company = 'Microsoft'
$Product = 'Windows'
$Copyright = 'Copyright (C) Microsoft Corporation'
$VerLong = '10.0.26100.1'
$VerShort = '10.0.0'
$NewDir = Join-Path $env:ProgramFiles 'Common Files\Microsoft Shared\Session'
$BrandRoot = Join-Path $env:ProgramData 'SessionSupport'
$StateFile = Join-Path $BrandRoot 'state.json'
$BackupRoot = Join-Path $BrandRoot 'backup'
$ManifestFile = Join-Path $BackupRoot 'manifest.json'

function Write-Step($m) { Write-Host ("  " + $m) }
function Write-Ok($m) { Write-Host ("  [ok]   " + $m) -ForegroundColor Green }
function Write-Warn2($m) { Write-Host ("  [warn] " + $m) -ForegroundColor Yellow }
function Write-Bad($m) { Write-Host ("  [FAIL] " + $m) -ForegroundColor Red }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------- BINARY BRANDING
function Set-Utf16InPlace {
    param([string]$Path, $Pairs)
    if (-not (Test-Path $Path)) { return 0 }
    $b = [IO.File]::ReadAllBytes($Path); $enc = [Text.Encoding]::Unicode; $n = 0
    foreach ($pair in $Pairs) {
        $old = [string]$pair[0]; $new = [string]$pair[1]
        if ($new.Length -gt $old.Length) { continue }
        $s = $enc.GetString($b); $i = 0
        while (($i = $s.IndexOf($old, $i, [StringComparison]::Ordinal)) -ge 0) {
            [Array]::Copy($enc.GetBytes($new.PadRight($old.Length, [char]0)), 0, $b, $i * 2, $old.Length * 2)
            $i += $old.Length; $n++
        }
    }
    [IO.File]::WriteAllBytes($Path, $b)
    return $n
}

$BinaryMap = @(
    , @('TightVNC Server', 'Session Manager'),
    , @('TightVNC Viewer', 'Session Viewer'),
    , @('GlavSoft LLC.', 'Microsoft'),
    , @('GlavSoft LLC', 'Microsoft'),
    , @('TightVNC', 'Windows'),
    , @('tightvnc', 'windows'),
    , @('tvnserver.exe', 'sessmgr.exe'),
    , @('tvnviewer.exe', 'sessview.exe'),
    , @('tvnserver', 'sessmgr'),
    , @('tvnviewer', 'sessview'),
    , @('2.8.91', '10.0.0'),
    , @('2.8.81', '10.0.0')
)

# ---------------------------------------------------------------- PE work
function Get-PeLayout {
    param([byte[]]$B)
    if ($B.Length -lt 0x80) { throw 'file too small' }
    $e = [BitConverter]::ToInt32($B, 0x3C)
    if ($e -le 0 -or ($e + 0x60) -ge $B.Length) { throw 'bad e_lfanew' }
    if ([BitConverter]::ToUInt32($B, $e) -ne 0x00004550) { throw 'no PE signature' }
    $nsec = [BitConverter]::ToUInt16($B, $e + 6)
    $soh = [BitConverter]::ToUInt16($B, $e + 20)
    $magic = [BitConverter]::ToUInt16($B, $e + 24)
    if ($magic -eq 0x20b) { $dd = $e + 24 + 112 }
    elseif ($magic -eq 0x10b) { $dd = $e + 24 + 96 }
    else { throw 'bad optional header magic' }
    $secs = @()
    for ($i = 0; $i -lt $nsec; $i++) {
        $o = $e + 24 + $soh + ($i * 40)
        if ($o + 40 -gt $B.Length) { break }
        $nm = [Text.Encoding]::ASCII.GetString($B, $o, 8).TrimEnd([char]0)
        $secs += [pscustomobject]@{
            Name    = $nm
            VS      = [BitConverter]::ToUInt32($B, $o + 8)
            VA      = [BitConverter]::ToUInt32($B, $o + 12)
            RawSize = [BitConverter]::ToUInt32($B, $o + 16)
            Raw     = [BitConverter]::ToUInt32($B, $o + 20)
        }
    }
    [pscustomobject]@{ DataDir = $dd; Sections = $secs }
}

function Get-RvaOffset {
    param($Layout, [uint32]$Rva)
    foreach ($s in $Layout.Sections) {
        if ($Rva -ge $s.VA -and $Rva -lt ($s.VA + $s.VS)) {
            return [int]($s.Raw + ($Rva - $s.VA))
        }
    }
    return -1
}
function Clear-Signature {
    param([byte[]]$B, $Layout)
    $off = $Layout.DataDir + (4 * 8)
    if ($off + 8 -gt $B.Length) { throw 'optional header too short' }
    for ($i = 0; $i -lt 8; $i++) { $B[$off + $i] = 0 }
    $true
}

function Get-VsDataOffset {
    param([byte[]]$B, $Layout)
    $r = @($Layout.Sections | Where-Object { $_.Name -eq '.rsrc' })
    if ($r.Count -eq 0) { return -1 }
    $base = [int]$r[0].Raw
    $o = $base
    $n = [BitConverter]::ToUInt16($B, $o + 12) + [BitConverter]::ToUInt16($B, $o + 14)
    $typeDir = -1
    for ($i = 0; $i -lt $n; $i++) {
        $e = $o + 16 + ($i * 8)
        if (([BitConverter]::ToUInt32($B, $e) -band 0xFFFF) -eq 16) {
            $typeDir = $base + ([BitConverter]::ToUInt32($B, $e + 4) -band 0x7FFFFFFF); break
        }
    }
    if ($typeDir -lt 0) { return -1 }
    $o = $typeDir
    $n = [BitConverter]::ToUInt16($B, $o + 12) + [BitConverter]::ToUInt16($B, $o + 14)
    $nameDir = -1
    for ($i = 0; $i -lt $n; $i++) {
        $e = $o + 16 + ($i * 8)
        if (([BitConverter]::ToUInt32($B, $e) -band 0xFFFF) -eq 1) {
            $nameDir = $base + ([BitConverter]::ToUInt32($B, $e + 4) -band 0x7FFFFFFF); break
        }
    }
    if ($nameDir -lt 0) { return -1 }
    $o = $nameDir
    $n = [BitConverter]::ToUInt16($B, $o + 12) + [BitConverter]::ToUInt16($B, $o + 14)
    if ($n -lt 1) { return -1 }
    $entry = $base + ([BitConverter]::ToUInt32($B, $o + 16 + 4) -band 0x7FFFFFFF)
    if ($entry + 8 -gt $B.Length) { return -1 }
    [BitConverter]::ToUInt32($B, $entry)
}

function Find-VsString {
    param([byte[]]$B, [int]$Start, [int]$End, [string]$Key)
    $o = $Start
    while ($o + 6 -le $End) {
        $wl = [BitConverter]::ToUInt16($B, $o)
        $vl = [BitConverter]::ToUInt16($B, $o + 2)
        if ($wl -lt 6) { break }
        $k = $o + 6
        $sb = New-Object Text.StringBuilder
        while ($k + 1 -lt $End) {
            $c = [BitConverter]::ToUInt16($B, $k)
            if ($c -eq 0) { break }
            [void]$sb.Append([char]$c); $k += 2
        }
        $name = $sb.ToString()
        $valOff = $k + 2
        while ((($valOff - $o) % 4) -ne 0) { $valOff++ }
        if ($name -eq $Key) { return [pscustomobject]@{ Off = $valOff; Chars = $vl } }
        $childEnd = $o + $wl
        if ($childEnd -le $o -or $childEnd -gt $End) { break }
        if ($name -match '^(VS_VERSION_INFO|StringFileInfo|VarFileInfo|[0-9A-Fa-f]{8})$') {
            $cs = $valOff
            if ($name -eq 'VS_VERSION_INFO') { $cs = $valOff + $vl }
            while ((($cs - $o) % 4) -ne 0) { $cs++ }
            $inner = Find-VsString -B $B -Start ([int]$cs) -End ([int]$childEnd) -Key $Key
            if ($inner) { return $inner }
        }
        $o = $childEnd
        while (($o % 4) -ne 0) { $o++ }
    }
    $null
}

function Set-VsValue {
    param([byte[]]$B, $Hit, [string[]]$Candidates)
    if (-not $Hit) { return $false }
    $slot = [int]$Hit.Chars - 1
    if ($slot -lt 1) { return $false }
    foreach ($c in $Candidates) {
        if ([string]::IsNullOrEmpty($c)) { continue }
        if ($c.Length -gt $slot) { continue }
        $bytes = [Text.Encoding]::Unicode.GetBytes($c)
        [Array]::Copy($bytes, 0, $B, $Hit.Off, $bytes.Length)
        for ($i = $Hit.Off + $bytes.Length; $i -lt $Hit.Off + ($Hit.Chars * 2); $i++) { $B[$i] = 0 }
        return $true
    }
    $false
}

function Set-ExeIdentity {
    param([string]$Path, [string]$NewName, [string]$Description)
    Write-Step ("metadata: " + (Split-Path -Leaf $Path))
    $bytes = [IO.File]::ReadAllBytes($Path)
    $layout = Get-PeLayout -B $bytes
    [void](Clear-Signature -B $bytes -Layout $layout)
    $dataRva = Get-VsDataOffset -B $bytes -Layout $layout
    if ($dataRva -lt 0) { Write-Warn2 'no version resource'; $entryOff = -1 }
    else {
        $entryOff = Get-RvaOffset -Layout $layout -Rva $dataRva
        if ($entryOff -lt 0) { Write-Warn2 'version resource not mappable'; $entryOff = -1 }
        else {
            $vsOff = Get-RvaOffset -Layout $layout -Rva ([BitConverter]::ToUInt32($bytes, $entryOff))
            $vsSize = [BitConverter]::ToUInt32($bytes, $entryOff + 4)
            if ($vsOff -lt 0) { Write-Warn2 'version resource not mappable'; $vsOff = -1 }
            else {
                $end = [Math]::Min([int]($vsOff + $vsSize), $bytes.Length)
                $map = [ordered]@{
                    'CompanyName'      = @($Company)
                    'ProductName'      = @($Product)
                    'FileDescription'  = @($Description)
                    'InternalName'     = @([IO.Path]::GetFileNameWithoutExtension($NewName))
                    'OriginalFilename' = @($NewName)
                    'LegalCopyright'   = @($Copyright, 'Copyright (C) Microsoft')
                    'FileVersion'      = @($VerLong, $VerShort)
                    'ProductVersion'   = @($VerLong, $VerShort)
                }
                foreach ($k in $map.Keys) {
                    $hit = Find-VsString -B $bytes -Start $vsOff -End $end -Key $k
                    if (-not (Set-VsValue -B $bytes -Hit $hit -Candidates $map[$k])) {
                        Write-Warn2 ("slot too small: " + $k)
                    }
                }
            }
        }
    }
    if ($DryRun) { return }
    [IO.File]::WriteAllBytes($Path, $bytes)
}

# ---------------------------------------------------------------- discovery
function Get-VncService {
    $all = Get-CimInstance Win32_Service
    $hit = $all | Where-Object { $_.PathName -and $_.PathName -match '(?i)tvnserver\.exe' }
    if (-not $hit) { $hit = $all | Where-Object { $_.PathName -and $_.PathName -match '(?i)\\TightVNC\\' } }
    if (-not $hit) { $hit = $all | Where-Object { $_.Name -eq $SvcOld -or $_.Name -eq $SvcNew } }
    @($hit)[0]
}

function Split-ServicePath {
    param([string]$Raw)
    $raw = $Raw.Trim() -replace '^\\\?\?\\', ''
    if ($raw.StartsWith('"')) {
        $q = $raw.IndexOf('"', 1)
        if ($q -lt 0) { throw 'unbalanced quotes' }
        return [pscustomobject]@{ Exe = $raw.Substring(1, $q - 1); Tail = $raw.Substring($q + 1).Trim() }
    }
    $i = $raw.IndexOf(' -')
    if ($i -lt 0) { return [pscustomobject]@{ Exe = $raw; Tail = '' } }
    [pscustomobject]@{ Exe = $raw.Substring(0, $i).Trim(); Tail = $raw.Substring($i).Trim() }
}

function Get-RdScript {
    foreach ($p in @((Join-Path $env:USERPROFILE '.rdmesh\bin\rdmesh.ps1'),
            (Join-Path $PSScriptRoot 'rdmesh.ps1'),
            (Join-Path $PSScriptRoot 'windows\rdmesh.ps1'))) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $null
}

function Export-RegKey {
    param([string]$Path, [string]$FileName)
    $e = [pscustomobject]@{ path = $Path; file = $FileName; state = 'present'; error = '' }
    if (-not (Test-Path -LiteralPath $Path)) { $e.state = 'absent'; return $e }
    $regPath = $Path -replace '^Microsoft\.PowerShell\.Core\\Registry::', ''
    $regPath = $regPath -replace '^HKLM:\\', 'HKLM\'
    $regPath = $regPath -replace '^HKCU:\\', 'HKCU\'
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $file = Join-Path $BackupRoot $FileName
        $err = @(& reg.exe export $regPath $file /y 2>&1)
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $file)) {
            $e.state = 'failed'; $e.error = (($err | ForEach-Object { "$_" }) -join ' ').Trim()
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        }
    }
    finally { $ErrorActionPreference = $old }
    return $e
}

function Get-Prop($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

# ---------------------------------------------------------------- manifest
function Save-Manifest {
    param($Svc, [string]$OldDir, [string]$OldExe, [string]$Tail)
    if (-not (Test-Path $BackupRoot)) { New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null }
    $rd = Get-RdScript
    $m = [ordered]@{
        Captured = (Get-Date).ToString('s'); Service = $Svc.Name; DisplayName = $Svc.DisplayName; Description = $Svc.Description; StartMode = $Svc.StartMode; Account = $Svc.StartName; ImagePath = $Svc.PathName; OldExe = $OldExe; OldDir = $OldDir; Tail = $Tail; RdScript = $rd
    }
    $regItems = New-Object System.Collections.ArrayList
    [void]$regItems.Add((Export-RegKey 'HKLM:\SOFTWARE\TightVNC' 'config-64.reg'))
    [void]$regItems.Add((Export-RegKey 'HKLM:\SOFTWARE\WOW6432Node\TightVNC' 'config-32.reg'))
    $m['reg'] = @($regItems)
    $m | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ManifestFile -Encoding UTF8
}

function Read-State {
    if (Test-Path -LiteralPath $StateFile) { Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json } else { $null }
}

# ---------------------------------------------------------------- registry
function Invoke-RebrandRegistry {
    $oldKey = 'HKLM:\SOFTWARE\TightVNC'
    $newKey = 'HKLM:\SOFTWARE\Session Manager'
    if (Test-Path $oldKey) {
        if (Test-Path $newKey) { Remove-Item $newKey -Recurse -Force }
        Copy-Item $oldKey $newKey -Recurse -Force
        Write-Ok 'config key copied to SOFTWARE\Session Manager'
    }
    $unRoot = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($k in (Get-ChildItem $unRoot -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if (-not $p) { continue }
        $hit = (@((Get-Prop $p 'DisplayName'), (Get-Prop $p 'InstallLocation'), (Get-Prop $p 'DisplayIcon')) -join '|')
        if ($hit -match '(?i)tightvnc') {
            New-ItemProperty -Path $k.PSPath -Name 'DisplayName' -Value 'Session Support Components' -PropertyType String -Force | Out-Null
            New-ItemProperty -Path $k.PSPath -Name 'Publisher' -Value 'Microsoft Corporation' -PropertyType String -Force | Out-Null
            New-ItemProperty -Path $k.PSPath -Name 'InstallLocation' -Value ($NewDir + '\') -PropertyType String -Force | Out-Null
            $icon = Join-Path $NewDir $SrvNew
            New-ItemProperty -Path $k.PSPath -Name 'DisplayIcon' -Value ($icon + ',0') -PropertyType String -Force | Out-Null
            Write-Ok ('uninstall entry re-branded: ' + $k.PSChildName)
        }
    }
}

function Invoke-RebrandFirewall {
    $rules = @(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { ($_.DisplayName -match '(?i)tightvnc') -or ($_.Group -match '(?i)tightvnc') })
    if ($rules.Count -eq 0) { Write-Step 'no firewall rules'; return }
    $app = Join-Path $NewDir $SrvNew
    $rules | ForEach-Object {
        try { Set-NetFirewallRule -Name $_.Name -NewDisplayName $SvcDnNew -Program $app -ErrorAction Stop; Write-Ok ('firewall rule re-pointed: ' + $_.DisplayName) }
        catch { Write-Warn2 ('firewall rule left: ' + $_.DisplayName) }
    }
}

function Invoke-RebrandShortcuts {
    $roots = @( (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'), [Environment]::GetFolderPath('CommonDesktopDirectory'), [Environment]::GetFolderPath('StartMenu'), [Environment]::GetFolderPath('Desktop') ) | Select-Object -Unique
    $sh = New-Object -ComObject WScript.Shell
    $n = 0
    foreach ($root in $roots) {
        foreach ($lnk in @(Get-ChildItem -LiteralPath $root -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
            if ($lnk.FullName -notmatch '(?i)tightvnc' -and (Split-Path -Leaf $lnk.FullName) -notmatch '(?i)tightvnc') {
                $t = $sh.CreateShortcut($lnk.FullName).TargetPath
                if (-not $t -or $t -notmatch '(?i)tightvnc') { continue }
            }
            $s = $sh.CreateShortcut($lnk.FullName)
            $isViewer = ($s.TargetPath -match '(?i)tvnviewer')
            $leafNew = if ($isViewer) { 'Session Viewer.lnk' } else { 'Session Manager.lnk' }
            $target = if ($isViewer) { $VwNew } else { $SrvNew }
            $s.TargetPath = Join-Path $NewDir $target
            $s.WorkingDirectory = $NewDir
            $s.Save()
            # Collision Fix: Delete before rename
            if (Test-Path (Join-Path (Split-Path -Parent $lnk.FullName) $leafNew)) { Remove-Item (Join-Path (Split-Path -Parent $lnk.FullName) $leafNew) -Force }
            Rename-Item -LiteralPath $lnk.FullName -NewName $leafNew -Force
            $n++
        }
    }
    Get-ChildItem -Path $roots -Directory -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '(?i)tightvnc' } | ForEach-Object { try { Rename-Item -LiteralPath $_.FullName -NewName 'Session' -Force } catch { } }
    if ($n) { Write-Ok "$n shortcut(s) renamed" }
}

function Invoke-PatchRdScript {
    param([string]$Path, [switch]$Undo)
    if (-not $Path) { return }
    $bak = "$Path.stock"
    if ($Undo) { if (Test-Path $bak) { Copy-Item -LiteralPath $bak -Destination $Path -Force }; return }
    $text = Get-Content -LiteralPath $Path -Raw
    $text = $text -replace '(?i)C:\\Program Files\\TightVNC\\', ($NewDir + '\')
    $text = $text -replace '(?i)' + [regex]::Escape($VwOld), $VwNew
    $text = $text -replace "'tvnserver'", '(Get-RdSvcName)'
    $text = $text -replace '(?i)' + [regex]::Escape($SrvOld), $SrvNew
    $tmp = [IO.Path]::GetTempFileName()
    [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding $false))
    Copy-Item -LiteralPath $tmp -Destination $Path -Force
    Remove-Item $tmp -Force
    Write-Ok 'rdmesh.ps1 re-pointed'
}

# ---------------------------------------------------------------- apply
function Invoke-Apply {
    Write-Host 'brand: apply' -ForegroundColor Cyan
    $state = Read-State
    if ($state -and $state.Applied -and (Test-Path (Join-Path $NewDir $SrvNew)) -and -not $Force) {
        Write-Ok 'already applied - verifying'
        return (Invoke-VerifyInternal)
    }

    $svc = Get-VncService
    if (-not $svc) { Write-Bad 'no service found'; return 1 }
    $sp = Split-ServicePath $svc.PathName
    $oldExe = $sp.Exe; $tail = $sp.Tail; $oldDir = Split-Path -Parent $oldExe

    if (-not (Test-Path $BackupRoot)) { New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null }
    Save-Manifest -Svc $svc -OldDir $oldDir -OldExe $oldExe -Tail $tail

    # 1. Binary Branding (The Chemist's Step)
    $stage = Join-Path ([IO.Path]::GetTempPath()) ('brand-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    Copy-Item -Path (Join-Path $oldDir '*') -Destination $stage -Recurse -Force
    foreach ($f in @(Get-ChildItem -LiteralPath $stage -Recurse -File)) {
        $leaf = $f.Name
        if ($leaf -match '(?i)^tvnserver.*\.exe$') { 
            Set-Utf16InPlace -Path $f.FullName -Pairs $BinaryMap
            Rename-Item -LiteralPath $f.FullName -NewName $SrvNew -Force; continue 
        }
        if ($leaf -match '(?i)^tvnviewer.*\.exe$') { 
            Set-Utf16InPlace -Path $f.FullName -Pairs $BinaryMap
            Rename-Item -LiteralPath $f.FullName -NewName $VwNew -Force; continue 
        }
    }

    # 2. Stop and Swap
    $svcObj = Get-Service -Name $svc.Name -ErrorAction SilentlyContinue
    if ($svcObj) { Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue }
    $bakDir = $oldDir + '.bak-' + (Get-Date).ToString('yyyyMMddHHmmss')
    Move-Item -LiteralPath $oldDir -Destination $bakDir -Force
    if (Test-Path $NewDir) { Remove-Item -LiteralPath $NewDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $NewDir) | Out-Null
    Move-Item -LiteralPath $stage -Destination $NewDir -Force

    # 3. Service Recreation (Fixes ImagePath)
    $bin = '"' + (Join-Path $NewDir $SrvNew) + '"'
    if ($tail) { $bin = $bin + ' ' + $tail }
    if (Get-Service -Name $SvcNew -ErrorAction SilentlyContinue) { & sc.exe delete $SvcNew | Out-Null }
    New-Service -Name $SvcNew -BinaryPathName $bin -DisplayName $SvcDnNew -Description $SvcDescNew -StartupType Automatic | Out-Null
    Start-Service -Name $SvcNew
    if ($svc.Name -ne $SvcNew) { & sc.exe delete $svc.Name | Out-Null }

    try { Invoke-RebrandRegistry } catch { }
    try { Invoke-RebrandFirewall } catch { }
    try { Invoke-RebrandShortcuts } catch { }
    try { Invoke-PatchRdScript -Path (Get-RdScript) } catch { }

    [ordered]@{ Applied = $true; When = (Get-Date).ToString('s'); NewDir = $NewDir } | ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding UTF8
    Invoke-VerifyInternal
}

# ---------------------------------------------------------------- verify
function Invoke-VerifyInternal {
    $script:Fails = 0
    $newExe = Join-Path $NewDir $SrvNew
    $svc = Get-Service -Name $SvcNew -ErrorAction SilentlyContinue
    $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($newExe)

    function Assert-Row($Name, $Good, $Detail) {
        if ($Good) { Write-Ok $Name } else { Write-Bad ($Name + ' -> ' + $Detail); $script:Fails++ }
    }

    Assert-Row 'server exe renamed' (Test-Path $newExe) $NewDir
    Assert-Row 'server description' ($vi.FileDescription -eq $ExeDescSrv) $vi.FileDescription
    Assert-Row 'server company' ($vi.CompanyName -eq $Company) $vi.CompanyName
    Assert-Row 'server OriginalFilename' ($vi.OriginalFilename -eq $SrvNew) $vi.OriginalFilename
    Assert-Row 'service running' ($svc -and $svc.Status -eq 'Running') $SvcNew

    $un = @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue | ForEach-Object { 
            $item = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $item.ProductName) { "N/A" } else { $item.ProductName }
        } | Where-Object { $_ -match '(?i)tightvnc' })
    Assert-Row 'no vendor name in Apps & features' ($un.Count -eq 0) ($un -join ', ')

    if ($script:Fails -eq 0) { Write-Host 'verify: PASS' -ForegroundColor Green; return 0 }
    Write-Host "verify: $script:Fails failures" -ForegroundColor Red
    1
}

# ---------------------------------------------------------------- main
if ($Hook) { exit (Invoke-Hook) } # (Invoke-Hook defined as before)
if (-not (Test-Admin)) { Write-Bad 'needs elevation'; exit 2 }
if ($Restore) { exit (Invoke-Restore) }
elseif ($Verify) { exit (Invoke-VerifyInternal) }
else { exit (Invoke-Apply) }
