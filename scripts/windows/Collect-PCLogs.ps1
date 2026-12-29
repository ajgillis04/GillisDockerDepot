# Collect-PCLogs.ps1
# For troubleshooting a friend's or family member's PC without remote access.
# Collects crash/freeze evidence from the last 30 days into one zip on the desktop
# (resets, unexpected shutdowns, blue screens, WHEA hardware errors, display driver
# resets, app crashes/hangs, boot/shutdown/sleep history, Reliability Monitor,
# filtered System/Application .evtx, minidumps). Nothing is uploaded; the user
# emails the zip. Typical size about 5 MB; drops the .evtx files if over 20 MB.
#
# Install: copy to C:\ProgramData\PCLogs\ and make a Public desktop shortcut:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\PCLogs\Collect-PCLogs.ps1"
# with "Run as administrator" ticked (needed to read C:\Windows\Minidump).
$ErrorActionPreference = 'SilentlyContinue'
$days  = 30
$since = (Get-Date).AddDays(-$days)
$stamp = Get-Date -Format 'yyyy-MM-dd_HHmm'
$work  = Join-Path $env:TEMP "PC-logs-$stamp"
$desk  = [Environment]::GetFolderPath('Desktop')
$zip   = Join-Path $desk "PC-logs-$stamp.zip"
New-Item -ItemType Directory -Force $work | Out-Null
Write-Host "Collecting logs, this takes about a minute..."

$s = New-Object System.Collections.Generic.List[string]
function Add-Line($t) { $s.Add([string]$t) }
$os   = Get-CimInstance Win32_OperatingSystem
$bios = Get-CimInstance Win32_BIOS
$bb   = Get-CimInstance Win32_BaseBoard
Add-Line "PC log report  $(Get-Date -Format 'yyyy-MM-dd HH:mm')  computer $env:COMPUTERNAME"
Add-Line "Windows $($os.Caption) build $($os.BuildNumber)   last boot $($os.LastBootUpTime)"
Add-Line "Board $($bb.Manufacturer) $($bb.Product)   BIOS $($bios.SMBIOSBIOSVersion) ($($bios.ReleaseDate))"
Add-Line "CPU $((Get-CimInstance Win32_Processor).Name)"
Get-CimInstance Win32_PhysicalMemory | % { Add-Line ("RAM {0} {1} GB rated {2} running {3}" -f $_.PartNumber.Trim(), ($_.Capacity/1GB), $_.Speed, $_.ConfiguredClockSpeed) }
Get-CimInstance Win32_VideoController | % { Add-Line "GPU $($_.Name) driver $($_.DriverVersion) ($($_.DriverDate))" }
Get-PhysicalDisk | % { Add-Line "Disk $($_.FriendlyName) health $($_.HealthStatus)" }
Add-Line ""

function Add-Events($title, $filter, [int]$max = 200) {
  Add-Line "== $title"
  $ev = Get-WinEvent -FilterHashtable $filter -MaxEvents $max
  if (!$ev) { Add-Line "  none"; Add-Line ""; return }
  foreach ($e in $ev) {
    $m = ($e.Message -split "`r?`n" | ? { $_.Trim() } | select -First 3) -join ' | '
    if ($m.Length -gt 300) { $m = $m.Substring(0,300) }
    Add-Line ("  {0:yyyy-MM-dd HH:mm:ss}  {1} {2}  {3}" -f $e.TimeCreated, $e.ProviderName, $e.Id, $m)
  }
  Add-Line ""
}
Add-Events 'Hard resets (Kernel-Power 41)'            @{LogName='System';Id=41;StartTime=$since}
Add-Events 'Unexpected shutdowns (6008)'              @{LogName='System';Id=6008;StartTime=$since}
Add-Events 'Blue screens (BugCheck 1001)'             @{LogName='System';ProviderName='Microsoft-Windows-WER-SystemErrorReporting';StartTime=$since}
Add-Events 'Hardware errors (WHEA)'                   @{LogName='System';ProviderName='Microsoft-Windows-WHEA-Logger';StartTime=$since}
Add-Events 'Display driver resets (4101)'             @{LogName='System';Id=4101;StartTime=$since}
Add-Events 'App crashes (1000) and hangs (1002)'      @{LogName='Application';Id=1000,1002;StartTime=$since}
Add-Events 'Boots (6005), clean shutdowns (6006), shutdown requests (1074), sleep (42), wake (Power-Troubleshooter 1)' @{LogName='System';Id=6005,6006,1074,42,1;StartTime=$since} 400
$s | Set-Content (Join-Path $work 'summary.txt') -Encoding UTF8

Get-CimInstance Win32_ReliabilityRecords | ? { $_.TimeGenerated -ge $since } |
  select TimeGenerated, SourceName, EventIdentifier, ProductName, Message |
  Export-Csv (Join-Path $work 'reliability.csv') -NoTypeInformation

$ms = [int64]$days * 86400000
foreach ($log in 'System','Application') {
  wevtutil epl $log (Join-Path $work "$log.evtx") "/q:*[System[TimeCreated[timediff(@SystemTime) <= $ms]]]"
}

$md = Join-Path $work 'Minidump'; New-Item -ItemType Directory -Force $md | Out-Null
Get-ChildItem C:\Windows\Minidump -Filter *.dmp | ? { $_.LastWriteTime -ge $since } | Copy-Item -Destination $md
Get-ChildItem C:\Windows\LiveKernelReports -Recurse -Filter *.dmp |
  select FullName, Length, LastWriteTime | Out-File (Join-Path $work 'livekernelreports-list.txt')

Compress-Archive -Path "$work\*" -DestinationPath $zip -Force
if ((Get-Item $zip).Length -gt 20MB) {
  Remove-Item "$work\*.evtx"; Compress-Archive -Path "$work\*" -DestinationPath $zip -Force
}
Remove-Item $work -Recurse -Force
$mb = '{0:N1}' -f ((Get-Item $zip).Length / 1MB)
Write-Host ""
Write-Host "Done: $zip ($mb MB)" -ForegroundColor Green
Write-Host "Email this file to whoever is helping you, and say roughly when the problem happened and what you were doing."
Start-Process explorer.exe "/select,`"$zip`""
Read-Host "Press Enter to close"
