<#
.SYNOPSIS
    Acquires an Azure Files Managed Identity Kerberos ticket (SMBOAuth) for the current Windows logon session (LUID).

.DESCRIPTION
    Designed for non-domain-joined Windows Azure Batch compute nodes operating in environments where
    Azure Storage shared keys are disabled (`allowSharedKeyAccess: false`).

    Because the Azure Batch Windows Node Agent creates a fresh Windows logon session (LUID) for every
    task execution, LSA Kerberos ticket caches do not carry over from `startTask` to subsequent tasks.
    Call this helper at the beginning of each short Batch task (one-shot `set`) or
    pass `-RefreshInProcess` inside a host that may outlive its ticket to start a background
    Win32 threadpool refresh timer without blocking execution.

    `AzFilesSmbMI.dll` connects to LSA via `LsaConnectUntrusted`, so this script works identically
    under both `Pool / NonAdmin` and `Pool / Admin` Azure Batch auto-user tasks.

.PARAMETER StorageAccountName
    Name of the Azure Files storage account (with `isSmbOAuthEnabled: true`).

.PARAMETER ShareName
    Name of the SMB file share on the storage account. Defaults to `hpcshare`.

.PARAMETER ClientId
    Application (client) ID of the User-Assigned Managed Identity attached to the Batch pool.
    Leave empty when using a System-Assigned Managed Identity.

.PARAMETER EndpointSuffix
    Azure Files DNS suffix. Defaults to `file.core.windows.net` (override for sovereign clouds).

.PARAMETER ClientDir
    Directory containing staged `AzFilesSmbMIClient` binaries (`AzFilesSmbMIClient.exe`,
    `AzFilesSmbMI.dll`, `Microsoft.Azure.AzFilesSmbMI.dll`, and `x64\AzFilesSmbMI.dll`).
    Defaults to `%AZ_BATCH_NODE_STARTUP_DIR%\wd\azfilessmbmi` when running on an Azure Batch node,
    or `$PSScriptRoot` otherwise.

.PARAMETER RefreshInProcess
    Loads `Microsoft.Azure.AzFilesSmbMI.dll` into the current PowerShell process and calls
    `[Microsoft.Azure.Files.AzFilesSmbMI]::SmbRefreshCredential(...)` directly without calling
    `SmbWaitForRefreshFailure`. Use this for PowerShell worker hosts that stay alive longer than
    the issued Kerberos service ticket lifetime.

.PARAMETER DriveLetter
    Optional drive letter (for example `S` or `S:`) for legacy Windows executables that cannot
    consume UNC paths. Always maps with `net use /persistent:no` to avoid polluting `HKCU\Network`
    across concurrent `taskSlotsPerNode` executions.

.PARAMETER SkipUncProbe
    Skips the post-authentication `Test-Path` check against `\\<account>.<suffix>\<share>`.

.EXAMPLE
    $share = & "$env:AZ_BATCH_NODE_STARTUP_DIR\wd\azfilessmbmi\Connect-BatchSmbShare.ps1" `
        -StorageAccountName 'batchsmbfil01234567' `
        -ShareName 'hpcshare' `
        -ClientId '00000000-0000-0000-0000-000000000000'
    Get-ChildItem -LiteralPath $share.UncPath
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[a-z0-9]{3,24}$')]
    [string]$StorageAccountName,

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
    [switch]$RefreshInProcess,

    [Parameter()]
    [ValidatePattern('^([A-Za-z]:?)?$')]
    [string]$DriveLetter = '',

    [Parameter()]
    [switch]$SkipUncProbe
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($ClientDir)) {
    if (-not [string]::IsNullOrWhiteSpace($env:AZ_BATCH_NODE_STARTUP_DIR)) {
        $ClientDir = Join-Path $env:AZ_BATCH_NODE_STARTUP_DIR 'wd\azfilessmbmi'
    }
    else {
        $ClientDir = $PSScriptRoot
    }
}

$fqdn = '{0}.{1}' -f $StorageAccountName, $EndpointSuffix.TrimStart('.')
$fileEndpointUri = 'https://{0}/' -f $fqdn
$uncPath = '\\{0}\{1}' -f $fqdn, $ShareName

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$mode = if ($RefreshInProcess.IsPresent) { 'InProcessRefresh' } else { 'OneShotSet' }
$reportedLifetimeSeconds = $null

if ($RefreshInProcess.IsPresent) {
    $managedDllPath = Join-Path $ClientDir 'Microsoft.Azure.AzFilesSmbMI.dll'
    if (-not (Test-Path -LiteralPath $managedDllPath)) {
        throw "Managed wrapper not found at '$managedDllPath'. Run Stage-AzFilesSmbMIClient.ps1 and verify Batch startTask staging."
    }

    $procArch = $env:PROCESSOR_ARCHITECTURE
    if ('System.Runtime.InteropServices.RuntimeInformation' -as [type]) {
        $procArch = [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()
    }
    $archFolder = switch -Regex ($procArch) {
        '^(Arm64|ARM64)$' { 'arm64'; break }
        '^(X86|x86)$'     { 'x86'; break }
        default           { 'x64' }
    }
    $archNativeDllPath = Join-Path (Join-Path $ClientDir $archFolder) 'AzFilesSmbMI.dll'
    $ridNativeDllPath = Join-Path $ClientDir ("runtimes\win-{0}\native\AzFilesSmbMI.dll" -f $archFolder)

    if ((-not (Test-Path -LiteralPath $archNativeDllPath)) -and (-not (Test-Path -LiteralPath $ridNativeDllPath))) {
        throw (
            "Architecture-specific native library not found at '$archNativeDllPath' or '$ridNativeDllPath'. " +
            "Microsoft.Azure.AzFilesSmbMI.dll uses [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)] " +
            "and NativeLibraryLoader probes '<dir>\$archFolder\AzFilesSmbMI.dll', not flat '<dir>\AzFilesSmbMI.dll'."
        )
    }

    if (-not ('Microsoft.Azure.Files.AzFilesSmbMI' -as [type])) {
        Add-Type -LiteralPath $managedDllPath
    }

    # SmbRefreshCredential blocks only until the initial Kerberos ticket is inserted, then
    # leaves a native Win32 threadpool timer (CreateThreadpoolTimer) renewing the ticket before expiry.
    # Do NOT call SmbWaitForRefreshFailure(uri, int.MaxValue), which blocks for ~68 years.
    $hr = [Microsoft.Azure.Files.AzFilesSmbMI]::SmbRefreshCredential($fileEndpointUri, $ClientId)
    if ($hr -lt 0) {
        $hexHr = '0x{0:X8}' -f $hr
        throw "AzFilesSmbMI.SmbRefreshCredential failed for '$fileEndpointUri' with HRESULT $hexHr ($hr)."
    }
}
else {
    $exePath = Join-Path $ClientDir 'AzFilesSmbMIClient.exe'
    if (-not (Test-Path -LiteralPath $exePath)) {
        throw "AzFilesSmbMIClient.exe not found at '$exePath'. Run Stage-AzFilesSmbMIClient.ps1 and verify Batch startTask staging."
    }

    # Always use `set` (never synchronous `refresh` without --expiry) for Batch tasks so the CLI
    # inserts the Kerberos ticket into this logon session (LUID) and exits.
    $cliArgs = @('set', '--uri', $fileEndpointUri)
    if (-not [string]::IsNullOrWhiteSpace($ClientId)) {
        $cliArgs += @('--clientId', $ClientId)
    }

    $cliOutput = & $exePath @cliArgs 2>&1
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        $hexHr = '0x{0:X8}' -f $exitCode
        $joinedOutput = ($cliOutput | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
        throw "AzFilesSmbMIClient.exe set failed for '$fileEndpointUri' with exit code $exitCode ($hexHr). Output:`n$joinedOutput"
    }
    if (($cliOutput -join "`n") -match 'valid for (\d+) seconds') {
        $reportedLifetimeSeconds = [long]$Matches[1]
    }
}

$stopwatch.Stop()

$normalizedDrive = $null
if (-not [string]::IsNullOrWhiteSpace($DriveLetter)) {
    $normalizedDrive = ('{0}:' -f $DriveLetter.TrimEnd(':').ToUpperInvariant())

    # An unused letter is normal in a fresh Batch logon session.
    if (Get-SmbMapping -ErrorAction Stop | Where-Object { $_.LocalPath -eq $normalizedDrive }) {
        Remove-SmbMapping -LocalPath $normalizedDrive -UpdateProfile -Force -ErrorAction Stop
    }

    $netUseOutput = & net.exe use $normalizedDrive $uncPath /persistent:no 2>&1
    if ($LASTEXITCODE -ne 0) {
        $joinedNetUse = ($netUseOutput | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
        throw "Failed to map '$normalizedDrive' to '$uncPath' with /persistent:no:`n$joinedNetUse"
    }
}

if (-not $SkipUncProbe.IsPresent) {
    if (-not (Test-Path -LiteralPath $uncPath)) {
        throw (
            "Kerberos ticket was inserted into the current logon session, but UNC path '$uncPath' is not reachable. " +
            "Verify: (1) outbound TCP 445 to '$fqdn', (2) share '$ShareName' exists, and (3) the managed identity holds " +
            "'Storage File Data SMB MI Admin' on storage account '$StorageAccountName'."
        )
    }
}

[PSCustomObject]@{
    StorageAccountName  = $StorageAccountName
    ShareName           = $ShareName
    FileEndpointUri     = $fileEndpointUri
    UncPath             = $uncPath
    DriveRoot           = if ($normalizedDrive) { "$normalizedDrive\" } else { $null }
    Mode                = $mode
    ElapsedMilliseconds = $stopwatch.ElapsedMilliseconds
    ReportedLifetimeSeconds = $reportedLifetimeSeconds
    ProcessId           = $PID
}
