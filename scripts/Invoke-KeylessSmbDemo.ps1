<#
.SYNOPSIS
    End-to-end keyless demo: uploads input data over Entra FileREST (`--backup-intent`), executes
    two pool-scoped NonAdmin tasks over Managed Identity SMB, and verifies their output.

.DESCRIPTION
    Demonstrates the complete zero-shared-key workflow across client/orchestrator and compute planes:
      1. Client -> Azure Files (HTTPS 443 FileREST): `az storage directory create` + `az storage file upload`
         authenticated via `--auth-mode login --backup-intent`.
      2. Client -> Azure Batch (HTTPS 443 Entra ID): `az batch account login` (without `--shared-key-auth`),
         targeting a disposable one-node pool. Optionally add an elevated comparison task.
      3. Each task acquires its ticket, reads input.json via UNC, and writes its sum and token diagnostics.
      4. Download the outputs via FileREST and verify the same node and user SID but distinct LUIDs.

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
    Maximum time to wait for submitted tasks to complete. Defaults to 300.

.PARAMETER IncludeAdminComparison
    Also run an elevated task. Use only in a dedicated pool of mutually trusted workloads.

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
    [ValidatePattern('^[a-zA-Z0-9_-]{1,64}$')]
    [string]$JobId = ('keyless-smb-demo-' + (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')),

    [Parameter()]
    [string]$LocalOutputDirectory = '',

    [Parameter()]
    [ValidateRange(30, 3600)]
    [int]$TimeoutSeconds = 300,

    [switch]$IncludeAdminComparison
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($LocalOutputDirectory)) {
    $LocalOutputDirectory = Join-Path ([System.IO.Path]::GetTempPath()) $JobId
}
New-Item -ItemType Directory -Path $LocalOutputDirectory -Force | Out-Null
$LocalOutputDirectory = (Get-Item -LiteralPath $LocalOutputDirectory).FullName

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
        throw "Failed to create directory '$dirSegment' on '$FileStorageAccountName/$ShareName'. Check the client's FileREST role on this share."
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

$nodesJson = & az batch node list --pool-id $PoolName --query '[].{id:id,state:state,schedulingState:schedulingState,usedSlots:runningTaskSlotsCount}' -o json --only-show-errors
if ($LASTEXITCODE -ne 0) { throw "Cannot list nodes in pool '$PoolName'." }
$nodes = @($nodesJson | ConvertFrom-Json | ForEach-Object { $_ } | Where-Object { $_ })
if ($nodes.Count -ne 1 -or $nodes[0].state -notin 'idle','running' -or $nodes[0].schedulingState -ne 'enabled' -or [string]::IsNullOrWhiteSpace($nodes[0].id)) {
    throw "This same-node demonstration requires exactly one scheduling-enabled idle or running node in '$PoolName'. Check the pool size, node state, and start task."
}
if ($nodes[0].state -eq 'running') {
    $capacityJson = & az batch pool show --pool-id $PoolName --query taskSlotsPerNode -o json --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Cannot read task slot capacity for pool '$PoolName'." }
    $capacity = $capacityJson | ConvertFrom-Json
    $used = $nodes[0].usedSlots
    if ($null -eq $capacity -or $capacity -lt 1 -or $null -eq $used -or $used -lt 0) {
        throw "Cannot determine available task slots on node '$($nodes[0].id)' in '$PoolName'."
    }
    if ($used -ge $capacity) {
        throw "Node '$($nodes[0].id)' has no free task slot ($used of $capacity in use). Wait for capacity before retrying."
    }
}
Write-Host "[3/5] Submitting tasks to job '$JobId' on node '$($nodes[0].id)'..."
& az batch job create `
    --id $JobId `
    --pool-id $PoolName `
    --only-show-errors | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Failed to create Batch job '$JobId' on pool '$PoolName'."
}

$taskIds = @('nonadmin-1', 'nonadmin-2')
if ($IncludeAdminComparison) { $taskIds += 'admin' }

foreach ($taskId in $taskIds) {
    $taskJsonPath = Join-Path $LocalOutputDirectory "$taskId.spec.json"
    $taskDef = [ordered]@{
        id           = $taskId
        commandLine  = 'cmd.exe /d /c powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%AZ_BATCH_NODE_STARTUP_DIR%\wd\azfilessmbmi\Invoke-KeylessSmbTask.ps1"'
        environmentSettings = @(
            @{ name = 'SMB_STORAGE_ACCOUNT'; value = $FileStorageAccountName }
            @{ name = 'SMB_SHARE_NAME'; value = $ShareName }
            @{ name = 'UAMI_CLIENT_ID'; value = $UamiClientId }
        )
        userIdentity = @{
            autoUser = @{
                scope          = 'pool'
                elevationLevel = if ($taskId -eq 'admin') { 'admin' } else { 'nonadmin' }
            }
        }
    }
    [IO.File]::WriteAllText($taskJsonPath, ($taskDef | ConvertTo-Json -Depth 6))

    & az batch task create `
        --job-id $JobId `
        --json-file $taskJsonPath `
        --only-show-errors | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to submit Batch task '$taskId'."
    }
}

Write-Host "[4/5] Waiting up to $TimeoutSeconds seconds for tasks to complete..."
$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
$pending = New-Object System.Collections.Generic.HashSet[string]
foreach ($taskId in $taskIds) { [void]$pending.Add($taskId) }

while ($pending.Count -gt 0) {
    if ((Get-Date) -gt $deadline) {
        throw "Timed out waiting for Batch tasks ($($pending -join ', ')) in job '$JobId'."
    }

    Start-Sleep -Seconds 5
    foreach ($taskId in @($pending)) {
        $taskStateRaw = & az batch task show --job-id $JobId --task-id $taskId --query '{state:state, exitCode:executionInfo.exitCode, failure:executionInfo.failureInfo.message}' -o json --only-show-errors
        if ($LASTEXITCODE -ne 0) {
            throw "Cannot read status of '$taskId' in job '$JobId'."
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
foreach ($taskId in $taskIds) {
    $outputFile = "output-$taskId.json"
    $localOutPath = Join-Path $LocalOutputDirectory $outputFile
    & az storage file download `
        --account-name $FileStorageAccountName `
        --share-name $ShareName `
        --path "$remoteRunDir/$outputFile" `
        --dest $localOutPath `
        --auth-mode login `
        --backup-intent `
        --only-show-errors | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to download '$outputFile' from '$FileStorageAccountName/$ShareName'."
    }

    $parsed = Get-Content -LiteralPath $localOutPath -Raw | ConvertFrom-Json
    if ($parsed.jobId -ne $JobId -or $parsed.taskId -ne $taskId -or $parsed.nodeId -ne $nodes[0].id -or
        $parsed.computedSum -ne 1010 -or $parsed.isElevated -isnot [bool] -or $parsed.isElevated -ne ($taskId -eq 'admin') -or
        $parsed.userSid -notmatch '^S-1-' -or $parsed.logonLuid -notmatch '^0x[0-9a-f]{16}$') {
        throw "Unexpected identity, node, or SMB round-trip result in '$outputFile'. Inspect '$localOutPath'."
    }
    $results.Add($parsed) | Out-Null
}

if ($results[0].userSid -ne $results[1].userSid -or $results[0].logonLuid -eq $results[1].logonLuid) {
    throw 'The two NonAdmin tasks did not report the same user SID with distinct Windows logon sessions.'
}
$results
