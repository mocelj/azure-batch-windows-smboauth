<#
.SYNOPSIS
    Diagnostic probe for verifying Windows Logon Session (LUID) isolation, LSA Kerberos ticket
    insertion, child-process inheritance, and HKCU\Network hygiene on Azure Batch Windows nodes.

.DESCRIPTION
    Reads the current process token's `TOKEN_STATISTICS.AuthenticationId` (`LUID`) via Win32
    `GetTokenInformation`, inspects `klist`, verifies that UNC access fails before ticket insertion
    in a fresh Batch task logon session, inserts the Managed Identity SMB Kerberos ticket via
    `Connect-BatchSmbShare.ps1`, verifies UNC read/write + child-process inheritance, and confirms
    that `HKCU:\Network` contains zero persistent drive mappings.

    Pass `-LocalLuidCheckOnly` on any Windows machine to inspect the current process `LUID`,
    elevation level, `klist` cache, and `HKCU:\Network` state without touching Azure Files.

.PARAMETER StorageAccountName
    Name of the Azure Files storage account (`isSmbOAuthEnabled: true`). Required unless
    `-LocalLuidCheckOnly` is set.

.PARAMETER ShareName
    Name of the Azure Files SMB share. Defaults to `hpcshare`.

.PARAMETER ClientId
    Client ID of the User-Assigned Managed Identity attached to the Batch pool.

.PARAMETER EndpointSuffix
    Azure Files DNS suffix. Defaults to `file.core.windows.net`.

.PARAMETER ClientDir
    Directory containing `Connect-BatchSmbShare.ps1` and `AzFilesSmbMIClient` binaries.

.PARAMETER LocalLuidCheckOnly
    Executes only the local Win32 `LUID`, `klist`, child-process `LUID` inheritance, and
    `HKCU:\Network` checks without contacting IMDS or Azure Files.

.EXAMPLE
    ./scripts/Test-BatchLogonSessionProbe.ps1 -LocalLuidCheckOnly

.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File "%AZ_BATCH_NODE_SHARED_DIR%\azfilessmbmi\Test-BatchLogonSessionProbe.ps1" `
        -StorageAccountName 'batchsmbfil01234567' `
        -ShareName 'hpcshare' `
        -ClientId '00000000-0000-0000-0000-000000000000'
#>
[CmdletBinding()]
param(
    [Parameter()]
    [string]$StorageAccountName = '',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$ShareName = 'hpcshare',

    [Parameter()]
    [string]$ClientId = '',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$EndpointSuffix = 'file.core.windows.net',

    [Parameter()]
    [string]$ClientDir = '',

    [Parameter()]
    [switch]$LocalLuidCheckOnly,

    [Parameter(DontShow = $true)]
    [switch]$ChildLuidEmitOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not ('BatchSmbDiagnostics.TokenProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;

namespace BatchSmbDiagnostics
{
    public static class TokenProbe
    {
        private const uint TOKEN_QUERY = 0x0008;
        private const int TokenStatisticsClass = 10;

        [StructLayout(LayoutKind.Sequential)]
        private struct LUID
        {
            public uint LowPart;
            public int HighPart;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct TOKEN_STATISTICS
        {
            public LUID TokenId;
            public LUID AuthenticationId;
            public long ExpirationTime;
            public int TokenType;
            public int ImpersonationLevel;
            public uint DynamicCharged;
            public uint DynamicAvailable;
            public uint GroupCount;
            public uint PrivilegeCount;
            public LUID ModifiedId;
        }

        [DllImport("kernel32.dll", ExactSpelling = true)]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool OpenProcessToken(
            IntPtr ProcessHandle,
            uint DesiredAccess,
            out IntPtr TokenHandle);

        [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetTokenInformation(
            IntPtr TokenHandle,
            int TokenInformationClass,
            out TOKEN_STATISTICS TokenInformation,
            int TokenInformationLength,
            out int ReturnLength);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CloseHandle(IntPtr hObject);

        public static string GetCurrentLogonSessionLuidHex()
        {
            IntPtr hToken;
            if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, out hToken))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "OpenProcessToken failed.");
            }

            try
            {
                TOKEN_STATISTICS stats;
                int returnLength;
                int size = Marshal.SizeOf(typeof(TOKEN_STATISTICS));
                if (!GetTokenInformation(hToken, TokenStatisticsClass, out stats, size, out returnLength))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "GetTokenInformation(TokenStatistics) failed.");
                }

                return string.Format("0x{0:x8}{1:x8}", (uint)stats.AuthenticationId.HighPart, stats.AuthenticationId.LowPart);
            }
            finally
            {
                CloseHandle(hToken);
            }
        }

        public static bool IsCurrentProcessElevated()
        {
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            {
                WindowsPrincipal principal = new WindowsPrincipal(identity);
                return principal.IsInRole(WindowsBuiltInRole.Administrator);
            }
        }
    }
}
'@
}

$identityName = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$isElevated = [BatchSmbDiagnostics.TokenProbe]::IsCurrentProcessElevated()
$logonLuid = [BatchSmbDiagnostics.TokenProbe]::GetCurrentLogonSessionLuidHex()

if ($ChildLuidEmitOnly.IsPresent) {
    Write-Output $logonLuid
    return
}

# Verify child processes spawned from this task inherit the exact same Windows logon session LUID
$psExe = (Get-Process -Id $PID).Path
$childLuidRaw = & $psExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -ChildLuidEmitOnly
$childJson = ($childLuidRaw | Select-Object -Last 1).ToString().Trim()

$persistentDriveEntries = @()
if (Test-Path -LiteralPath 'HKCU:\Network') {
    $persistentDriveEntries = @(Get-ChildItem -LiteralPath 'HKCU:\Network' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty PSChildName)
}

$preKlist = (& klist.exe 2>&1 | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine

if ($LocalLuidCheckOnly.IsPresent) {
    return [PSCustomObject]@{
        ProbeMode                  = 'LocalLuidCheckOnly'
        ComputerName               = $env:COMPUTERNAME
        TaskId                     = $env:AZ_BATCH_TASK_ID
        Identity                   = $identityName
        IsElevated                 = $isElevated
        ProcessId                  = $PID
        LogonSessionLuid           = $logonLuid
        ChildProcessInheritedLuid  = [string]$childJson
        ChildLuidMatchesParent     = ($logonLuid -eq [string]$childJson)
        PersistentHkcuNetworkDrives = $persistentDriveEntries
        KlistSummary               = $preKlist
    }
}

if ([string]::IsNullOrWhiteSpace($StorageAccountName)) {
    throw 'Specify -StorageAccountName for the full Azure Files SMBOAuth probe, or pass -LocalLuidCheckOnly.'
}

if ([string]::IsNullOrWhiteSpace($ClientDir)) {
    if (-not [string]::IsNullOrWhiteSpace($env:AZ_BATCH_NODE_SHARED_DIR)) {
        $ClientDir = Join-Path $env:AZ_BATCH_NODE_SHARED_DIR 'azfilessmbmi'
    }
    else {
        $ClientDir = $PSScriptRoot
    }
}

$fqdn = '{0}.{1}' -f $StorageAccountName, $EndpointSuffix.TrimStart('.')
$uncRoot = '\\{0}\{1}' -f $fqdn, $ShareName
$expectedSpn = "cifs/$fqdn"

# 1. Confirm ticket is NOT present in this fresh Batch task logon session before insertion
$hadTicketBeforeConnect = $preKlist.IndexOf($expectedSpn, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
$uncAccessibleBeforeConnect = Test-Path -LiteralPath $uncRoot

# 2. Insert Kerberos ticket into this task's LUID via Connect-BatchSmbShare.ps1
$connectScript = Join-Path $ClientDir 'Connect-BatchSmbShare.ps1'
$connection = & $connectScript `
    -StorageAccountName $StorageAccountName `
    -ShareName $ShareName `
    -ClientId $ClientId `
    -EndpointSuffix $EndpointSuffix `
    -ClientDir $ClientDir

# 3. Inspect klist after insertion and execute UNC read/write + child-process read verification
$postKlist = (& klist.exe 2>&1 | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
$hasTicketAfterConnect = $postKlist.IndexOf($expectedSpn, [System.StringComparison]::OrdinalIgnoreCase) -ge 0

$taskLabel = if ([string]::IsNullOrWhiteSpace($env:AZ_BATCH_TASK_ID)) { "pid-$PID" } else { $env:AZ_BATCH_TASK_ID }
$probeDir = Join-Path $uncRoot 'probes'
New-Item -ItemType Directory -Path $probeDir -Force | Out-Null

$probeFile = Join-Path $probeDir ("probe-{0}-{1}.json" -f $taskLabel, ($logonLuid -replace '^0x', ''))
$payload = [ordered]@{
    timestampUtc     = (Get-Date).ToUniversalTime().ToString('o')
    computerName     = $env:COMPUTERNAME
    batchPoolId      = $env:AZ_BATCH_POOL_ID
    batchJobId       = $env:AZ_BATCH_JOB_ID
    batchTaskId      = $env:AZ_BATCH_TASK_ID
    identity         = $identityName
    isElevated       = $isElevated
    logonSessionLuid = $logonLuid
    ticketAcquireMs  = $connection.ElapsedMilliseconds
}
($payload | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $probeFile -Encoding UTF8

# Spawn a child cmd.exe process to verify child processes inherit SMB access via the task LUID
$childReadRaw = & cmd.exe /c "type `"$probeFile`""
if ($LASTEXITCODE -ne 0) {
    throw "Child cmd.exe failed to read '$probeFile' from inherited logon session $logonLuid."
}
$roundTrip = ($childReadRaw -join [Environment]::NewLine) | ConvertFrom-Json

$postPersistentDrives = @()
if (Test-Path -LiteralPath 'HKCU:\Network') {
    $postPersistentDrives = @(Get-ChildItem -LiteralPath 'HKCU:\Network' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty PSChildName)
}

[PSCustomObject]@{
    ProbeMode                   = 'FullAzureFilesSmbOAuthProbe'
    ComputerName                = $env:COMPUTERNAME
    BatchTaskId                 = $env:AZ_BATCH_TASK_ID
    Identity                    = $identityName
    IsElevated                  = $isElevated
    LogonSessionLuid            = $logonLuid
    ChildProcessInheritedLuid   = [string]$childJson
    HadTicketBeforeConnect      = $hadTicketBeforeConnect
    UncAccessibleBeforeConnect  = $uncAccessibleBeforeConnect
    TicketAcquireMilliseconds   = $connection.ElapsedMilliseconds
    HasTicketAfterConnect       = $hasTicketAfterConnect
    UncProbeFile                = $probeFile
    ChildProcessUncReadVerified = ($roundTrip.logonSessionLuid -eq $logonLuid)
    PersistentHkcuNetworkDrives = $postPersistentDrives
}
