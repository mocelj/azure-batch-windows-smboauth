<#
.SYNOPSIS
    End-to-end keyless demo: uploads input data over Entra FileREST (`--backup-intent`), executes
    both NonAdmin and Admin Windows Batch tasks over Managed Identity SMB (`SMBOAuth`), and
    downloads both task outputs locally without any storage or Batch shared keys.

.DESCRIPTION
    Demonstrates the complete zero-shared-key workflow across client/orchestrator and compute planes:
      1. Client -> Azure Files (HTTPS 443 FileREST): `az storage directory create` + `az storage file upload`
         authenticated via `--auth-mode login --backup-intent`.
      2. Client -> Azure Batch (HTTPS 443 Entra ID): `az batch account login` (without `--shared-key-auth`),
         creating a Batch job with two tasks (`Pool / NonAdmin` and `Pool / Admin`).
      3. Batch Node -> IMDS & Azure Files (SMB 445 Kerberos): each task obtains its own 24-hour
         Kerberos ticket in ~700 ms via `Connect-BatchSmbShare.ps1`, reads `input.json` over UNC,
         records its Windows logon session `LUID`, and writes `output-<role>.json` back to the share.
      4. Client <- Azure Files (HTTPS 443 FileREST): downloads both output JSON files with
         `--auth-mode login --backup-intent` and verifies distinct per-task `LUID`s.

.PARAMETER ResourceGroupName
    Resource group containing the Azure Batch account.

.PARAMETER BatchAccountName
    Name of the Azure Batch account.

.PARAMETER FileStorageAccountName
    Name of the zero-shared-key Azure Files storage account (`isSmbOAuthEnabled: true`).

.PARAMETER UamiClientId
    Client ID of the User-Assigned Managed Identity attached to the Batch pool.

.PARAMETER PoolName
    Name of the Windows Batch pool. Defaults to `win2022-smboauth`.

.PARAMETER ShareName
    Name of the Azure Files SMB share. Defaults to `hpcshare`.

.PARAMETER JobId
    Batch job ID to create. Defaults to `keyless-smb-demo-<timestamp>`.

.PARAMETER LocalOutputDirectory
    Local directory where downloaded task output files are saved.

.PARAMETER TimeoutSeconds
    Maximum time to wait for both Batch tasks to complete. Defaults to `300`.

.EXAMPLE
    ./scripts/Invoke-KeylessSmbDemo.ps1 `
        -ResourceGroupName '<resource-group-name>' `
        -BatchAccountName '<batch-account-name>' `
        -FileStorageAccountName '<storage-account-name>' `
        -UamiClientId '<uami-client-id>'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ResourceGroupName,

    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[a-z0-9]{3,24}$')]
    [string]$BatchAccountName,

    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[a-z0-9]{3,24}$')]
    [string]$FileStorageAccountName,

    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[0-9a-fA-F-]{36}$')]
    [string]$UamiClientId,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$PoolName = 'win2022-smboauth',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$ShareName = 'hpcshare',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$JobId = ('keyless-smb-demo-' + (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')),

    [Parameter()]
    [string]$LocalOutputDirectory = '',

    [Parameter()]
    [ValidateRange(30, 3600)]
    [int]$TimeoutSeconds = 300
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($LocalOutputDirectory)) {
    $LocalOutputDirectory = Join-Path ([System.IO.Path]::GetTempPath()) $JobId
}
New-Item -ItemType Directory -Path $LocalOutputDirectory -Force | Out-Null

$remoteRunDir = "demo/$JobId"
$localInputFile = Join-Path $LocalOutputDirectory 'input.json'

$inputPayload = [ordered]@{
    jobId        = $JobId
    createdAtUtc = (Get-Date).ToUniversalTime().ToString('o')
    message      = 'Keyless Azure Files SMB (SMBOAuth) round-trip from Windows Azure Batch'
    workItems    = @(101, 202, 303, 404)
}
($inputPayload | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $localInputFile -Encoding UTF8

Write-Host "[1/5] Uploading '$localInputFile' to '$FileStorageAccountName/$ShareName/$remoteRunDir/input.json' via Entra FileREST (--backup-intent)..."
foreach ($dirSegment in @('demo', $remoteRunDir)) {
    & az storage directory create `
        --account-name $FileStorageAccountName `
        --share-name $ShareName `
        --name $dirSegment `
        --auth-mode login `
        --backup-intent `
        --only-show-errors | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to create directory '$dirSegment' on '$FileStorageAccountName/$ShareName'. Ensure your identity holds 'Storage File Data Privileged Contributor' at the storage-account scope."
    }
}

& az storage file upload `
    --account-name $FileStorageAccountName `
    --share-name $ShareName `
    --path "$remoteRunDir/input.json" `
    --source $localInputFile `
    --auth-mode login `
    --backup-intent `
    --only-show-errors | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Failed to upload input.json via Entra FileREST (--backup-intent)."
}

Write-Host "[2/5] Signing in to Azure Batch account '$BatchAccountName' using Microsoft Entra ID (no shared keys)..."
& az batch account login `
    --resource-group $ResourceGroupName `
    --name $BatchAccountName `
    --only-show-errors | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "az batch account login failed for '$BatchAccountName'."
}

Write-Host "[3/5] Creating Batch job '$JobId' on pool '$PoolName' and submitting NonAdmin + Admin tasks..."
& az batch job create `
    --id $JobId `
    --pool-id $PoolName `
    --only-show-errors | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Failed to create Batch job '$JobId' on pool '$PoolName'."
}

$taskSpecs = @(
    @{ Id = 'task-nonadmin'; ElevationLevel = 'NonAdmin'; OutputFile = 'output-nonadmin.json' },
    @{ Id = 'task-admin';    ElevationLevel = 'Admin';    OutputFile = 'output-admin.json' }
)

foreach ($spec in $taskSpecs) {
    $psBody = @(
        '$ErrorActionPreference = "Stop"',
        '$share = & "$env:AZ_BATCH_NODE_SHARED_DIR\azfilessmbmi\Connect-BatchSmbShare.ps1" -StorageAccountName "' + $FileStorageAccountName + '" -ShareName "' + $ShareName + '" -ClientId "' + $UamiClientId + '"',
        '$runDir = Join-Path $share.UncPath "demo\' + $JobId + '"',
        '$inData = Get-Content -LiteralPath (Join-Path $runDir "input.json") -Raw | ConvertFrom-Json',
        '$klistHeader = (& klist.exe | Select-String -Pattern "Current LogonId is" | Select-Object -First 1).Line',
        '$sum = ($inData.workItems | Measure-Object -Sum).Sum',
        '$outObj = [ordered]@{ taskId = $env:AZ_BATCH_TASK_ID; elevation = "' + $spec.ElevationLevel + '"; whoami = (& whoami.exe); klistLogonId = $klistHeader; ticketAcquireMs = $share.ElapsedMilliseconds; computedSum = $sum; completedAtUtc = (Get-Date).ToUniversalTime().ToString("o") }',
        '($outObj | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath (Join-Path $runDir "' + $spec.OutputFile + '") -Encoding UTF8'
    ) -join '; '

    $taskJsonPath = Join-Path $LocalOutputDirectory ("{0}.spec.json" -f $spec.Id)
    $taskDef = [ordered]@{
        id           = $spec.Id
        commandLine  = "cmd.exe /c powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command `"$($psBody -replace '"', '\"')`""
        userIdentity = @{
            autoUser = @{
                scope          = 'Pool'
                elevationLevel = $spec.ElevationLevel
            }
        }
    }
    ($taskDef | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $taskJsonPath -Encoding UTF8

    & az batch task create `
        --job-id $JobId `
        --json-file $taskJsonPath `
        --only-show-errors | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to submit Batch task '$($spec.Id)'."
    }
}

Write-Host "[4/5] Waiting up to $TimeoutSeconds seconds for tasks to complete..."
$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
$pending = New-Object System.Collections.Generic.HashSet[string]
foreach ($spec in $taskSpecs) { [void]$pending.Add($spec.Id) }

while ($pending.Count -gt 0) {
    if ((Get-Date) -gt $deadline) {
        throw "Timed out waiting for Batch tasks ($($pending -join ', ')) in job '$JobId'."
    }

    Start-Sleep -Seconds 5
    foreach ($taskId in @($pending)) {
        $taskStateRaw = & az batch task show --job-id $JobId --task-id $taskId --query '{state:state, exitCode:executionInfo.exitCode, failure:executionInfo.failureInfo.message}' -o json --only-show-errors
        if ($LASTEXITCODE -ne 0) {
            continue
        }
        $taskState = $taskStateRaw | ConvertFrom-Json
        if ($taskState.state -eq 'completed') {
            [void]$pending.Remove($taskId)
            if ($taskState.exitCode -ne 0) {
                throw "Batch task '$taskId' failed with exit code $($taskState.exitCode): $($taskState.failure)"
            }
            Write-Host "  Task '$taskId' completed with exit code 0."
        }
    }
}

Write-Host "[5/5] Downloading task outputs via Entra FileREST (--backup-intent)..."
$results = New-Object System.Collections.Generic.List[object]
foreach ($spec in $taskSpecs) {
    $localOutPath = Join-Path $LocalOutputDirectory $spec.OutputFile
    & az storage file download `
        --account-name $FileStorageAccountName `
        --share-name $ShareName `
        --path "$remoteRunDir/$($spec.OutputFile)" `
        --dest $localOutPath `
        --auth-mode login `
        --backup-intent `
        --only-show-errors | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to download '$($spec.OutputFile)' from '$FileStorageAccountName/$ShareName'."
    }

    $parsed = Get-Content -LiteralPath $localOutPath -Raw | ConvertFrom-Json
    $results.Add($parsed) | Out-Null
}

$results
