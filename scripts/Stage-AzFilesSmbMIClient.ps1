<#
.SYNOPSIS
    Downloads AzFilesSmbMIClient from PowerShell Gallery, prepares the x64 P/Invoke layout, and uploads
    the bootstrap artifacts to a zero-shared-key Azure Blob staging container using Microsoft Entra ID.

.DESCRIPTION
    Azure Batch compute nodes should not depend on runtime PowerShell Gallery access during node boot,
    and PSGallery's flat `AzFilesSmbMIClient\1.3.0\bin\` layout triggers `DllNotFoundException` when
    `Microsoft.Azure.AzFilesSmbMI.dll` is loaded inside `powershell.exe` or a custom `.NET` worker.

    This script saves `AzFilesSmbMIClient` locally, stages both flat `AzFilesSmbMI.dll` (used by
    `AzFilesSmbMIClient.exe`) and `x64\AzFilesSmbMI.dll` (probed by `NativeLibraryLoader` in
    `Microsoft.Azure.AzFilesSmbMI.dll`), bundles `Connect-BatchSmbShare.ps1`, and uploads all five
    artifacts to `<BlobPrefix>/*` via `az storage blob upload --auth-mode login`.

.PARAMETER StagingStorageAccountName
    Name of the zero-shared-key Azure Blob storage account referenced by the Batch pool `startTask`.
    Not required when `-StageOnly` is specified.

.PARAMETER ContainerName
    Target Blob container name. Defaults to `batch-bootstrap`.

.PARAMETER BlobPrefix
    Virtual directory prefix inside the container. Defaults to `azfilessmbmi`.

.PARAMETER ModuleVersion
    Version of `AzFilesSmbMIClient` to save from PowerShell Gallery. Defaults to `1.3.0`.

.PARAMETER OutputDirectory
    Optional local directory where the staged layout is written. When omitted, a temporary directory
    is created and cleaned up automatically unless `-StageOnly` is set.

.PARAMETER StageOnly
    Prepares and validates the local staging directory without uploading to Azure Blob Storage.

.EXAMPLE
    ./scripts/Stage-AzFilesSmbMIClient.ps1 -StagingStorageAccountName 'batchsmbstg01234567'
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter()]
    [ValidatePattern('^([a-z0-9]{3,24})?$')]
    [string]$StagingStorageAccountName = '',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$ContainerName = 'batch-bootstrap',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$BlobPrefix = 'azfilessmbmi',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$ModuleVersion = '1.3.0',

    [Parameter()]
    [string]$OutputDirectory = '',

    [Parameter()]
    [switch]$StageOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $StageOnly.IsPresent -and [string]::IsNullOrWhiteSpace($StagingStorageAccountName)) {
    throw 'Specify -StagingStorageAccountName for Azure Blob upload, or pass -StageOnly to prepare the local artifact layout only.'
}

$connectHelperSource = Join-Path $PSScriptRoot 'Connect-BatchSmbShare.ps1'
if (-not (Test-Path -LiteralPath $connectHelperSource)) {
    throw "Required helper script not found at '$connectHelperSource'."
}

$cleanupTempRoot = $false
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('azfilessmbmi-stage-' + [guid]::NewGuid().ToString('N'))
    $cleanupTempRoot = (-not $StageOnly.IsPresent)
}
else {
    $tempRoot = $OutputDirectory
}

$moduleSaveDir = Join-Path $tempRoot 'psgallery'
$payloadDir = Join-Path $tempRoot 'payload'
$x64Dir = Join-Path $payloadDir 'x64'

try {
    New-Item -ItemType Directory -Path $moduleSaveDir -Force | Out-Null
    New-Item -ItemType Directory -Path $x64Dir -Force | Out-Null

    Write-Host "Saving AzFilesSmbMIClient $ModuleVersion from PowerShell Gallery..."
    Save-Module -Name 'AzFilesSmbMIClient' -RequiredVersion $ModuleVersion -Path $moduleSaveDir -Force

    $binDir = Join-Path $moduleSaveDir "AzFilesSmbMIClient\$ModuleVersion\bin"
    if (-not (Test-Path -LiteralPath $binDir)) {
        throw "Expected module bin directory not found at '$binDir'."
    }

    # Stage flat binaries for AzFilesSmbMIClient.exe + x64\AzFilesSmbMI.dll for in-process .NET/PowerShell callers
    Copy-Item -LiteralPath (Join-Path $binDir 'AzFilesSmbMIClient.exe') -Destination (Join-Path $payloadDir 'AzFilesSmbMIClient.exe') -Force
    Copy-Item -LiteralPath (Join-Path $binDir 'AzFilesSmbMI.dll') -Destination (Join-Path $payloadDir 'AzFilesSmbMI.dll') -Force
    Copy-Item -LiteralPath (Join-Path $binDir 'Microsoft.Azure.AzFilesSmbMI.dll') -Destination (Join-Path $payloadDir 'Microsoft.Azure.AzFilesSmbMI.dll') -Force
    Copy-Item -LiteralPath (Join-Path $binDir 'AzFilesSmbMI.dll') -Destination (Join-Path $x64Dir 'AzFilesSmbMI.dll') -Force
    Copy-Item -LiteralPath $connectHelperSource -Destination (Join-Path $payloadDir 'Connect-BatchSmbShare.ps1') -Force

    $relativeFiles = @(
        'AzFilesSmbMIClient.exe',
        'AzFilesSmbMI.dll',
        'Microsoft.Azure.AzFilesSmbMI.dll',
        'x64/AzFilesSmbMI.dll',
        'Connect-BatchSmbShare.ps1'
    )

    foreach ($rel in $relativeFiles) {
        $localPath = Join-Path $payloadDir ($rel -replace '/', '\')
        if (-not (Test-Path -LiteralPath $localPath)) {
            throw "Staged artifact verification failed for '$localPath'."
        }
    }

    $normalizedPrefix = $BlobPrefix.Trim('/')

    if ($StageOnly.IsPresent) {
        Write-Host "Local staging complete at '$payloadDir'."
        return [PSCustomObject]@{
            StageMode       = 'LocalOnly'
            PayloadPath     = $payloadDir
            ModuleVersion   = $ModuleVersion
            StagedArtifacts = $relativeFiles
        }
    }

    $uploadedBlobs = New-Object System.Collections.Generic.List[string]
    foreach ($rel in $relativeFiles) {
        $localPath = Join-Path $payloadDir ($rel -replace '/', '\')
        $blobName = '{0}/{1}' -f $normalizedPrefix, $rel

        if ($PSCmdlet.ShouldProcess("$StagingStorageAccountName/$ContainerName/$blobName", 'Upload staged blob via Microsoft Entra login')) {
            Write-Host "Uploading $blobName -> https://$StagingStorageAccountName.blob.core.windows.net/$ContainerName/$blobName"
            & az storage blob upload `
                --account-name $StagingStorageAccountName `
                --container-name $ContainerName `
                --name $blobName `
                --file $localPath `
                --auth-mode login `
                --overwrite true `
                --only-show-errors | Out-Null

            if ($LASTEXITCODE -ne 0) {
                throw "az storage blob upload failed for '$blobName'. Ensure you are signed in (`az login`) and hold 'Storage Blob Data Contributor' on '$StagingStorageAccountName'."
            }
            $uploadedBlobs.Add($blobName) | Out-Null
        }
    }

    [PSCustomObject]@{
        StageMode                = 'UploadedToBlob'
        StagingStorageAccount    = $StagingStorageAccountName
        ContainerName            = $ContainerName
        BlobPrefix               = $normalizedPrefix
        ModuleVersion            = $ModuleVersion
        UploadedBlobs            = $uploadedBlobs.ToArray()
    }
}
finally {
    if ($cleanupTempRoot -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
