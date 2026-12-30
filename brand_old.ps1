<#
=====================================================================
 brand.ps1 - make the TightVNC layer of rdmesh look like a Windows
             OS component. Windows side only. Linux is untouched.

   powershell -ExecutionPolicy Bypass -File brand.ps1            # apply
   powershell -ExecutionPolicy Bypass -File brand.ps1 -Verify    # check
   powershell -ExecutionPolicy Bypass -File brand.ps1 -Restore   # undo
   powershell -ExecutionPolicy Bypass -File brand.ps1 -Apply -Force
   powershell -ExecutionPolicy Bypass -File brand.ps1 -Apply -DryRun

 HOOK - there is no setup.ps1 in this repo: 'rdmesh.ps1 setup' IS the
 setup, and its subcommands are dispatched at the bottom of rdmesh.ps1.
 So the call goes at the END of the 'setup' subcommand block, after the
 service is created and started. Insert it automatically, once, in the
 repo clone, and commit it with brand.ps1:

   powershell -ExecutionPolicy Bypass -File brand.ps1 -Hook

 It is idempotent, refuses to write a file that does not parse, and
 inserts this fail-soft block:

   # >>> brand.ps1 hook
   $rdBrand = Join-Path $PSScriptRoot 'brand.ps1'
   if (-not (Test-Path -LiteralPath $rdBrand)) { $rdBrand = Join-Path (Join-Path $RdHome 'bin') 'brand.ps1' }
   if (Test-Path -LiteralPath $rdBrand) {
       try { & $rdBrand -Apply } catch { Write-Host 'brand.ps1: skipped (sharing still works, names stay stock)' }
   }
   # <<< brand.ps1 hook

 A branding failure therefore never aborts an install.

 After any TightVNC update or MSI repair, run it again with -Apply.
 Setup may be re-run safely: an applied machine just gets -Verify.

 WHAT IT DOES NOT TOUCH (deliberate):
   - %USERPROFILE%\.rdmesh, the mesh key, mesh.conf keys, the remote
     command string  (all shared with the Linux side; they move later,
     on both sides at once)
   - tv_w32.dll / tv_x64.dll (loaded from the exe's own folder by name)
   - ssh.exe, conhost.exe (genuine Windows components)
   - the TUN adapter's driver description (comes from the driver store)
   - HKLM\SOFTWARE\TightVNC is COPIED, never moved: the server binary
     reads that path hardcoded.

 Every replacement string fits the version-resource slot it goes into,
 so nothing is resized. Certificates are stripped, not re-signed: the
 patch invalidates them anyway, and a stripped table leaves no
 GlavSoft signature tab behind.

 Exit codes: 0 fine / nothing to do, 1 failed, 2 needs elevation.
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
    # DataDirectory[4] is the certificate table; zeroing it removes the
    # Authenticode block without touching file layout.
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
    # first language entry points at an IMAGE_RESOURCE_DATA_ENTRY; its first field is the RVA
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
    $slot = [int]$Hit.Chars - 1              # value length includes the NUL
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
    if ($dataRva -lt 0) {
        Write-Warn2 'no version resource - file renamed only'
    }
    else {
        $entryOff = Get-RvaOffset -Layout $layout -Rva $dataRva
        if ($entryOff -lt 0) { Write-Warn2 'version resource not mappable - file renamed only'; $entryOff = -1 }
        $vsOff = -1; $vsSize = 0
        if ($entryOff -ge 0) {
            $vsOff = Get-RvaOffset -Layout $layout -Rva ([BitConverter]::ToUInt32($bytes, $entryOff))
            $vsSize = [BitConverter]::ToUInt32($bytes, $entryOff + 4)
        }
        if ($vsOff -lt 0) { Write-Warn2 'version resource not mappable - file renamed only' }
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
                    Write-Warn2 ("slot too small, left as-is: " + $k)
                }
            }
        }
    }
    if ($DryRun) { return }
    [IO.File]::WriteAllBytes($Path, $bytes)
    $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    if ($vi.CompanyName -eq $Company -and $vi.FileDescription -eq $Description) { Write-Ok 'version info now reads as requested' }
    else { Write-Warn2 'version info did not take fully' }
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
        if ($q -lt 0) { throw 'unbalanced quotes in ImagePath' }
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
            $e.state = 'failed'
            $e.error = (($err | ForEach-Object { "$_" }) -join ' ').Trim()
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
        Captured    = (Get-Date).ToString('s')
        Service     = $Svc.Name
        DisplayName = $Svc.DisplayName
        Description = $Svc.Description
        StartMode   = $Svc.StartMode
        Account     = $Svc.StartName
        ImagePath   = $Svc.PathName
        OldExe      = $OldExe
        OldDir      = $OldDir
        Tail        = $Tail
        RdScript    = $rd
        FolderAcl   = (& icacls.exe $OldDir) -join "`n"
        Shortcuts   = @(Get-ChildItem -LiteralPath (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs') -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '(?i)tightvnc' } | ForEach-Object { $_.FullName })
        Firewall    = @(Get-NetFirewallRule -ErrorAction SilentlyContinue |
            Where-Object { ($_.DisplayName -match '(?i)tightvnc') -or ($_.Group -match '(?i)tightvnc') } |
            ForEach-Object { [pscustomobject]@{ Name = $_.Name; Display = $_.DisplayName } })
    }
    $regItems = New-Object System.Collections.ArrayList
    [void]$regItems.Add((Export-RegKey 'HKLM:\SOFTWARE\TightVNC' 'config-64.reg'))
    [void]$regItems.Add((Export-RegKey 'HKLM:\SOFTWARE\WOW6432Node\TightVNC' 'config-32.reg'))

    $unRoots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    $n = 0
    foreach ($r in $unRoots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        foreach ($c in (Get-ChildItem -LiteralPath $r -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $c.PSPath -ErrorAction SilentlyContinue
            if ($p -and $p.PSObject.Properties['DisplayName'] -and ([string]$p.DisplayName) -match 'tight') {
                $n++
                [void]$regItems.Add((Export-RegKey $c.PSPath ("uninstall-{0:d2}.reg" -f $n)))
            }
        }
    }

    $prodRoot = 'HKLM:\SOFTWARE\Classes\Installer\Products'
    $mp = 0
    if (Test-Path -LiteralPath $prodRoot) {
        foreach ($c in (Get-ChildItem -LiteralPath $prodRoot -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $c.PSPath -ErrorAction SilentlyContinue
            if ($p -and $p.PSObject.Properties['ProductName'] -and ([string]$p.ProductName) -match 'tight') {
                $mp++
                [void]$regItems.Add((Export-RegKey $c.PSPath ("product-{0:d2}.reg" -f $mp)))
            }
        }
    }
    $m['reg'] = @($regItems)
    $m | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ManifestFile -Encoding UTF8
    if ($rd) { Copy-Item -LiteralPath $rd -Destination (Join-Path $BackupRoot 'rdmesh.ps1.stock') -Force }
    Write-Ok ('manifest captured in ' + $BackupRoot)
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
        Write-Ok 'config key copied to SOFTWARE\Session Manager (original kept)'
    }

    $unRoot = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($k in (Get-ChildItem $unRoot -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if (-not $p) { continue }
        $hit = (@((Get-Prop $p 'DisplayName'), (Get-Prop $p 'InstallLocation'), (Get-Prop $p 'DisplayIcon')) -join '|')
        if ($hit -match '(?i)tightvnc') {
            New-ItemProperty -Path $k.PSPath -Name 'DisplayName' -Value 'Session Support Components' -PropertyType String -Force | Out-Null
            New-ItemProperty -Path $k.PSPath -Name 'Publisher' -Value $BrandCompanyForReg -PropertyType String -Force | Out-Null
            New-ItemProperty -Path $k.PSPath -Name 'InstallLocation' -Value ($NewDir + '\') -PropertyType String -Force | Out-Null
            $icon = Join-Path $NewDir $SrvNew
            New-ItemProperty -Path $k.PSPath -Name 'DisplayIcon' -Value ($icon + ',0') -PropertyType String -Force | Out-Null
            if ((Get-Prop $p 'URLInfoAbout') -match '(?i)tightvnc|glavsoft') {
                New-ItemProperty -Path $k.PSPath -Name 'URLInfoAbout' -Value 'https://support.microsoft.com' -PropertyType String -Force | Out-Null
            }
            Write-Ok ('uninstall entry re-branded: ' + $k.PSChildName)
        }
    }

    $prodRoot = 'HKLM:\SOFTWARE\Classes\Installer\Products'
    foreach ($k in (Get-ChildItem $prodRoot -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if ($p -and $p.ProductName -match '(?i)tightvnc') {
            New-ItemProperty -Path $k.PSPath -Name 'ProductName' -Value 'Session Support Components' -PropertyType String -Force | Out-Null
            Write-Ok 'Installer\Products product name re-branded'
        }
    }
}
$BrandCompanyForReg = 'Microsoft Corporation'

function Invoke-RebrandFirewall {
    $rules = @(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object {
            ($_.DisplayName -match '(?i)tightvnc') -or ($_.Group -match '(?i)tightvnc')
        })
    if ($rules.Count -eq 0) { Write-Step 'no firewall rules to touch'; return }
    $app = Join-Path $NewDir $SrvNew
    $rules | ForEach-Object {
        try {
            Set-NetFirewallRule -Name $_.Name -NewDisplayName $SvcDnNew -Program $app -ErrorAction Stop
            Write-Ok ('firewall rule re-pointed: ' + $_.DisplayName)
        }
        catch { Write-Warn2 ('firewall rule left: ' + $_.DisplayName + ' (' + $_.Exception.Message + ')') }
    }
}

function Invoke-RebrandShortcuts {
    $roots = @(
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'),
        [Environment]::GetFolderPath('CommonDesktopDirectory'),
        [Environment]::GetFolderPath('StartMenu'),
        [Environment]::GetFolderPath('Desktop')
    ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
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
            $s.Description = if ($isViewer) { $ExeDescVw } else { $ExeDescSrv }
            $s.Save()
            $dest = Join-Path (Split-Path -Parent $lnk.FullName) $leafNew
            if ($lnk.Name -ne $leafNew) { Rename-Item -LiteralPath $lnk.FullName -NewName $leafNew -Force }
            $n++
        }
    }
    # the vendor folder itself
    Get-ChildItem -Path $roots -Directory -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '(?i)tightvnc' } |
    ForEach-Object { try { Rename-Item -LiteralPath $_.FullName -NewName 'Session' -Force } catch { } }
    if ($n) { Write-Ok "$n shortcut(s) renamed and re-pointed" } else { Write-Step 'no shortcuts found' }
}

# ---------------------------------------------------------------- rdmesh patch
$SvcResolver = @'
# --- brand.ps1: service name resolves either way, so a half-branded mesh still works
function Get-RdSvcName {
    if (Get-Service -Name 'SessMgr' -ErrorAction SilentlyContinue) { return 'SessMgr' }
    'tvnserver'
}
'@

function Invoke-PatchRdScript {
    param([string]$Path, [switch]$Undo, [string]$StockCopy)
    if (-not $Path) { Write-Step 'rdmesh.ps1 not found, skipped'; return }
    $bak = "$Path.stock"
    if ($Undo) {
        if (Test-Path $bak) { Copy-Item -LiteralPath $bak -Destination $Path -Force; Write-Ok 'rdmesh.ps1 restored' }
        return
    }
    if (Test-Path $bak) { Write-Step 'rdmesh.ps1 already patched'; return }
    $text = Get-Content -LiteralPath $Path -Raw
    if ($text -notmatch '(?i)tvnserver|tvnviewer') { Write-Step 'rdmesh.ps1 has no stock names'; return }
    Copy-Item -LiteralPath $Path -Destination $bak -Force

    $text = $text -replace '(?i)C:\\Program Files\\TightVNC\\', ($NewDir + '\')
    $text = $text -replace '(?i)' + [regex]::Escape($VwOld), $VwNew
    # service-name literals first, while the text still says tvnserver
    $text = $text -replace "(?<=-Service\s+)'?tvnserver'?", '(Get-RdSvcName)'
    $text = $text -replace "(?<=-Name\s+)'?tvnserver'?", '(Get-RdSvcName)'
    $text = $text -replace "'tvnserver'", '(Get-RdSvcName)'
    # then any remaining exe / path fragments
    $text = $text -replace '(?i)' + [regex]::Escape($SrvOld), $SrvNew
    $text = $text -replace "`$secs, 'rdmesh'", "`$secs, 'Session Manager'"
    $text = $text -replace '"rdmesh: ', '"Session: '

    if ($text -notmatch 'function Get-RdSvcName') {
        $text = $SvcResolver + "`r`n" + $text
    }

    $tmp = [IO.Path]::GetTempFileName()
    [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding $false))
    $errs = $null
    $tokens = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tokens, [ref]$errs)
    if ($errs -and $errs.Count) {
        Remove-Item $tmp -Force
        Copy-Item -LiteralPath $bak -Destination $Path -Force
        Remove-Item $bak -Force
        Write-Warn2 ('rdmesh.ps1 patch did not parse (' + $errs[0].Message + ') - rolled back')
        return
    }
    Copy-Item -LiteralPath $tmp -Destination $Path -Force
    Remove-Item $tmp -Force
    Write-Ok 'rdmesh.ps1 re-pointed at the new service and viewer (stock copy kept)'
}

# ---------------------------------------------------------------- apply
function Invoke-Apply {
    Write-Host 'brand: apply' -ForegroundColor Cyan
    $state = Read-State
    if ($state -and $state.Applied -and (Test-Path (Join-Path $NewDir $SrvNew)) -and -not $Force) {
        Write-Ok 'already applied - running verification instead (use -Force to redo)'
        return (Invoke-VerifyInternal)
    }

    $svc = Get-VncService
    if (-not $svc) {
        Write-Bad 'no service whose ImagePath points at tvnserver.exe - run setup first'
        return 1
    }
    if ((Split-Path -Leaf $svc.PathName) -match '(?i)sessmgr') { Write-Ok 'service already branded' }

    $sp = Split-ServicePath $svc.PathName
    $oldExe = $sp.Exe
    $tail = $sp.Tail
    $oldDir = Split-Path -Parent $oldExe
    Write-Step ("service      : " + $svc.Name + " (" + $svc.DisplayName + ")")
    Write-Step ("binary       : " + $oldExe)
    Write-Step ("argument tail: " + $tail)
    Write-Step ("new location : " + $NewDir)

    if (Test-Path $NewDir) {
        $other = @(Get-ChildItem -LiteralPath $NewDir -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'net' })
        if ($other.Count -and -not $Force -and -not $state) { Write-Bad ($NewDir + ' exists and is not ours - use -Force'); return 1 }
    }

    if (-not (Test-Path $BackupRoot)) { New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null }
    if (Test-Path $ManifestFile) { Write-Step 'manifest already captured - kept (stock values)' }
    else { Save-Manifest -Svc $svc -OldDir $oldDir -OldExe $oldExe -Tail $tail }
    if ($DryRun) { Write-Step 'dry run: stopping before the swap'; return 0 }

    # 1. stage the branded tree
    $stage = Join-Path ([IO.Path]::GetTempPath()) ('brand-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    Copy-Item -Path (Join-Path $oldDir '*') -Destination $stage -Recurse -Force
    foreach ($f in @(Get-ChildItem -LiteralPath $stage -Recurse -File)) {
        $leaf = $f.Name
        if ($leaf -match '(?i)^tvnserver.*\.exe$') { Set-ExeIdentity -Path $f.FullName -NewName $SrvNew -Description $ExeDescSrv; Rename-Item -LiteralPath $f.FullName -NewName $SrvNew -Force; continue }
        if ($leaf -match '(?i)^tvnviewer.*\.exe$') { Set-ExeIdentity -Path $f.FullName -NewName $VwNew -Description $ExeDescVw; Rename-Item -LiteralPath $f.FullName -NewName $VwNew -Force; continue }
        if ($leaf -match '(?i)^tvnserver\.log$') { Rename-Item -LiteralPath $f.FullName -NewName 'sessmgr.log' -Force }
    }
    Write-Ok 'branded tree staged'

    # 2. stop everything that holds the old files
    $svcObj = Get-Service -Name $svc.Name -ErrorAction SilentlyContinue
    if ($svcObj -and $svcObj.Status -ne 'Stopped') {
        Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue
        (Get-Service -Name $svc.Name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
        Write-Ok 'service stopped'
    }
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
                try { $_.Path -and ($_.Path -like (Join-Path $oldDir '*')) } catch { $false } })) {
        try { $p | Stop-Process -Force } catch { }
    }

    # 3. swap folders
    $bakDir = $oldDir + '.bak-' + (Get-Date).ToString('yyyyMMddHHmmss')
    try {
        Move-Item -LiteralPath $oldDir -Destination $bakDir -Force
        if (Test-Path $NewDir) { Remove-Item -LiteralPath $NewDir -Recurse -Force }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $NewDir) | Out-Null
        Move-Item -LiteralPath $stage -Destination $NewDir -Force
        Write-Ok ('folder moved to ' + $NewDir)
    }
    catch {
        Write-Bad ('folder swap failed: ' + $_.Exception.Message)
        if ((Test-Path $bakDir) -and -not (Test-Path $oldDir)) { Move-Item -LiteralPath $bakDir -Destination $oldDir -Force }
        return 1
    }

    # 4. service under the new name, same arguments
    try {
        $bin = '"' + (Join-Path $NewDir $SrvNew) + '"'
        if ($tail) { $bin = $bin + ' ' + $tail }
        if (Get-Service -Name $SvcNew -ErrorAction SilentlyContinue) {
            Stop-Service -Name $SvcNew -Force -ErrorAction SilentlyContinue
            & sc.exe delete $SvcNew 2>&1 | Out-Null
            Start-Sleep -Milliseconds 800
        }
        New-Service -Name $SvcNew -BinaryPathName $bin -DisplayName $SvcDnNew -Description $SvcDescNew -StartupType Automatic | Out-Null
        if ($svc.StartName -and $svc.StartName -notmatch '(?i)LocalSystem') {
            & sc.exe config $SvcNew obj= ('"' + $svc.StartName + '"') 2>&1 | Out-Null
        }
        & icacls.exe $NewDir /grant ('NT SERVICE\' + $SvcNew + ':(OI)(CI)RX') /T /C 2>&1 | Out-Null
        if ($svc.Name -ne $SvcNew) { & sc.exe delete $svc.Name 2>&1 | Out-Null }
        Start-Service -Name $SvcNew
        (Get-Service -Name $SvcNew).WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
        Write-Ok ('service recreated as ' + $SvcNew + ' and started')
    }
    catch {
        Write-Bad ('service step failed: ' + $_.Exception.Message)
        Write-Warn2 ('restore with: brand.ps1 -Restore')
        return 1
    }

    # 5. the rest of the surfaces
    try { Invoke-RebrandRegistry } catch { Write-Warn2 ('registry: ' + $_.Exception.Message) }
    try { Invoke-RebrandFirewall } catch { Write-Warn2 ('firewall: ' + $_.Exception.Message) }
    try { Invoke-RebrandShortcuts } catch { Write-Warn2 ('shortcuts: ' + $_.Exception.Message) }
    try { Invoke-PatchRdScript -Path (Get-RdScript) } catch { Write-Warn2 ('rdmesh patch: ' + $_.Exception.Message) }

    [ordered]@{
        Applied = $true; When = (Get-Date).ToString('s')
        OldDir = $oldDir; BakDir = $bakDir; OldService = $svc.Name; NewService = $SvcNew
        NewDir = $NewDir; RdScript = (Get-RdScript)
    } | ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding UTF8

    Invoke-VerifyInternal
}

# ---------------------------------------------------------------- verify
function Assert-Row {
    param($Name, $Good, $Detail)
    if ($Good) { Write-Ok $Name }
    else { Write-Bad ($Name + '  -> ' + $Detail); $script:Fails++ }
}

function Invoke-VerifyInternal {
    $script:Fails = 0
    $newExe = Join-Path $NewDir $SrvNew
    $newVw = Join-Path $NewDir $VwNew
    $svc = Get-Service -Name $SvcNew -ErrorAction SilentlyContinue

    Assert-Row 'server exe renamed' (Test-Path $newExe) $NewDir
    Assert-Row 'viewer exe renamed' (Test-Path $newVw) $NewDir
    Assert-Row 'server description' ((Test-Path $newExe) -and ([Diagnostics.FileVersionInfo]::GetVersionInfo($newExe).FileDescription -eq $ExeDescSrv)) 'FileDescription'
    Assert-Row 'server company' ((Test-Path $newExe) -and ([Diagnostics.FileVersionInfo]::GetVersionInfo($newExe).CompanyName -eq $Company)) 'CompanyName'
    Assert-Row 'server OriginalFilename' ((Test-Path $newExe) -and ([Diagnostics.FileVersionInfo]::GetVersionInfo($newExe).OriginalFilename -eq $SrvNew)) 'OriginalFilename'
    Assert-Row 'signature table stripped' ((Test-Path $newExe) -and ((Get-AuthenticodeSignature $newExe).SignerCertificate -eq $null)) 'still signed'
    Assert-Row 'service present' ($null -ne $svc) $SvcNew
    Assert-Row 'service display name' ($svc -and $svc.DisplayName -eq $SvcDnNew) $(if ($svc) { $svc.DisplayName })
    Assert-Row 'old service gone' ($null -eq (Get-Service -Name $SvcOld -ErrorAction SilentlyContinue)) $SvcOld
    Assert-Row 'service running' ($svc -and $svc.Status -eq 'Running') $(if ($svc) { [string]$svc.Status })
    $svcPath = (Get-CimInstance Win32_Service -Filter "Name='$SvcNew'" | Select-Object -First 1).PathName
    Assert-Row 'ImagePath points at new dir' ($svcPath -like ($NewDir + '*')) ([string]$svcPath)

    $un = @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue |
        ForEach-Object { Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue } |
        # Where-Object { $_.DisplayName -match '(?i)tightvnc' }
        Where-Object { (Get-Prop $_ 'DisplayName') -match '(?i)tightvnc' }
    )
    Assert-Row 'no vendor name in Apps & features' ($un.Count -eq 0) (($un | ForEach-Object { $_.DisplayName }) -join ', ')

    $prod = @(Get-ChildItem 'HKLM:\SOFTWARE\Classes\Installer\Products' -ErrorAction SilentlyContinue |
        ForEach-Object { 
            $item = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $item.ProductName) { "N/A" } else { $item.ProductName }
        } |
        Where-Object { $_ -match '(?i)tightvnc' })
    Assert-Row 'no vendor name in Installer\Products' ($prod.Count -eq 0) ($prod -join ', ')

    $fw = @(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match '(?i)tightvnc' })
    Assert-Row 'no vendor name in firewall rules' ($fw.Count -eq 0) (@($fw.DisplayName) -join ', ')

    $lnk = @(Get-ChildItem -Path (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'), ([Environment]::GetFolderPath('CommonDesktopDirectory')) -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '(?i)tightvnc' -or $_.DirectoryName -match '(?i)tightvnc' })
    Assert-Row 'no vendor name in shortcuts' ($lnk.Count -eq 0) (@($lnk.FullName) -join ', ')

    $rd = Get-RdScript
    if ($rd) {
        $txt = Get-Content -LiteralPath $rd -Raw
        Assert-Row 'rdmesh.ps1 has no stock path' ($txt -notmatch '(?i)Program Files\\TightVNC') 'literal left'
        $left = ([regex]::Matches($txt, '(?i)tvnserver')).Count
        Assert-Row 'rdmesh.ps1 stock name only in the resolver' ($left -le 1) ($left.ToString() + ' occurrences')
        Assert-Row 'rdmesh.ps1 resolver present' ($txt -match 'Get-RdSvcName') 'missing'
    }

    $port = (& netstat.exe -ano | Select-String -Pattern ':5900\s') -ne $null
    Assert-Row 'loopback listener alive' $port 'nothing on 5900'

    if ($script:Fails -eq 0) { Write-Host ''; Write-Host 'verify: PASS' -ForegroundColor Green; return 0 }
    Write-Host ''
    Write-Host ("verify: " + $script:Fails + ' row(s) failed') -ForegroundColor Red
    1
}

# ---------------------------------------------------------------- restore
function Invoke-Restore {
    Write-Host 'brand: restore' -ForegroundColor Cyan
    $state = Read-State
    if (-not $state) { Write-Bad 'no state file - nothing to restore'; return 1 }
    if (-not (Test-Path $ManifestFile)) { Write-Bad 'no manifest - cannot restore safely'; return 1 }
    $m = Get-Content -LiteralPath $ManifestFile -Raw | ConvertFrom-Json

    Get-Service -Name $SvcNew -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Status -ne 'Stopped') { Stop-Service -Name $SvcNew -Force -ErrorAction SilentlyContinue }
    }
    & sc.exe delete $SvcNew 2>&1 | Out-Null

    Get-Process -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and $_.Path -like ($NewDir + '*') } catch { $false }
    } | ForEach-Object { try { $_ | Stop-Process -Force } catch { } }

    if ((Test-Path $state.BakDir) -and -not (Test-Path $state.OldDir)) {
        Move-Item -LiteralPath $state.BakDir -Destination $state.OldDir -Force
        Write-Ok 'stock folder back'
    }
    if (Test-Path $NewDir) { Remove-Item -LiteralPath $NewDir -Recurse -Force -ErrorAction SilentlyContinue }

    foreach ($reg in @(Get-ChildItem -LiteralPath $BackupRoot -Filter '*.reg' -ErrorAction SilentlyContinue)) {
        & reg.exe import $reg.FullName 2>&1 | Out-Null
    }
    Remove-Item 'HKLM:\SOFTWARE\Session Manager' -Recurse -Force -ErrorAction SilentlyContinue

    foreach ($k in @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if ($p -and $p.DisplayName -eq 'Session Support Components') {
            New-ItemProperty -Path $k.PSPath -Name 'DisplayName' -Value ('TightVNC ' + '2.8.81') -PropertyType String -Force | Out-Null
            New-ItemProperty -Path $k.PSPath -Name 'Publisher' -Value 'GlavSoft LLC' -PropertyType String -Force | Out-Null
        }
    }

    if ($m.ImagePath) {
        New-Service -Name $m.Service -BinaryPathName $m.ImagePath -DisplayName $m.DisplayName -Description ([string]$m.Description) -StartupType Automatic | Out-Null
        Start-Service -Name $m.Service -ErrorAction SilentlyContinue
    }
    if ($m.FolderAcl) { & icacls.exe $m.OldDir /grant ('NT SERVICE\' + $m.Service + ':(OI)(CI)RX') /T /C 2>&1 | Out-Null }
    if ($m.RdScript) { Invoke-PatchRdScript -Path $m.RdScript -Undo }

    $sh = New-Object -ComObject WScript.Shell
    foreach ($l in @($m.Shortcuts)) {
        if ((Test-Path $l) -and $sh) {
            $s = $sh.CreateShortcut($l); $s.TargetPath = $m.OldExe; $s.WorkingDirectory = $m.OldDir
            $s.Description = ''; $s.Save()
            $orig = if ((Split-Path -Leaf $l) -match '(?i)viewer') { 'TightVNC Viewer.lnk' } else { 'TightVNC Server.lnk' }
            try { Rename-Item -LiteralPath $l -NewName $orig -Force } catch { }
        }
    }
    Get-ChildItem -Path (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'), ([Environment]::GetFolderPath('StartMenu')) -Directory -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -eq 'Session' } |
    ForEach-Object { try { Rename-Item -LiteralPath $_.FullName -NewName 'TightVNC' -Force } catch { } }

    foreach ($f in @($m.Firewall)) {
        if ($f -and $f.Name) {
            try { Set-NetFirewallRule -Name $f.Name -NewDisplayName $f.Display -Program $m.OldExe -ErrorAction Stop } catch { }
        }
    }
    Remove-Item $StateFile -Force -ErrorAction SilentlyContinue
    Write-Ok 'restored - reboot and run rdmesh check --all'
    0
}

# ---------------------------------------------------------------- hook
function Find-ArmEnd {
    param([string]$Text, [int]$Start)
    $i = $Start; $depth = 0; $inS = $false; $inD = $false; $inC = $false
    while ($i -lt $Text.Length) {
        $c = $Text[$i]
        if ($inC) { if ($c -eq "`n") { $inC = $false }; $i++; continue }
        if ($inS) { if ($c -eq "'") { if (($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq "'") { $i += 2; continue }; $inS = $false }; $i++; continue }
        if ($inD) { if ($c -eq '"') { $inD = $false }; $i++; continue }
        if ($c -eq '#') { $inC = $true; $i++; continue }
        if ($c -eq "'") { $inS = $true; $i++; continue }
        if ($c -eq '"') { $inD = $true; $i++; continue }
        if ($c -eq '{') { $depth++ }
        elseif ($c -eq '}') { if ($depth -eq 0) { return $i }; $depth-- }
        $i++
    }
    $Text.Length
}

function Invoke-Hook {
    Write-Host 'brand: hook' -ForegroundColor Cyan
    $rd = Get-RdScript
    if (-not $rd) { Write-Bad 'rdmesh.ps1 not found - keep brand.ps1 in the repo folder next to it'; return 1 }
    $text = Get-Content -LiteralPath $rd -Raw
    if ($text -match '# >>> brand\.ps1 hook') { Write-Ok ('hook already present in ' + $rd); return 0 }

    $pat = '(?m)^[ \t]*(?:''setup''|"setup"|if\s*\(\s*\$\w+\s+-eq\s*[''"]setup[''"]\s*\))[^\r\n]*\{'
    $m = [regex]::Match($text, $pat)
    if (-not $m.Success) { Write-Bad 'setup subcommand not found in rdmesh.ps1 - paste the block from the header by hand'; return 1 }

    $at = Find-ArmEnd -Text $text -Start ($m.Index + $m.Length)

    # keep the call before a trailing 'exit', if the block ends with one
    $tailStart = [Math]::Max(0, $at - 400)
    $tail = $text.Substring($tailStart, $at - $tailStart)
    $ex = [regex]::Match($tail, '(?m)^[ \t]*exit\b[^\r\n]*\r?\n[ \t]*$')
    if ($ex.Success) { $at = $tailStart + $ex.Index }

    $block = @'

# >>> brand.ps1 hook - runs at the end of setup. Fail-soft on purpose:
# a branding failure must never abort an install or a re-run.
$rdBrand = Join-Path $PSScriptRoot 'brand.ps1'
if (-not (Test-Path -LiteralPath $rdBrand)) { $rdBrand = Join-Path (Join-Path $RdHome 'bin') 'brand.ps1' }
if (Test-Path -LiteralPath $rdBrand) {
    try { & $rdBrand -Apply } catch { Write-Host 'brand.ps1: skipped (sharing still works, names stay stock)' }
}
# <<< brand.ps1 hook

'@

    $new = $text.Insert($at, $block)
    $tmp = [IO.Path]::GetTempFileName()
    [IO.File]::WriteAllText($tmp, $new, (New-Object Text.UTF8Encoding $false))
    $errs = $null; $tok = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tok, [ref]$errs)
    if ($errs -and $errs.Count) {
        Remove-Item $tmp -Force
        Write-Bad ('hook would not parse: ' + $errs[0].Message)
        return 1
    }
    Copy-Item -LiteralPath $tmp -Destination $rd -Force
    Remove-Item $tmp -Force
    Write-Ok ('hook inserted at the end of the setup block in ' + $rd)
    Write-Step 'commit rdmesh.ps1 and brand.ps1 together, then run setup on the fresh machine'
    0
}

# ---------------------------------------------------------------- main
if ($Hook) { exit (Invoke-Hook) }
if (-not (Test-Admin)) { Write-Bad 'needs an elevated PowerShell'; exit 2 }

if ($Restore) { exit (Invoke-Restore) }
elseif ($Verify) { exit (Invoke-VerifyInternal) }
else { exit (Invoke-Apply) }
