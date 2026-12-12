<#
  Build-PxeFiles.ps1  -  network-boot files for the Windows 11 custom build.

  Makes, from the build folder:
    <Out>\tftp\bootmgfw.efi        Microsoft-signed boot manager (works with Secure Boot on)
    <Out>\tftp\boot\bcd            the ISO's BCD, menu timeout 0
    <Out>\tftp\boot\boot.sdi, fonts
    <Out>\tftp\sources\boot.wim    Setup WinPE (index 2) with pxeinstall.cmd as its shell
    <Out>\autounattend-pxe.xml     autounattend.xml made valid for Setup run from a share
    <Out>\autounattend-wipe.xml    the same + "wipe disk 0" (used only when the PC
                                   has exactly one disk and it has no partitions)
  pxeinstall.cmd connects to \\<Server>\<Share> (a copy of the build folder) and runs
  Setup from there. Every other case stops at the disk page as before.

  Run elevated on the build machine:  powershell -ExecutionPolicy Bypass -File Build-PxeFiles.ps1 -Server <ip> -PassFile <file>
#>
param(
  [string]$Build    = 'C:\temp\Windows 11',
  [string]$Out      = 'C:\temp\pxe',
  [Parameter(Mandatory)][string]$Server,   # IP of the PXE/SMB server
  [string]$Share    = 'win11',
  [string]$User     = 'pxe',
  [Parameter(Mandatory)][string]$PassFile
)
$ErrorActionPreference = 'Stop'
$pass = (Get-Content -LiteralPath $PassFile -Raw).Trim()
if ($pass -notmatch '^[A-Za-z0-9]{16,}$') { throw 'Password must be 16+ letters/digits (it goes into a .cmd file).' }

$tftp  = Join-Path $Out 'tftp'
$mount = Join-Path $Out 'mount'
if (Test-Path $mount) { dism /English /Unmount-Image /MountDir:$mount /Discard | Out-Null }
if (Test-Path $Out) { Remove-Item $Out -Recurse -Force }
New-Item -ItemType Directory -Force "$tftp\boot", "$tftp\sources", $mount | Out-Null

# --- boot manager, sdi, fonts (all lower case: dnsmasq runs with --tftp-lowercase)
Copy-Item "$Build\efi\boot\bootx64.efi" "$tftp\bootmgfw.efi"
Copy-Item "$Build\boot\boot.sdi"        "$tftp\boot\boot.sdi"
New-Item -ItemType Directory -Force "$tftp\boot\fonts" | Out-Null
Get-ChildItem "$Build\efi\microsoft\boot\fonts" -File | ForEach-Object { Copy-Item $_.FullName ("$tftp\boot\fonts\" + $_.Name.ToLower()) }
# bootmgr also looks under \efi\microsoft\boot: fonts, resources\bootres.dll (logo and
# progress bar), boot.stl, winsipolicy.p7b. Without them the boot screen is blank.
$eb = "$Build\efi\microsoft\boot"
Get-ChildItem $eb -Recurse -File | Where-Object {
  $_.DirectoryName -ne $eb -or $_.Extension -in '.stl', '.p7b' } | ForEach-Object {
  $dst = Join-Path "$tftp\efi\microsoft\boot" $_.FullName.Substring($eb.Length + 1).ToLower()
  New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
  Copy-Item $_.FullName $dst
}

# --- BCD: the ISO's own (already ramdisk=[boot]\sources\boot.wim), no menu wait
$bcd = "$tftp\boot\bcd"
Copy-Item "$Build\efi\microsoft\boot\bcd" $bcd
attrib -r -s -h $bcd
bcdedit /store $bcd /set '{bootmgr}' timeout 0 | Out-Null
bcdedit /store $bcd /deletevalue '{bootmgr}' toolsdisplayorder | Out-Null
bcdedit /store $bcd /set '{default}' description 'Windows 11 network install' | Out-Null
bcdedit /store $bcd /set '{7619dcc8-fafe-11d9-b411-000476eba25f}' ramdisktftpblocksize 1456 | Out-Null
Get-ChildItem $tftp -Recurse -File | ForEach-Object { attrib -r -s -h $_.FullName }

# --- boot.wim: Setup image only, with our shell
dism /English /Export-Image /SourceImageFile:"$Build\sources\boot.wim" /SourceIndex:2 /DestinationImageFile:"$tftp\sources\boot.wim" /Compress:max
if ($LASTEXITCODE) { throw "export failed $LASTEXITCODE" }
dism /English /Mount-Image /ImageFile:"$tftp\sources\boot.wim" /Index:1 /MountDir:$mount
if ($LASTEXITCODE) { throw "mount failed $LASTEXITCODE" }
try {
  $sys = "$mount\Windows\System32"
  Set-Content -LiteralPath "$sys\winpeshl.ini" -Encoding ASCII -Value @'
[LaunchApps]
%SYSTEMROOT%\System32\wpeinit.exe
%SYSTEMROOT%\System32\cmd.exe, /c %SYSTEMROOT%\System32\pxeinstall.cmd
'@
  Set-Content -LiteralPath "$sys\pxe-listdisk.txt" -Encoding ASCII -Value 'list disk'
  Set-Content -LiteralPath "$sys\pxe-listpart.txt" -Encoding ASCII -Value "select disk 0`r`nlist partition"
  $cmd = @'
@echo off
setlocal enabledelayedexpansion
title Windows 11 network install
color 1F
echo.
echo   Windows 11 network install (custom build)
echo   ====================================
echo   Waiting for the network...
wpeutil WaitForNetwork >nul 2>&1
set TRIES=0
:connect
net use Z: \\__SERVER__\__SHARE__ /user:__USER__ __PASS__ /persistent:no >nul 2>&1
if exist Z:\sources\setup.exe goto connected
set /a TRIES+=1
if !TRIES! geq 40 goto fail
ping -n 4 127.0.0.1 >nul
goto connect

:fail
echo.
echo   Could not reach \\__SERVER__\__SHARE__ (the network card may need a driver).
ipconfig
echo   Type EXIT to reboot.
cmd /k
goto :eof

:connected
set UA=Z:\autounattend-pxe.xml
diskpart /s X:\Windows\System32\pxe-listdisk.txt > X:\pxe-disks.txt
set N=0
rem Setup WinPE has no findstr: use find only
for /f %%c in ('find /v "###" X:\pxe-disks.txt ^| find /c "  Disk "') do set N=%%c
if not "!N!"=="1" goto run
diskpart /s X:\Windows\System32\pxe-listpart.txt > X:\pxe-parts.txt
find "There are no partitions" X:\pxe-parts.txt >nul && set UA=Z:\autounattend-wipe.xml

:run
echo.
echo   Disks found: !N!
if "!UA!"=="Z:\autounattend-wipe.xml" (
  echo   One blank disk: it will be partitioned and installed automatically.
) else (
  echo   Setup will stop at the disk page so you can choose.
)
echo.
Z:\sources\setup.exe /unattend:!UA!
'@
  $cmd = $cmd.Replace('__SERVER__',$Server).Replace('__SHARE__',$Share).Replace('__USER__',$User).Replace('__PASS__',$pass)
  Set-Content -LiteralPath "$sys\pxeinstall.cmd" -Encoding ASCII -Value $cmd
}
catch { dism /English /Unmount-Image /MountDir:$mount /Discard | Out-Null; throw }
dism /English /Unmount-Image /MountDir:$mount /Commit
if ($LASTEXITCODE) { throw "unmount failed $LASTEXITCODE" }
Remove-Item $mount -Force

# --- answer files for network installs
# Setup run from a share validates strictly: UseConfigurationSet inside UserData (where the
# USB copy has it; the USB's Setup ignores it) fails the whole file. Drop it: $OEM$ is
# found under sources\ anyway.
$xml = Get-Content -LiteralPath "$Build\autounattend.xml" -Raw
$xml = [regex]::Replace($xml, '\s*<UseConfigurationSet>[^<]*</UseConfigurationSet>', '')
$null = [xml]$xml
Set-Content -LiteralPath "$Out\autounattend-pxe.xml" -Value $xml -Encoding UTF8   # disk page
# autounattend-wipe.xml: the same + DiskConfiguration/InstallTo for disk 0
$disk = @'
    <DiskConfiguration>
      <Disk wcm:action="add">
        <DiskID>0</DiskID>
        <WillWipeDisk>true</WillWipeDisk>
        <CreatePartitions>
          <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>300</Size></CreatePartition>
          <CreatePartition wcm:action="add"><Order>2</Order><Type>MSR</Type><Size>16</Size></CreatePartition>
          <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
        </CreatePartitions>
        <ModifyPartitions>
          <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
          <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>2</PartitionID></ModifyPartition>
          <ModifyPartition wcm:action="add"><Order>3</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter></ModifyPartition>
        </ModifyPartitions>
      </Disk>
    </DiskConfiguration>
    <ImageInstall>
      <OSImage>
        <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
      </OSImage>
    </ImageInstall>

'@
$marker = '<!-- No DiskConfiguration on purpose'
if ($xml.IndexOf($marker) -lt 0) { throw 'marker comment not found in autounattend.xml' }
$xml = $xml.Replace($marker, $disk + '    <!-- PXE copy, used ONLY when the PC has one disk with no partitions. Original note:' + $marker.Substring(4))
$null = [xml]$xml   # must still parse
Set-Content -LiteralPath "$Out\autounattend-wipe.xml" -Value $xml -Encoding UTF8

Get-ChildItem $Out -Recurse -File | Select-Object FullName, Length | Format-Table -AutoSize
'Done.'
