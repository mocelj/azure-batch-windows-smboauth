@description('Azure region for the Azure Batch account.')
param location string

@description('Globally unique name for the Azure Batch account (3-24 lowercase letters and digits).')
@minLength(3)
@maxLength(24)
param batchAccountName string

@description('Name of the Windows Server 2022 Gen2 Azure Batch pool.')
param poolName string = 'win2022-smboauth'

@description('Azure VM size for Windows Batch compute nodes.')
param vmSize string = 'Standard_D4s_v5'

@description('Windows Server image SKU. Both 2022-datacenter-smalldisk-g2 and 2025-datacenter-smalldisk-g2 are non-domain-joined out of the box and support SMBOAuth.')
param windowsImageSku string = '2022-datacenter-smalldisk-g2'

@description('Initial number of dedicated compute nodes in the pool.')
@minValue(0)
param targetDedicatedNodes int = 1

@description('Maximum concurrent tasks scheduled per compute node. Each task runs in an isolated Windows logon session (LUID).')
@minValue(1)
@maxValue(256)
param taskSlotsPerNode int = 4

@description('ARM resource ID of the User-Assigned Managed Identity attached to the pool.')
param poolUamiResourceId string

@description('Full HTTPS URL of the staging Blob container hosting AzFilesSmbMIClient binaries.')
param bootstrapContainerUrl string

@description('Blob prefix inside the bootstrap container where Stage-AzFilesSmbMIClient.ps1 uploaded binaries.')
param bootstrapBlobPrefix string = 'azfilessmbmi'

@description('Optional VNet subnet resource ID for private Batch pools. Ensure outbound NSG rules allow TCP 80 to 169.254.169.254/32 (IMDS), TCP 443 to Azure Storage / Private Endpoints, and TCP 445 to the Azure Files endpoint / Private Endpoint.')
param subnetId string = ''

@description('When subnetId is provided, set true to provision the pool without public IP addresses (Simplified Compute Node Communication).')
param disablePublicIpAddresses bool = false

@description('Resource tags applied to the Batch account.')
param tags object = {}

// Stage AzFilesSmbMIClient binaries into %AZ_BATCH_NODE_SHARED_DIR%\azfilessmbmi\ once at node boot.
// IMPORTANT:
// 1. Do NOT configure mountConfiguration.azureFileShareConfiguration on the pool: on Windows Batch
//    nodes, native mounts invoke `cmdkey` + `net use` with a storage account key, which fails with
//    MountConfigurationError (Unusable node) when allowSharedKeyAccess: false is enforced.
// 2. Do NOT execute `AzFilesSmbMIClient.exe refresh` synchronously here: without `--expiry`, it waits
//    int.MaxValue seconds (~68 years) and hangs startTask (waitForSuccess: true) until timeout.
// 3. Do NOT rely on `AzFilesSmbMIClient.exe set` inside startTask to authenticate later tasks: Azure
//    Batch creates a fresh Windows logon session (LUID) per task execution, and LSA Kerberos ticket
//    caches are isolated per LUID. Instead, stage the binaries here and call Connect-BatchSmbShare.ps1
//    (or AzFilesSmbMI.SmbRefreshCredential in-process) at the start of each task/worker.
var startTaskPowerShell = join([
  '$ErrorActionPreference = "Stop"'
  '$src = Join-Path $env:AZ_BATCH_TASK_WORKING_DIR "${bootstrapBlobPrefix}"'
  '$dst = Join-Path $env:AZ_BATCH_NODE_SHARED_DIR "azfilessmbmi"'
  'New-Item -ItemType Directory -Path $dst -Force | Out-Null'
  'Copy-Item -Path (Join-Path $src "*") -Destination $dst -Recurse -Force'
  '$required = @("AzFilesSmbMIClient.exe", "AzFilesSmbMI.dll", "Microsoft.Azure.AzFilesSmbMI.dll", "x64\\AzFilesSmbMI.dll", "Connect-BatchSmbShare.ps1")'
  'foreach ($rel in $required) { $p = Join-Path $dst $rel; if (-not (Test-Path -LiteralPath $p)) { throw "Missing staged SMBOAuth artifact: $p" } }'
  'Write-Host "Staged AzFilesSmbMIClient artifacts to $dst"'
], '; ')

resource batchAccount 'Microsoft.Batch/batchAccounts@2024-07-01' = {
  name: batchAccountName
  location: location
  tags: tags
  properties: {
    poolAllocationMode: 'BatchService'
    publicNetworkAccess: 'Enabled'
    // Disable legacy Batch account shared-key authentication; allow only Microsoft Entra ID
    // and per-task authentication tokens.
    allowedAuthenticationModes: [
      'AAD'
      'TaskAuthenticationToken'
    ]
  }
}

resource windowsPool 'Microsoft.Batch/batchAccounts/pools@2024-07-01' = {
  parent: batchAccount
  name: poolName
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${poolUamiResourceId}': {}
    }
  }
  properties: {
    vmSize: vmSize
    taskSlotsPerNode: taskSlotsPerNode
    targetNodeCommunicationMode: disablePublicIpAddresses ? 'Simplified' : 'Default'
    scaleSettings: {
      fixedScale: {
        targetDedicatedNodes: targetDedicatedNodes
        targetLowPriorityNodes: 0
        resizeTimeout: 'PT15M'
      }
    }
    deploymentConfiguration: {
      virtualMachineConfiguration: {
        imageReference: {
          publisher: 'microsoftwindowsserver'
          offer: 'windowsserver'
          sku: windowsImageSku
          version: 'latest'
        }
        nodeAgentSkuId: 'batch.node.windows amd64'
      }
    }
    networkConfiguration: !empty(subnetId) ? {
      subnetId: subnetId
      publicIPAddressConfiguration: disablePublicIpAddresses ? {
        provision: 'NoPublicIPAddresses'
      } : null
    } : null
    startTask: {
      commandLine: 'cmd.exe /c powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "${startTaskPowerShell}"'
      userIdentity: {
        autoUser: {
          scope: 'Pool'
          elevationLevel: 'NonAdmin'
        }
      }
      maxTaskRetryCount: 2
      waitForSuccess: true
      resourceFiles: [
        {
          storageContainerUrl: bootstrapContainerUrl
          blobPrefix: '${bootstrapBlobPrefix}/'
          identityReference: {
            resourceId: poolUamiResourceId
          }
        }
      ]
    }
  }
}

@description('Name of the provisioned Azure Batch account.')
output batchAccountName string = batchAccount.name

@description('HTTPS account endpoint for Azure Batch data-plane operations (for example, <account>.<region>.batch.azure.com).')
output batchAccountEndpoint string = batchAccount.properties.accountEndpoint

@description('Name of the Windows Server Azure Batch pool.')
output poolName string = windowsPool.name
