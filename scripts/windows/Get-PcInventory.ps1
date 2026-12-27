<#
.SYNOPSIS
    Takes an inventory of a Windows PC before it is replaced: hardware, Windows and Office
    licences, installed programs, user data, accounts, printers and more.

.DESCRIPTION
    Read-only: changes nothing except writing the report folder (and briefly loading other
    users' registry hives read-only to find their Office and Outlook accounts).
    Run elevated (or over SSH as an administrator) for the full picture.

    Writes <OutputPath>\<COMPUTER>-<yyyyMMdd>\ with:
      Inventory.md        readable summary
      Inventory.json      everything, for comparing or scripting
      Programs.csv        installed desktop programs (all users)
      StoreApps.csv       Store apps installed for the users
      winget-export.json  winget's own export, when winget is present
    The report holds product keys: keep it private.

    -BuildAppList points at an ApplicationsInstaller.ps1 (Windows11-Unattended build); each
    program is then marked as "in build" when its winget ID is in that list.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File Get-PcInventory.ps1 -OutputPath C:\Temp
#>
[CmdletBinding()]
param(
    [string]$OutputPath = (Join-Path $env:PUBLIC 'Documents\PC-Inventory'),
    [string]$BuildAppList
)

$ErrorActionPreference = 'Continue'
$inv = [ordered]@{}
$md  = New-Object System.Collections.Generic.List[string]
function Add-Md([string]$s = '') { $md.Add($s) }
function Try-Get([scriptblock]$sb) { try { & $sb } catch { "ERROR: $($_.Exception.Message)" } }
function Format-Size($bytes) {
    if ($null -eq $bytes) { return '' }
    if ($bytes -ge 1GB) { '{0:N1} GB' -f ($bytes / 1GB) } elseif ($bytes -ge 1MB) { '{0:N0} MB' -f ($bytes / 1MB) } else { '{0:N0} KB' -f ($bytes / 1KB) }
}
function Get-FolderSize([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $sum = 0L; $count = 0
    Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
        ForEach-Object { $sum += $_.Length; $count++ }
    [pscustomobject]@{ Bytes = $sum; Files = $count }
}

# Decodes a DigitalProductId (Windows 8+ format) into a product key.
function ConvertFrom-DigitalProductId([byte[]]$id) {
    if (-not $id -or $id.Length -lt 67) { return $null }
    $key = $id[52..66]
    $isWin8 = [int](($key[14] / 6) -band 1)
    $key[14] = ($key[14] -band 0xF7) -bor (($isWin8 -band 2) * 4)
    $chars = 'BCDFGHJKMPQRTVWXY2346789'
    $out = ''
    for ($i = 24; $i -ge 0; $i--) {
        $cur = 0
        for ($j = 14; $j -ge 0; $j--) {
            $cur = $cur * 256 -bxor $key[$j]
            $key[$j] = [math]::Floor($cur / 24)
            $cur = $cur % 24
        }
        $out = $chars[$cur] + $out
        $last = $cur
    }
    if ($isWin8 -eq 1) {
        $out = $out.Substring(1, $last) + 'N' + $out.Substring($last + 1)
    }
    ($out -replace '(.{5})(?!$)', '$1-')
}

$computer = $env:COMPUTERNAME
$stamp    = Get-Date -Format 'yyyyMMdd'
$outDir   = Join-Path $OutputPath "$computer-$stamp"
New-Item -ItemType Directory -Path $outDir -Force | Out-Null

Write-Host "Inventory of $computer -> $outDir"

# ---------------------------------------------------------------- Hardware
Write-Host "  hardware"
$cs   = Get-CimInstance Win32_ComputerSystem
$bios = Get-CimInstance Win32_BIOS
$os   = Get-CimInstance Win32_OperatingSystem
$cpu  = Get-CimInstance Win32_Processor | Select-Object -First 1
$gpu  = Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Basic Display|Remote' }
$prod = Get-CimInstance Win32_ComputerSystemProduct
$disks = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3'
$phys = Try-Get { Get-PhysicalDisk | Select-Object FriendlyName, MediaType, BusType, @{n='Size';e={Format-Size $_.Size}} }
$tpm  = Try-Get { Get-Tpm | Select-Object TpmPresent, TpmReady, ManufacturerVersion }
$sb   = Try-Get { Confirm-SecureBootUEFI }
$cv   = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'

$inv.Hardware = [ordered]@{
    Manufacturer = $cs.Manufacturer; Model = $cs.Model; FriendlyModel = $prod.Version
    Serial = $bios.SerialNumber; BIOS = "$($bios.SMBIOSBIOSVersion) ($($bios.ReleaseDate))"
    CPU = $cpu.Name.Trim(); RAM = Format-Size $cs.TotalPhysicalMemory
    GPU = @($gpu.Name); PhysicalDisks = $phys
    Volumes = @($disks | ForEach-Object { [ordered]@{ Drive = $_.DeviceID; Label = $_.VolumeName; Size = Format-Size $_.Size; Free = Format-Size $_.FreeSpace } })
    TPM = $tpm; SecureBoot = $sb
}

# ---------------------------------------------------------------- Windows + licence
Write-Host "  Windows licence"
$slp = Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL"
$sls = Get-CimInstance SoftwareLicensingService
$winKeyReg = ConvertFrom-DigitalProductId (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').DigitalProductId
$licStatus = @{ 0='Unlicensed'; 1='Licensed'; 2='OOB grace'; 3='OOT grace'; 4='Non-genuine grace'; 5='Notification'; 6='Extended grace' }
$bitlocker = Try-Get { Get-BitLockerVolume | Select-Object MountPoint, VolumeStatus, ProtectionStatus, EncryptionPercentage, @{n='Protectors';e={($_.KeyProtector.KeyProtectorType) -join ','}} }

$inv.Windows = [ordered]@{
    Edition = $cv.ProductName -replace 'Windows 10', 'Windows 11'   # ProductName still says 10 on 11
    EditionId = $cv.EditionID; DisplayVersion = $cv.DisplayVersion
    Build = "$($cv.CurrentBuild).$($cv.UBR)"; Caption = $os.Caption
    Installed = $os.InstallDate; LastBoot = $os.LastBootUpTime
    Activation = @($slp | ForEach-Object { [ordered]@{
        Name = $_.Name; Channel = $_.ProductKeyChannel; PartialKey = $_.PartialProductKey
        Status = $licStatus[[int]$_.LicenseStatus] } })
    FirmwareKey = $sls.OA3xOriginalProductKey             # OEM key in the BIOS, if any
    FirmwareKeyEdition = $sls.OA3xOriginalProductKeyDescription
    RegistryKey = $winKeyReg                               # generic key when activated by digital licence
    BitLocker = $bitlocker
}

# ---------------------------------------------------------------- Office
Write-Host "  Office"
$office = [ordered]@{}
$c2r = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration' -ErrorAction SilentlyContinue
if ($c2r) {
    $office.ClickToRun = [ordered]@{
        Products = $c2r.ProductReleaseIds; Version = $c2r.VersionToReport; Platform = $c2r.Platform
        Channel = $c2r.CDNBaseUrl; SharedComputer = $c2r.SharedComputerLicensing
    }
}
$ospp = @("$env:ProgramFiles\Microsoft Office\Office16\OSPP.VBS", "${env:ProgramFiles(x86)}\Microsoft Office\Office16\OSPP.VBS") |
        Where-Object { Test-Path $_ } | Select-Object -First 1
if ($ospp) {
    $raw = cscript.exe //nologo $ospp /dstatus 2>&1 | Out-String
    $office.OsppStatus = ($raw -split "`r?`n" | Where-Object { $_ -match 'LICENSE NAME|LICENSE DESCRIPTION|LICENSE STATUS|Last 5 characters|ERROR' } | ForEach-Object { $_.Trim() })
}
$vnext = "$env:ProgramFiles\Microsoft Office\root\Office16\vnextdiag.ps1"
if (Test-Path $vnext) {
    $office.SubscriptionLicences = Try-Get { (& $vnext -action list 2>&1 | Out-String).Trim() }
}
# Office keys of older MSI installs (2010-2016) can still be decoded from the registry
$office.MsiKeys = @()
foreach ($root in 'HKLM:\SOFTWARE\Microsoft\Office', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Office') {
    Get-ChildItem $root -ErrorAction SilentlyContinue | Where-Object PSChildName -match '^\d+\.\d$' | ForEach-Object {
        Get-ChildItem (Join-Path $_.PSPath 'Registration') -ErrorAction SilentlyContinue | ForEach-Object {
            $p = Get-ItemProperty $_.PSPath
            if ($p.DigitalProductID) {
                $office.MsiKeys += [ordered]@{ Product = $p.ProductName; Key = (ConvertFrom-DigitalProductId $p.DigitalProductID) }
            }
        }
    }
}
$inv.Office = $office

# ---------------------------------------------------------------- Programs
Write-Host "  programs"
$uninstallRoots = @(
    @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall';             Scope = 'Machine (64-bit)' },
    @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'Machine (32-bit)' }
)
# Every user's hive (loaded ones under HKU, others loaded read-only for the run)
$profiles = Get-CimInstance Win32_UserProfile | Where-Object { -not $_.Special -and $_.LocalPath -notmatch 'systemprofile|ServiceProfiles' }
$loadedHere = @()
New-PSDrive -Name HKU -PSProvider Registry -Root HKEY_USERS -ErrorAction SilentlyContinue | Out-Null
foreach ($p in $profiles) {
    if (-not (Test-Path "HKU:\$($p.SID)")) {
        $dat = Join-Path $p.LocalPath 'NTUSER.DAT'
        if (Test-Path $dat) {
            reg.exe load "HKU\INV_$($p.SID)" $dat 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { $loadedHere += "INV_$($p.SID)" }
        }
    }
}
function Get-HiveRoot($sid) { if (Test-Path "HKU:\$sid") { "HKU:\$sid" } elseif (Test-Path "HKU:\INV_$sid") { "HKU:\INV_$sid" } else { $null } }
$userName = @{}
foreach ($p in $profiles) { $userName[$p.SID] = Split-Path $p.LocalPath -Leaf }
foreach ($p in $profiles) {
    $h = Get-HiveRoot $p.SID
    if ($h) { $uninstallRoots += @{ Path = "$h\Software\Microsoft\Windows\CurrentVersion\Uninstall"; Scope = "User $($userName[$p.SID])" } }
}

$programs = foreach ($r in $uninstallRoots) {
    Get-ChildItem $r.Path -ErrorAction SilentlyContinue | ForEach-Object {
        $p = Get-ItemProperty $_.PSPath
        if ($p.DisplayName -and -not $p.SystemComponent -and -not $p.ParentKeyName -and $p.ReleaseType -notmatch 'Update|Hotfix') {
            [pscustomobject]@{
                Name = $p.DisplayName.Trim(); Version = $p.DisplayVersion; Publisher = $p.Publisher
                Installed = $p.InstallDate; SizeMB = if ($p.EstimatedSize) { [math]::Round($p.EstimatedSize / 1024) } else { $null }
                Scope = $r.Scope; WingetId = $null; InBuild = $null
            }
        }
    }
}
$programs = $programs | Sort-Object Name, Scope -Unique

# winget: export (IDs) and list (names to IDs)
$winget = Get-Command winget.exe -ErrorAction SilentlyContinue
if (-not $winget) {
    $w = Get-ChildItem "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue | Sort-Object FullName | Select-Object -Last 1
    if ($w) { $winget = $w.FullName } else { $winget = $null }
} else { $winget = $winget.Source }
$wingetList = @()
if ($winget) {
    Write-Host "  winget"
    # winget can't run in an SSH session ("A specified logon session does not exist"): skip quietly
    $lines = @()
    try {
        & $winget export -o (Join-Path $outDir 'winget-export.json') --source winget --accept-source-agreements --include-versions 2>&1 | Out-Null
        $lines = @(& $winget list --source winget --accept-source-agreements 2>$null)
    } catch { Write-Host "  winget not usable here (normal over SSH): $($_.Exception.Message.Split([char]10)[0])" }
    # fixed-width table: find the header columns
    $hdr = $lines | Where-Object { $_ -match '^Name\s+Id\s+Version' } | Select-Object -First 1
    if ($hdr) {
        $idCol = $hdr.IndexOf(' Id ') + 1; $verCol = $hdr.IndexOf(' Version') + 1
        $start = [array]::IndexOf($lines, $hdr) + 2
        foreach ($l in $lines[$start..($lines.Count - 1)]) {
            if ($l.Length -gt $verCol) {
                $wingetList += [pscustomobject]@{ Name = $l.Substring(0, $idCol).Trim(); Id = $l.Substring($idCol, $verCol - $idCol).Trim() }
            }
        }
    }
    foreach ($prog in $programs) {
        $m = $wingetList | Where-Object { $_.Name -and ($prog.Name -eq $_.Name -or $prog.Name.StartsWith($_.Name.TrimEnd([char]0x2026)) -or $_.Name.StartsWith($prog.Name)) } | Select-Object -First 1
        if ($m) { $prog.WingetId = $m.Id }
    }
}

# compare with the build's app list
$buildIds = @()
if ($BuildAppList -and (Test-Path $BuildAppList)) {
    $buildIds = Select-String -Path $BuildAppList -Pattern 'ID\s*=\s*"([^"]+)"' -AllMatches | ForEach-Object { $_.Matches } | ForEach-Object { $_.Groups[1].Value }
    foreach ($prog in $programs) { if ($prog.WingetId) { $prog.InBuild = $buildIds -contains $prog.WingetId } }
}
$programs | Export-Csv (Join-Path $outDir 'Programs.csv') -NoTypeInformation -Encoding UTF8
$inv.Programs = $programs

# Store apps (per user, not frameworks or Windows parts)
$storeApps = Try-Get {
    Get-AppxPackage -AllUsers | Where-Object { -not $_.IsFramework -and $_.SignatureKind -eq 'Store' -and -not $_.NonRemovable } |
        Select-Object Name, Version, Publisher -Unique | Sort-Object Name
}
if ($storeApps -is [array] -or $storeApps -is [psobject]) { $storeApps | Export-Csv (Join-Path $outDir 'StoreApps.csv') -NoTypeInformation -Encoding UTF8 }
$inv.StoreApps = $storeApps

# Programs that usually need a licence key, an account or a subscription: check each by hand
$licencePattern = 'Adobe (Acrobat(?! Reader)|Photoshop|Premiere|Lightroom|Creative)|QuickBooks|Quicken|Sage|TurboTax|UFile|H&R Block|StudioTax|Wealthsimple|Norton|McAfee|Kaspersky|Bitdefender|ESET|Avast|AVG|Malwarebytes|Webroot|Trend Micro|Office|Microsoft 365|Visio|Project|CorelDRAW|Corel|PaintShop|Nero|Roxio|CyberLink|PowerDVD|WinZip|WinRAR|Parallels|VMware|Acronis|Macrium|EaseUS|Dragon|Family Tree|Ancestry|Legacy Family|RootsMagic|Print Shop|Broderbund|Snagit|Camtasia|ABBYY|Nitro|Foxit PDF Editor|Kofax|Bluebeam|AutoCAD|SketchUp|Garmin|TomTom|Sonos|Logitech Harmony|iTunes|Kindle|Audible|Zoom|Spotify|Dropbox|Carbonite|Backblaze|IDrive|LastPass|1Password|Dashlane|Keeper'
$inv.LicenceCheck = @($programs | Where-Object { $_.Name -match $licencePattern } | Select-Object Name, Version, Publisher)

# ---------------------------------------------------------------- Users, data, accounts
Write-Host "  users and data"
$admins = Try-Get { (Get-LocalGroupMember -SID 'S-1-5-32-544').Name }
$inv.LocalUsers = Try-Get {
    Get-LocalUser | Select-Object Name, Enabled, PrincipalSource, LastLogon, @{n='Admin';e={ $admins -match ('\\' + [regex]::Escape($_.Name) + '$') -as [bool] }}
}

$inv.Profiles = @()
foreach ($p in $profiles) {
    $h = Get-HiveRoot $p.SID
    $prof = [ordered]@{ User = $userName[$p.SID]; Path = $p.LocalPath; LastUsed = $p.LastUseTime; Folders = [ordered]@{} }

    # Known folders (may be redirected to OneDrive)
    $shell = if ($h) { Get-ItemProperty "$h\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders" -ErrorAction SilentlyContinue }
    $known = [ordered]@{ Desktop = 'Desktop'; Documents = 'Personal'; Pictures = 'My Pictures'; Videos = 'My Video'; Music = 'My Music'; Downloads = '{374DE290-123F-4565-9164-39C4925E467B}' }
    foreach ($k in $known.Keys) {
        $path = if ($shell -and $shell.($known[$k])) { $shell.($known[$k]) -replace '%USERPROFILE%', $p.LocalPath } else { Join-Path $p.LocalPath $k }
        $size = Get-FolderSize $path
        $prof.Folders[$k] = [ordered]@{ Path = $path; Size = Format-Size $size.Bytes; Files = $size.Files }
    }
    # Other top-level folders in the profile that hold data
    $skip = 'AppData|Desktop|Documents|Pictures|Videos|Music|Downloads|OneDrive|Favorites|Links|Saved Games|Searches|Contacts|3D Objects|\.'
    $prof.OtherFolders = @(Get-ChildItem -LiteralPath $p.LocalPath -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notmatch "^($skip)" -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        ForEach-Object { $s = Get-FolderSize $_.FullName; if ($s.Files) { [ordered]@{ Folder = $_.Name; Size = Format-Size $s.Bytes; Files = $s.Files } } })

    # OneDrive accounts
    if ($h) {
        $prof.OneDrive = @(Get-ChildItem "$h\Software\Microsoft\OneDrive\Accounts" -ErrorAction SilentlyContinue | ForEach-Object {
            $a = Get-ItemProperty $_.PSPath
            if ($a.UserEmail) { [ordered]@{ Account = $a.UserEmail; Folder = $a.UserFolder } }
        })
        # Office sign-ins
        $prof.OfficeAccounts = @(Get-ChildItem "$h\Software\Microsoft\Office\16.0\Common\Identity\Identities" -ErrorAction SilentlyContinue |
            ForEach-Object { (Get-ItemProperty $_.PSPath).EmailAddress } | Where-Object { $_ } | Select-Object -Unique)
        # Outlook accounts (profile names + account display names)
        $outlook = @()
        foreach ($op in (Get-ChildItem "$h\Software\Microsoft\Office\16.0\Outlook\Profiles" -ErrorAction SilentlyContinue)) {
            $accts = Get-ChildItem $op.PSPath -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
                $v = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
                foreach ($n in 'Account Name', 'Email') {
                    $val = $v.$n
                    if ($val -is [byte[]]) { [Text.Encoding]::Unicode.GetString($val).Trim([char]0) } elseif ($val) { $val }
                }
            } | Where-Object { $_ -match '@' } | Select-Object -Unique
            $outlook += [ordered]@{ Profile = $op.PSChildName; Accounts = @($accts) }
        }
        $prof.Outlook = $outlook
        # Mapped drives
        $prof.MappedDrives = @(Get-ChildItem "$h\Network" -ErrorAction SilentlyContinue | ForEach-Object { "$($_.PSChildName): $((Get-ItemProperty $_.PSPath).RemotePath)" })
    }

    # Outlook data files and other mail stores
    $mail = @()
    foreach ($pat in "$($p.LocalPath)\AppData\Local\Microsoft\Outlook\*.?st", "$($p.LocalPath)\Documents\Outlook Files\*.pst", "$($p.LocalPath)\OneDrive*\Documents\Outlook Files\*.pst") {
        $mail += Get-ChildItem $pat -ErrorAction SilentlyContinue | ForEach-Object { [ordered]@{ File = $_.FullName; Size = Format-Size $_.Length } }
    }
    foreach ($tb in "$($p.LocalPath)\AppData\Roaming\Thunderbird\Profiles") {
        if (Test-Path $tb) { $s = Get-FolderSize $tb; $mail += [ordered]@{ File = "Thunderbird profiles ($tb)"; Size = Format-Size $s.Bytes } }
    }
    $prof.MailFiles = $mail

    # Browsers: profiles and bookmark counts
    $browsers = @()
    $chromium = [ordered]@{ Chrome = 'Google\Chrome'; Edge = 'Microsoft\Edge'; Brave = 'BraveSoftware\Brave-Browser'; Opera = '..\Roaming\Opera Software\Opera Stable' }
    foreach ($b in $chromium.Keys) {
        $base = Join-Path $p.LocalPath "AppData\Local\$($chromium[$b])\User Data"
        if ($b -eq 'Opera') { $base = Join-Path $p.LocalPath 'AppData\Roaming\Opera Software\Opera Stable' }
        if (-not (Test-Path $base)) { continue }
        $dirs = if ($b -eq 'Opera') { @(Get-Item $base) } else { Get-ChildItem $base -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' } }
        foreach ($d in $dirs) {
            $bm = Join-Path $d.FullName 'Bookmarks'; $count = 0
            if (Test-Path $bm) { $count = ([regex]::Matches((Get-Content $bm -Raw), '"type":\s*"url"')).Count }
            $acct = $null
            $prefs = Join-Path $d.FullName 'Preferences'
            if (Test-Path $prefs) { $m = [regex]::Match((Get-Content $prefs -Raw), '"account_info":\[\{[^\]]*?"email":"([^"]+)"'); if ($m.Success) { $acct = $m.Groups[1].Value } }
            $browsers += [ordered]@{ Browser = $b; Profile = $d.Name; Bookmarks = $count; SignedIn = $acct }
        }
    }
    $ff = Join-Path $p.LocalPath 'AppData\Roaming\Mozilla\Firefox\Profiles'
    if (Test-Path $ff) { Get-ChildItem $ff -Directory | ForEach-Object { $browsers += [ordered]@{ Browser = 'Firefox'; Profile = $_.Name; Bookmarks = 'see places.sqlite'; SignedIn = $null } } }
    $prof.Browsers = $browsers

    $inv.Profiles += $prof
}
foreach ($k in $loadedHere) { [gc]::Collect(); reg.exe unload "HKU\$k" 2>&1 | Out-Null }

# ---------------------------------------------------------------- Devices and network
Write-Host "  printers, network, startup"
$inv.Printers = Try-Get { Get-Printer | Where-Object { $_.Name -notmatch 'Microsoft (Print to PDF|XPS)|OneNote|Fax' } | Select-Object Name, DriverName, PortName, Shared, Type }
$inv.DefaultPrinter = Try-Get { (Get-CimInstance Win32_Printer -Filter 'Default=TRUE').Name }
$inv.PrinterPorts = Try-Get { Get-PrinterPort | Where-Object { $_.PrinterHostAddress } | Select-Object Name, PrinterHostAddress }
$inv.WifiProfiles = @(netsh.exe wlan show profiles 2>$null | ForEach-Object { if ($_ -match 'All User Profile\s*:\s*(.+)$') { $Matches[1].Trim() } })
$inv.Network = Try-Get { Get-NetIPConfiguration | Where-Object { $_.IPv4Address } | ForEach-Object { [ordered]@{ Adapter = $_.InterfaceAlias; IP = $_.IPv4Address.IPAddress; Gateway = $_.IPv4DefaultGateway.NextHop; DNS = ($_.DNSServer | Where-Object AddressFamily -eq 2).ServerAddresses -join ',' } } }
$inv.Shares = Try-Get { Get-SmbShare | Where-Object { $_.Name -notmatch '\$$' } | Select-Object Name, Path }
$inv.Startup = Try-Get { Get-CimInstance Win32_StartupCommand | Select-Object Name, Command, User, Location }
$inv.Devices = Try-Get {
    Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
        Where-Object { $_.Class -in 'Camera','Image','Biometric','Bluetooth','Printer','WPD','SmartCardReader','AudioEndpoint' -and $_.FriendlyName } |
        Select-Object Class, FriendlyName -Unique | Sort-Object Class, FriendlyName
}
$inv.ProblemDevices = Try-Get { Get-PnpDevice -PresentOnly -Status ERROR,DEGRADED,UNKNOWN -ErrorAction SilentlyContinue | Select-Object Class, FriendlyName, InstanceId }
$inv.Fonts = @(Get-ChildItem "$env:WINDIR\Fonts" -ErrorAction SilentlyContinue | Where-Object { $_.CreationTime -gt $os.InstallDate.AddDays(1) } | Select-Object -ExpandProperty Name)
$inv.ScannedAt = (Get-Date).ToString('s')

$inv | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $outDir 'Inventory.json') -Encoding UTF8

# ---------------------------------------------------------------- Readable summary
$h = $inv.Hardware; $w = $inv.Windows
Add-Md "# $computer inventory ($((Get-Date).ToString('yyyy-MM-dd')))"
Add-Md
Add-Md "## Hardware"
Add-Md "- $($h.Manufacturer) $($h.Model) $(if ($h.FriendlyModel -and $h.FriendlyModel -ne $h.Model) { "($($h.FriendlyModel))" }), serial $($h.Serial), BIOS $($h.BIOS)"
Add-Md "- $($h.CPU), $($h.RAM) RAM, GPU: $($h.GPU -join '; ')"
foreach ($v in $h.Volumes) { Add-Md "- $($v.Drive) $($v.Label): $($v.Size), $($v.Free) free" }
Add-Md "- TPM ready: $($h.TPM.TpmReady), Secure Boot: $($h.SecureBoot)"
Add-Md
Add-Md "## Windows licence"
Add-Md "- $($w.Caption) $($w.DisplayVersion) build $($w.Build), installed $($w.Installed)"
foreach ($a in $w.Activation) { Add-Md "- $($a.Name): $($a.Status), channel $($a.Channel), key ends $($a.PartialKey)" }
Add-Md "- Key in firmware (OEM): $(if ($w.FirmwareKey) { "$($w.FirmwareKey) ($($w.FirmwareKeyEdition))" } else { 'none' })"
Add-Md "- Key in registry: $($w.RegistryKey) (a generic key here means a digital licence tied to the hardware or a Microsoft account)"
Add-Md "- BitLocker: $(($w.BitLocker | ForEach-Object { "$($_.MountPoint) $($_.VolumeStatus)" }) -join ', ')"
Add-Md
Add-Md "## Office"
if ($inv.Office.ClickToRun) { Add-Md "- Click-to-Run: $($inv.Office.ClickToRun.Products) $($inv.Office.ClickToRun.Version) $($inv.Office.ClickToRun.Platform)" } else { Add-Md "- No Click-to-Run Office" }
foreach ($l in $inv.Office.OsppStatus) { Add-Md "  - $l" }
if ($inv.Office.SubscriptionLicences) { Add-Md "- Subscription (vNext) licences:"; Add-Md '```'; Add-Md $inv.Office.SubscriptionLicences; Add-Md '```' }
foreach ($k in $inv.Office.MsiKeys) { Add-Md "- MSI key: $($k.Product): $($k.Key)" }
Add-Md
Add-Md "## Users"
foreach ($u in $inv.LocalUsers) { if ($u.Enabled) { Add-Md "- $($u.Name) ($($u.PrincipalSource)$(if ($u.Admin) { ', admin' })), last logon $($u.LastLogon)" } }
foreach ($p in $inv.Profiles) {
    Add-Md
    Add-Md "### $($p.User) ($($p.Path)), last used $($p.LastUsed)"
    foreach ($f in $p.Folders.Keys) { $x = $p.Folders[$f]; Add-Md "- $f`: $($x.Size) in $($x.Files) files$(if ($x.Path -notlike "$($p.Path)\$f") { " -> $($x.Path)" })" }
    foreach ($o in $p.OtherFolders) { Add-Md "- other folder $($o.Folder): $($o.Size) in $($o.Files) files" }
    foreach ($o in $p.OneDrive) { Add-Md "- OneDrive: $($o.Account) -> $($o.Folder)" }
    if ($p.OfficeAccounts) { Add-Md "- Office signed in as: $($p.OfficeAccounts -join ', ')" }
    foreach ($o in $p.Outlook) { Add-Md "- Outlook profile '$($o.Profile)': $($o.Accounts -join ', ')" }
    foreach ($m in $p.MailFiles) { Add-Md "- mail file: $($m.File) ($($m.Size))" }
    foreach ($b in $p.Browsers) { Add-Md "- $($b.Browser) '$($b.Profile)': $($b.Bookmarks) bookmarks$(if ($b.SignedIn) { ", signed in as $($b.SignedIn)" })" }
    foreach ($d in $p.MappedDrives) { Add-Md "- mapped drive $d" }
}
Add-Md
Add-Md "## Check licences / accounts for these"
foreach ($l in $inv.LicenceCheck) { Add-Md "- $($l.Name) $($l.Version) ($($l.Publisher))" }
Add-Md
Add-Md "## Installed programs ($(@($programs).Count))"
Add-Md
Add-Md "| Program | Version | Publisher | winget ID | In build |"
Add-Md "|---|---|---|---|---|"
foreach ($p in $programs) { Add-Md "| $($p.Name) | $($p.Version) | $($p.Publisher) | $($p.WingetId) | $(if ($p.InBuild -eq $true) { 'yes' } elseif ($p.InBuild -eq $false) { 'no' }) |" }
Add-Md
Add-Md "## Store apps"
foreach ($s in $inv.StoreApps) { Add-Md "- $($s.Name) $($s.Version)" }
Add-Md
Add-Md "## Printers"
foreach ($p in $inv.Printers) { Add-Md "- $($p.Name) ($($p.DriverName), port $($p.PortName))$(if ($p.Name -eq $inv.DefaultPrinter) { ' default' })" }
foreach ($p in $inv.PrinterPorts) { Add-Md "  - port $($p.Name) = $($p.PrinterHostAddress)" }
Add-Md
Add-Md "## Network, devices, startup"
foreach ($n in $inv.Network) { Add-Md "- $($n.Adapter): $($n.IP), gateway $($n.Gateway), DNS $($n.DNS)" }
Add-Md "- Wi-Fi profiles: $($inv.WifiProfiles -join ', ')"
foreach ($s in $inv.Shares) { Add-Md "- shared folder $($s.Name) = $($s.Path)" }
foreach ($d in $inv.Devices) { Add-Md "- device ($($d.Class)): $($d.FriendlyName)" }
foreach ($d in $inv.ProblemDevices) { Add-Md "- PROBLEM device: $($d.FriendlyName) ($($d.Class))" }
foreach ($s in $inv.Startup) { Add-Md "- startup: $($s.Name) ($($s.User))" }
if ($inv.Fonts) { Add-Md "- fonts added after install: $($inv.Fonts.Count) ($(($inv.Fonts | Select-Object -First 15) -join ', '))" }

$md | Set-Content (Join-Path $outDir 'Inventory.md') -Encoding UTF8
Write-Host "Done: $outDir"
