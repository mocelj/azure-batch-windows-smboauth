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

@description('Optional Batch subnet. Allow IMDS (80), Blob and Files (443), Files (445), and a route to the Batch node-management endpoint (443).')
param subnetId string = ''

@description('When subnetId is provided, set true to provision the pool without public IP addresses (Simplified Compute Node Communication).')
param disablePublicIpAddresses bool = false

@description('Resource tags applied to the Batch account.')
param tags object = {}

var bootstrapFiles = loadJsonContent('../../scripts/bootstrap-files.json')

resource batchAccount 'Microsoft.Batch/batchAccounts@2024-07-01' = {
  name: batchAccountName
  location: location
  tags: tags
  properties: {
    poolAllocationMode: 'BatchService'
    publicNetworkAccess: 'Enabled'
    allowedAuthenticationModes: [
      'AAD'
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
    targetNodeCommunicationMode: 'Simplified'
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
      // Batch downloads every required file before running the probe. Do not copy code into the writable shared directory.
      commandLine: 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File azfilessmbmi\\Test-BatchLogonSessionProbe.ps1 -LuidOnly'
      userIdentity: {
        autoUser: {
          scope: 'Task'
          elevationLevel: 'NonAdmin'
        }
      }
      maxTaskRetryCount: 2
      waitForSuccess: true
      resourceFiles: [for file in bootstrapFiles: {
        httpUrl: '${bootstrapContainerUrl}/${bootstrapBlobPrefix}/${file}'
        filePath: 'azfilessmbmi/${file}'
        identityReference: {
          resourceId: poolUamiResourceId
        }
      }]
    }
  }
}

@description('Name of the provisioned Azure Batch account.')
output batchAccountName string = batchAccount.name

@description('HTTPS account endpoint for Azure Batch data-plane operations (for example, <account>.<region>.batch.azure.com).')
output batchAccountEndpoint string = batchAccount.properties.accountEndpoint

@description('Name of the Windows Server Azure Batch pool.')
output poolName string = windowsPool.name
