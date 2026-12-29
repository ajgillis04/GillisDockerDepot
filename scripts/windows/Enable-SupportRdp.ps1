<#
.SYNOPSIS
    Turns on Remote Desktop for helping someone: gives their local account a password, signs
    them in automatically (so they never type it), and opens RDP only to trusted networks.

.DESCRIPTION
    Run elevated on the PC itself. Asks for the password twice (hidden), then:
    - sets it on the account (default: the person signed in at the console),
    - turns on automatic sign-in. The password is stored as the LSA secret
      DefaultPassword (encrypted, the way Sysinternals Autologon stores it), never as
      plain text in the registry.
    - turns on Remote Desktop with Network Level Authentication, adds a non-admin account
      to Remote Desktop Users, and limits the Remote Desktop firewall rules to the local
      subnet plus -AllowFrom. Needs Windows Pro or better (Home has no RDP server).
    The password is never shown, logged or written to a file.
    -SkipPassword leaves the password and automatic sign-in alone (RDP part only).
    -PasswordSecret <name> takes the password from that LSA secret instead of asking (an
    unattended build stores it there up front), then deletes that secret.
    Shadowing (asked, or -Shadow Yes/No): lets an admin join the signed-in session to watch
    and help (mstsc /v:PC /shadow:<session> /control) without signing the person out; Windows
    asks the person to allow it each time. Opens the Remote Desktop - Shadow rule the same way.

    -Disable turns Remote Desktop and automatic sign-in off again and deletes the stored
    password (the account keeps its password).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File Enable-SupportRdp.ps1 -AllowFrom "192.168.1.0/24,10.0.0.0/24"
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File Enable-SupportRdp.ps1 -UserName Pat -AllowFrom "192.168.1.0/24"
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File Enable-SupportRdp.ps1 -Disable
#>
[CmdletBinding()]
param(
    [string]$UserName,
    # Extra source networks (CIDR, comma separated) allowed to Remote Desktop, besides the local subnet.
    [string]$AllowFrom = "",
    [switch]$SkipPassword,
    # Read the password from this LSA secret (e.g. L$MyBuild) instead of asking; deleted afterwards.
    [string]$PasswordSecret,
    # Yes/No skips the question about shadowing.
    [ValidateSet('', 'Yes', 'No')][string]$Shadow = '',
    [switch]$Disable
)

$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Run this from an elevated PowerShell (Run as administrator)." -ForegroundColor Red
    exit 1
}

# LSA private data: the same store Sysinternals Autologon uses for DefaultPassword.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class LsaSecret {
    [StructLayout(LayoutKind.Sequential)]
    struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [StructLayout(LayoutKind.Sequential)]
    struct LSA_OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
    [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr SystemName, ref LSA_OBJECT_ATTRIBUTES ObjectAttributes, uint DesiredAccess, out IntPtr PolicyHandle);
    [DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr PolicyHandle, ref LSA_UNICODE_STRING KeyName, IntPtr PrivateData);
    [DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr PolicyHandle, ref LSA_UNICODE_STRING KeyName, ref LSA_UNICODE_STRING PrivateData);
    [DllImport("advapi32.dll")] static extern uint LsaRetrievePrivateData(IntPtr PolicyHandle, ref LSA_UNICODE_STRING KeyName, out IntPtr PrivateData);
    [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr PolicyHandle);
    [DllImport("advapi32.dll")] static extern uint LsaFreeMemory(IntPtr Buffer);
    [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint Status);
    const uint POLICY_CREATE_SECRET = 0x20, POLICY_GET_PRIVATE_INFORMATION = 0x4;

    static LSA_UNICODE_STRING Str(string s) {
        var u = new LSA_UNICODE_STRING();
        u.Buffer = Marshal.StringToHGlobalUni(s);
        u.Length = (ushort)(s.Length * 2);
        u.MaximumLength = (ushort)(s.Length * 2 + 2);
        return u;
    }
    static IntPtr Open(uint access) {
        var attr = new LSA_OBJECT_ATTRIBUTES(); attr.Length = Marshal.SizeOf(attr);
        IntPtr h; uint st = LsaOpenPolicy(IntPtr.Zero, ref attr, access, out h);
        if (st != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
        return h;
    }
    // value == null deletes the secret
    public static void Set(string name, string value) {
        IntPtr h = Open(POLICY_CREATE_SECRET);
        var key = Str(name);
        try {
            uint st;
            if (value == null) { st = LsaStorePrivateData(h, ref key, IntPtr.Zero); }
            else { var data = Str(value); try { st = LsaStorePrivateData(h, ref key, ref data); } finally { Marshal.ZeroFreeGlobalAllocUnicode(data.Buffer); } }
            if (st != 0 && !(value == null && st == 0xC0000034)) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
        } finally { Marshal.FreeHGlobal(key.Buffer); LsaClose(h); }
    }
    public static string Get(string name) {
        IntPtr h = Open(POLICY_GET_PRIVATE_INFORMATION);
        var key = Str(name);
        try {
            IntPtr p; uint st = LsaRetrievePrivateData(h, ref key, out p);
            if (st != 0) return null;
            try {
                var u = (LSA_UNICODE_STRING)Marshal.PtrToStructure(p, typeof(LSA_UNICODE_STRING));
                return Marshal.PtrToStringUni(u.Buffer, u.Length / 2);
            } finally { LsaFreeMemory(p); }
        } finally { Marshal.FreeHGlobal(key.Buffer); LsaClose(h); }
    }
    public static bool Exists(string name) {
        IntPtr h = Open(POLICY_GET_PRIVATE_INFORMATION);
        var key = Str(name);
        try {
            IntPtr p; uint st = LsaRetrievePrivateData(h, ref key, out p);
            if (st == 0) { LsaFreeMemory(p); return true; }
            return false;
        } finally { Marshal.FreeHGlobal(key.Buffer); LsaClose(h); }
    }
}
'@

$winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$ts       = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$rdpGroup = '@FirewallAPI.dll,-28752'          # "Remote Desktop" rule group, any language
$tsPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'

if ($Disable) {
    Set-ItemProperty $winlogon -Name AutoAdminLogon -Value '0'
    Remove-ItemProperty $winlogon -Name DefaultPassword -ErrorAction SilentlyContinue
    [LsaSecret]::Set('DefaultPassword', $null)
    Set-ItemProperty $ts -Name fDenyTSConnections -Value 1 -Type DWord
    Disable-NetFirewallRule -Group $rdpGroup -ErrorAction SilentlyContinue
    Remove-ItemProperty $tsPolicy -Name Shadow -ErrorAction SilentlyContinue
    Write-Host "Remote Desktop and automatic sign-in are off; the stored password is deleted." -ForegroundColor Green
    exit 0
}

if (-not $UserName) {
    $console = (Get-CimInstance Win32_ComputerSystem).UserName      # COMPUTER\user
    if (-not $console) { Write-Host "Nobody is signed in at the screen: give -UserName." -ForegroundColor Red; exit 1 }
    $UserName = ($console -split '\\')[-1]
}
$account = Get-LocalUser -Name $UserName -ErrorAction SilentlyContinue
if (-not $account) { Write-Host "No local account named '$UserName'." -ForegroundColor Red; exit 1 }

$edition = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID
if ($edition -match 'Core') { Write-Host "This is Windows Home ($edition): it has no Remote Desktop server. Nothing changed." -ForegroundColor Red; exit 1 }

if ($PasswordSecret -and -not $SkipPassword) {
    $plain = [LsaSecret]::Get($PasswordSecret)
    if (-not $plain) { Write-Host "No password in the LSA secret '$PasswordSecret'. Nothing changed." -ForegroundColor Red; exit 1 }
    $p1 = ConvertTo-SecureString $plain -AsPlainText -Force
    $plain = $null
    Write-Host "Setting the stored password and automatic sign-in for '$UserName' on $env:COMPUTERNAME."
} elseif (-not $SkipPassword) {
    Write-Host "Setting a password and automatic sign-in for '$UserName' on $env:COMPUTERNAME."
    do {
        $p1 = Read-Host "Password" -AsSecureString
        $p2 = Read-Host "Same password again" -AsSecureString
        $b1 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($p1)
        $b2 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($p2)
        try {
            $same  = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b1) -ceq [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b2)
            $empty = $p1.Length -eq 0
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b1); [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b2)
        }
        if ($empty) { Write-Host "The password can't be empty." -ForegroundColor Yellow }
        elseif (-not $same) { Write-Host "They don't match, try again." -ForegroundColor Yellow }
    } until ($same -and -not $empty)
}

if (-not $SkipPassword) {
    # 1. account password (never expires, so automatic sign-in keeps working)
    $account | Set-LocalUser -Password $p1 -PasswordNeverExpires $true

    # 2. automatic sign-in, password in the LSA secret
    $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($p1)
    try { [LsaSecret]::Set('DefaultPassword', [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b)) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
    Remove-ItemProperty $winlogon -Name DefaultPassword -ErrorAction SilentlyContinue     # never plain text
    Set-ItemProperty $winlogon -Name AutoAdminLogon -Value '1'
    Set-ItemProperty $winlogon -Name DefaultUserName -Value $UserName
    Set-ItemProperty $winlogon -Name DefaultDomainName -Value $env:COMPUTERNAME
    Remove-ItemProperty $winlogon -Name AutoLogonCount -ErrorAction SilentlyContinue      # a count would switch it off after N sign-ins
    # Windows Hello's "passwordless" option hides password sign-in and breaks automatic sign-in
    $pwl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device'
    if (-not (Test-Path $pwl)) { New-Item $pwl -Force | Out-Null }
    Set-ItemProperty $pwl -Name DevicePasswordLessBuildVersion -Value 0 -Type DWord
    if ($PasswordSecret) { [LsaSecret]::Set($PasswordSecret, $null) }     # its job is done
}

# 3. Remote Desktop on, NLA required, account allowed in
Set-ItemProperty $ts -Name fDenyTSConnections -Value 0 -Type DWord
Set-ItemProperty "$ts\WinStations\RDP-Tcp" -Name UserAuthentication -Value 1 -Type DWord
$isAdmin = @(Get-LocalGroupMember -SID 'S-1-5-32-544' | Where-Object { $_.Name -match ('\\' + [regex]::Escape($UserName) + '$') }).Count -gt 0
if (-not $isAdmin) {
    $inRdp = @(Get-LocalGroupMember -SID 'S-1-5-32-555' | Where-Object { $_.Name -match ('\\' + [regex]::Escape($UserName) + '$') }).Count -gt 0
    if (-not $inRdp) { Add-LocalGroupMember -SID 'S-1-5-32-555' -Member $UserName }
}

# 4. Firewall: Remote Desktop rules on, only from the local subnet + -AllowFrom
$remote = @('LocalSubnet') + @(($AllowFrom -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$rules = Get-NetFirewallRule -Group $rdpGroup | Where-Object Name -like 'RemoteDesktop-UserMode*'
$rules | Set-NetFirewallRule -Enabled True -Profile Any -RemoteAddress $remote

# 5. Shadowing (join the signed-in session; Windows asks the person each time)
if (-not $Shadow) {
    $ans = Read-Host "Also allow shadowing, so a helper can watch and share your screen while you work (Windows asks you each time)? [Y/n]"
    $Shadow = if ($ans -match '^\s*n') { 'No' } else { 'Yes' }
}
$shadowRule = Get-NetFirewallRule -Group $rdpGroup | Where-Object Name -like 'RemoteDesktop-Shadow*'
if ($Shadow -eq 'Yes') {
    if (-not (Test-Path $tsPolicy)) { New-Item $tsPolicy -Force | Out-Null }
    Set-ItemProperty $tsPolicy -Name Shadow -Value 1 -Type DWord      # 1 = full control, with the person's permission
    $shadowRule | Set-NetFirewallRule -Enabled True -Profile Any -RemoteAddress $remote
} else {
    Remove-ItemProperty $tsPolicy -Name Shadow -ErrorAction SilentlyContinue
    $shadowRule | Set-NetFirewallRule -Enabled False
}

$autoOk = $SkipPassword -or ([LsaSecret]::Exists('DefaultPassword') -and (Get-ItemProperty $winlogon).AutoAdminLogon -eq '1')
$rdpOk  = (Get-ItemProperty $ts).fDenyTSConnections -eq 0 -and @(Get-NetFirewallRule -Group $rdpGroup | Where-Object Enabled -eq 'True').Count -gt 0
$ips = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.PrefixOrigin -in 'Dhcp','Manual' -and $_.InterfaceAlias -notmatch 'vEthernet|WSL|Loopback' }).IPAddress -join ', '
Write-Host ""
if ($autoOk -and $rdpOk) {
    Write-Host "Remote Desktop is on." -ForegroundColor Green
    Write-Host ("  Computer : {0}" -f $env:COMPUTERNAME)
    Write-Host ("  User     : {0}{1}" -f $UserName, $(if (-not $SkipPassword) { ' (password set, signs in automatically)' }))
    Write-Host ("  IP       : {0}" -f $ips)
    Write-Host ("  Allowed  : {0}" -f ($remote -join ', '))
    Write-Host ("  Shadow   : {0}" -f $(if ($Shadow -eq 'Yes') { 'on (asks permission each time)' } else { 'off' }))
    if (-not $SkipPassword) { Write-Host "Keep the password somewhere safe: Remote Desktop needs it." }
} else {
    Write-Host "Something didn't stick: automatic sign-in $autoOk, Remote Desktop $rdpOk." -ForegroundColor Red
    exit 1
}
