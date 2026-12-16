Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$share = & "$PSScriptRoot\Connect-BatchSmbShare.ps1" -StorageAccountName $env:SMB_STORAGE_ACCOUNT `
    -ShareName $env:SMB_SHARE_NAME -ClientId $env:UAMI_CLIENT_ID -ClientDir $PSScriptRoot
$runDir = Join-Path $share.UncPath "demo\$env:AZ_BATCH_JOB_ID"
$inputData = Get-Content -Raw -LiteralPath (Join-Path $runDir 'input.json') | ConvertFrom-Json
if ($inputData.jobId -ne $env:AZ_BATCH_JOB_ID) { throw 'Input belongs to a different job.' }

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
$result = [ordered]@{
    jobId = $inputData.jobId
    taskId = $env:AZ_BATCH_TASK_ID
    nodeId = $env:AZ_BATCH_NODE_ID
    userSid = $identity.User.Value
    isElevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    logonLuid = & "$PSScriptRoot\Test-BatchLogonSessionProbe.ps1" -LuidOnly
    computedSum = ($inputData.workItems | Measure-Object -Sum).Sum
    ticketAcquireMs = $share.ElapsedMilliseconds
    reportedLifetimeSeconds = $share.ReportedLifetimeSeconds
}
$result | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $runDir "output-$env:AZ_BATCH_TASK_ID.json") -Encoding UTF8
