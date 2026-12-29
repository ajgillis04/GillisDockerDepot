<#
.SYNOPSIS
    Turns on the Windows OpenSSH server so a helper can reach this PC with SSH keys.

.DESCRIPTION
    Run once in an elevated PowerShell (for example during a Quick Assist session).
    - Installs the OpenSSH Server optional feature if it is missing.
    - Starts sshd and sets it to start automatically.
    - Allows key logins only (PasswordAuthentication no), PowerShell as the shell.
    - Adds the public key(s) to administrators_authorized_keys (admins) and to the
      signed-in user's own authorized_keys, limited with from="..." to -AllowFrom.
    - Limits the firewall rule to the local subnet plus -AllowFrom.
    Prints the computer name, user name and IP addresses at the end.

    -Remove undoes it: removes the key lines whose comment starts with -KeyComment, stops and disables sshd,
    and disables the firewall rule. The OpenSSH feature itself is left installed.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File Enable-SupportSsh.ps1 -PublicKey "ssh-ed25519 AAAA... helper-pc1;ssh-ed25519 BBBB... helper-pc2" -AllowFrom "192.168.1.0/24,10.0.0.0/24"
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File Enable-SupportSsh.ps1 -Remove -KeyComment helper
#>
[CmdletBinding()]
param(
    # One or more public key lines; several can be joined with ';' (handy from a .cmd file).
    [string[]]$PublicKey,
    # Extra source networks (CIDR, comma separated) allowed in, besides the local subnet.
    [string]$AllowFrom = "",
    # Used by -Remove: removes every key whose comment starts with this (e.g. "helper" removes
    # helper-pc1 and helper-pc2).
    [string]$KeyComment,
    [switch]$Remove,
    # Skip the Windows optional feature and use the Win32-OpenSSH MSI straight away
    # (for PCs where Add-WindowsCapability fails or hangs).
    [switch]$UseMsi
)

$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Run this from an elevated PowerShell (Run as administrator)." -ForegroundColor Red
    exit 1
}

$sshDir     = Join-Path $env:ProgramData 'ssh'
$adminKeys  = Join-Path $sshDir 'administrators_authorized_keys'
$configFile = Join-Path $sshDir 'sshd_config'
$ruleName   = 'OpenSSH-Server-In-TCP'

# The person signed in at the console (may differ from the elevated account).
$consoleUser = (Get-CimInstance Win32_ComputerSystem).UserName      # DOMAIN\user or $null
$consoleProfile = $null
if ($consoleUser) {
    try {
        $sid = (New-Object Security.Principal.NTAccount($consoleUser)).Translate([Security.Principal.SecurityIdentifier]).Value
        $consoleProfile = (Get-CimInstance Win32_UserProfile -Filter "SID='$sid'").LocalPath
    } catch { }
}
$userKeys = if ($consoleProfile) { Join-Path $consoleProfile '.ssh\authorized_keys' } else { $null }

function Remove-KeyLines([string]$Path, [string]$Comment) {
    if (-not (Test-Path $Path)) { return }
    $lines = @(Get-Content $Path | Where-Object { $_ -notmatch ('\s' + [regex]::Escape($Comment) + '\S*\s*$') })
    Set-Content -Path $Path -Value $lines -Encoding ascii
}

if ($Remove) {
    if (-not $KeyComment) { Write-Host "Give -KeyComment (the text at the end of the key line)." -ForegroundColor Red; exit 1 }
    Remove-KeyLines $adminKeys $KeyComment
    if ($userKeys) { Remove-KeyLines $userKeys $KeyComment }
    Stop-Service sshd -ErrorAction SilentlyContinue
    Set-Service sshd -StartupType Disabled -ErrorAction SilentlyContinue
    Disable-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    Write-Host "Removed the key, stopped and disabled sshd, disabled the firewall rule." -ForegroundColor Green
    exit 0
}

$keys = @($PublicKey | ForEach-Object { $_ -split '[;\r\n]+' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$bad  = @($keys | Where-Object { $_ -notmatch '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-\S+) \S+ \S+' })
if (-not $keys -or $bad) {
    Write-Host "Give -PublicKey with full public key lines (ssh-ed25519 AAAA... comment), each with a comment." -ForegroundColor Red
    exit 1
}

# 1. OpenSSH Server feature
#    If Windows can't fetch the feature (0x800f081f "source files could not be found", common
#    with Windows Update policies or a damaged component store), fall back to Microsoft's
#    Win32-OpenSSH MSI from GitHub. Both use the same sshd service and C:\ProgramData\ssh.
function Install-SshFeature {
    $cap = Get-WindowsCapability -Online | Where-Object Name -like 'OpenSSH.Server*' | Select-Object -First 1
    if ($cap -and $cap.State -ne 'Installed') {
        Write-Host "Installing the OpenSSH Server Windows feature (a few minutes)..."
        try { Add-WindowsCapability -Online -Name $cap.Name -ErrorAction Stop | Out-Null }
        catch { Write-Host "Windows feature install failed: $($_.Exception.Message.Trim())" -ForegroundColor Yellow }
    }
}
function Install-SshMsi {
    Write-Host "Installing OpenSSH from Microsoft's GitHub release..."
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'ARM64' } else { 'Win64' }
    $rel  = Invoke-RestMethod 'https://api.github.com/repos/PowerShell/Win32-OpenSSH/releases/latest' -UseBasicParsing
    $msi  = $rel.assets | Where-Object { $_.name -match "^OpenSSH-$arch-.*\.msi$" } | Select-Object -First 1
    if (-not $msi) { throw "No OpenSSH-$arch MSI in release $($rel.tag_name)" }
    $file = Join-Path $env:TEMP $msi.name
    Invoke-WebRequest $msi.browser_download_url -OutFile $file -UseBasicParsing
    $sig = Get-AuthenticodeSignature $file
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Microsoft') { throw "MSI signature not valid Microsoft: $($sig.Status)" }
    # 1618 = another install is still running (seen right after other app installs in a
    # build); wait for it rather than falling back to the slow Windows feature.
    for ($try = 1; $try -le 12; $try++) {
        $p = Start-Process msiexec.exe -ArgumentList "/i `"$file`" /qn /norestart" -Wait -PassThru
        if ($p.ExitCode -ne 1618) { break }
        Write-Host "  Another install is running; trying again in 15 seconds ($try/12)..."
        Start-Sleep -Seconds 15
    }
    Remove-Item $file -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -notin 0, 3010) { throw "OpenSSH MSI failed with exit code $($p.ExitCode)" }
    Write-Host "Installed OpenSSH $($rel.tag_name)."
}
# -UseMsi: GitHub MSI first (quick), the Windows feature only if that fails.
# Default: the Windows feature first, the MSI if that fails.
if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
    if ($UseMsi) {
        try { Install-SshMsi } catch { Write-Host "MSI install failed: $($_.Exception.Message)" -ForegroundColor Yellow; Install-SshFeature }
    } else {
        Install-SshFeature
        if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) { Install-SshMsi }
    }
}
if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) { throw "OpenSSH Server could not be installed." }

# 2. Service: start once so it writes its default config and host keys
Set-Service sshd -StartupType Automatic
Start-Service sshd
Start-Sleep -Seconds 2

# 3. Config: keys only
$cfg = Get-Content $configFile
$cfg = $cfg | ForEach-Object {
    if ($_ -match '^\s*#?\s*PasswordAuthentication\s') { 'PasswordAuthentication no' }
    elseif ($_ -match '^\s*#?\s*PubkeyAuthentication\s') { 'PubkeyAuthentication yes' }
    else { $_ }
}
if (-not ($cfg -match '^PasswordAuthentication no')) { $cfg = @('PasswordAuthentication no') + $cfg }
Set-Content -Path $configFile -Value $cfg -Encoding ascii

# 4. PowerShell as the login shell
New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -PropertyType String -Force `
    -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" | Out-Null

# 5. Key lines (with from= so the key only works from the allowed networks)
function Get-LanAddresses {
    Get-NetIPAddress -AddressFamily IPv4 |
        Where-Object { $_.PrefixOrigin -in 'Dhcp','Manual' -and $_.InterfaceAlias -notmatch 'vEthernet|WSL|Loopback|VirtualBox|VMware|WireGuard|Tailscale' }
}
$sources = @()
foreach ($ip in (Get-LanAddresses)) {
    # local subnet in CIDR form
    $bytes = ([Net.IPAddress]::Parse($ip.IPAddress)).GetAddressBytes()
    $maskBytes = [byte[]](0, 0, 0, 0)
    for ($i = 0; $i -lt $ip.PrefixLength; $i++) { $maskBytes[[math]::Floor($i / 8)] = $maskBytes[[math]::Floor($i / 8)] -bor (128 -shr ($i % 8)) }
    $net = for ($i = 0; $i -lt 4; $i++) { $bytes[$i] -band $maskBytes[$i] }
    $sources += ('{0}/{1}' -f ($net -join '.'), $ip.PrefixLength)
}
if ($AllowFrom) { $sources += ($AllowFrom -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ } }
$sources = $sources | Select-Object -Unique

function Add-KeyLine([string]$Path, [string]$Line, [string]$Comment) {
    $dir = Split-Path $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Remove-KeyLines $Path $Comment
    Add-Content -Path $Path -Value $Line -Encoding ascii
}

foreach ($k in $keys) {
    $comment = ($k -split '\s+', 3)[2]
    $line    = 'from="{0}" {1}' -f ($sources -join ','), $k
    Add-KeyLine $adminKeys $line $comment
    if ($userKeys) { Add-KeyLine $userKeys $line $comment }
}
icacls.exe $adminKeys /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F" | Out-Null

if ($userKeys) {
    icacls.exe $userKeys /inheritance:r /grant "${consoleUser}:F" /grant "*S-1-5-18:F" /grant "*S-1-5-32-544:F" | Out-Null
}

# 6. Firewall: local subnet + allowed networks only
$remote = @('LocalSubnet') + @($sources)
if (-not (Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name $ruleName -DisplayName 'OpenSSH Server (sshd)' -Direction Inbound `
        -Protocol TCP -LocalPort 22 -Action Allow | Out-Null
}
Set-NetFirewallRule -Name $ruleName -Enabled True -Profile Any -RemoteAddress $remote

Restart-Service sshd

# 7. Report
$ips = (Get-LanAddresses).IPAddress -join ', '
Write-Host ""
Write-Host "SSH is on." -ForegroundColor Green
Write-Host ("  Computer : {0}" -f $env:COMPUTERNAME)
Write-Host ("  User     : {0}" -f $consoleUser)
Write-Host ("  IP       : {0}" -f $ips)
Write-Host ("  Allowed  : {0}" -f ($sources -join ', '))
Write-Host ""
Write-Host ("  Keys     : {0}" -f (($keys | ForEach-Object { ($_ -split '\s+', 3)[2] }) -join ', '))
Write-Host ""
Write-Host "Undo later with the Remove launcher (-Remove -KeyComment <comment prefix>)."
