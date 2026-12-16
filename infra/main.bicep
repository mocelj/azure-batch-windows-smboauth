targetScope = 'resourceGroup'

@description('Azure region for all resources.')
param location string = resourceGroup().location

@description('Short workload prefix (lowercase letters and digits, 3-10 chars) used to derive default resource names.')
@minLength(3)
@maxLength(10)
param namePrefix string = 'batchsmb'

@description('Unique suffix override. Defaults to a deterministic 8-character hash of the resource group ID.')
param uniqueSuffix string = substring(uniqueString(resourceGroup().id), 0, 8)

@description('Name of the User-Assigned Managed Identity attached to the Windows Batch pool.')
param uamiName string = 'id-${namePrefix}-${uniqueSuffix}'

@description('Globally unique name for the Blob staging storage account (allowSharedKeyAccess: false).')
@minLength(3)
@maxLength(24)
param stagingStorageAccountName string = take('${namePrefix}stg${uniqueSuffix}', 24)

@description('Blob container name hosting staged AzFilesSmbMIClient binaries.')
param bootstrapContainerName string = 'batch-bootstrap'

@description('Blob prefix inside bootstrapContainerName for staged AzFilesSmbMIClient artifacts.')
param bootstrapBlobPrefix string = 'azfilessmbmi'

@description('Globally unique name for the Azure Files storage account (allowSharedKeyAccess: false, SMBOAuth enabled).')
@minLength(3)
@maxLength(24)
param fileStorageAccountName string = take('${namePrefix}fil${uniqueSuffix}', 24)

@description('SKU for the Azure Files storage account. Use Premium_LRS or Premium_ZRS for latency-sensitive HPC shares.')
@allowed([
  'Standard_LRS'
  'Standard_ZRS'
  'Standard_GRS'
  'Premium_LRS'
  'Premium_ZRS'
])
param fileStorageSkuName string = 'Standard_LRS'

@description('Name of the Azure Files SMB share.')
param fileShareName string = 'hpcshare'

@description('Quota in GiB for the Azure Files SMB share.')
@minValue(1)
@maxValue(102400)
param fileShareQuotaGiB int = 100

@description('Globally unique name for the Azure Batch account.')
@minLength(3)
@maxLength(24)
param batchAccountName string = take('${namePrefix}bat${uniqueSuffix}', 24)

@description('Name of the Windows Server 2022 Gen2 Batch pool.')
param poolName string = 'win2022-smboauth'

@description('VM size for Windows Batch compute nodes.')
param vmSize string = 'Standard_D4s_v5'

@description('Windows Server image SKU (2022-datacenter-smalldisk-g2 or 2025-datacenter-smalldisk-g2).')
param windowsImageSku string = '2022-datacenter-smalldisk-g2'

@description('Initial dedicated compute node count. Set to 0 when deploying infrastructure before running Stage-AzFilesSmbMIClient.ps1, then resize to >= 1.')
@minValue(0)
param targetDedicatedNodes int = 0

@description('Concurrent task slots per Windows compute node.')
@minValue(1)
@maxValue(256)
param taskSlotsPerNode int = 4

@description('Optional Microsoft Entra object ID of a client/orchestrator principal granted Storage File Data Privileged Contributor at the storage-account scope for FileREST --backup-intent uploads and downloads.')
param clientPrincipalId string = ''

@description('Principal type for clientPrincipalId.')
@allowed([
  'User'
  'ServicePrincipal'
  'Group'
])
param clientPrincipalType string = 'User'

@description('Public network access on storage accounts. When set to Disabled, deploy Private Endpoints + Private DNS zones (privatelink.file.core.windows.net and privatelink.blob.core.windows.net) in your VNet.')
@allowed([
  'Enabled'
  'Disabled'
])
param storagePublicNetworkAccess string = 'Enabled'

@description('Optional VNet subnet resource ID for the Batch pool. Outbound NSG rules must allow: (1) TCP 80 to 169.254.169.254/32 (Azure IMDS HTTP), (2) TCP 443 to Azure Storage / Private Endpoints, and (3) TCP 445 to the Azure Files endpoint / Private Endpoint.')
param subnetId string = ''

@description('When subnetId is provided, set true to disable public IP addresses on Batch compute nodes.')
param disablePublicIpAddresses bool = false

@description('Resource tags applied across deployed resources.')
param tags object = {
  workload: 'azure-batch-windows-smboauth'
  securityPosture: 'zero-shared-keys'
}

module identity 'modules/identity.bicep' = {
  name: 'deploy-pool-uami'
  params: {
    location: location
    uamiName: uamiName
    tags: tags
  }
}

module storage 'modules/storage.bicep' = {
  name: 'deploy-zero-key-storage'
  params: {
    location: location
    stagingStorageAccountName: stagingStorageAccountName
    bootstrapContainerName: bootstrapContainerName
    fileStorageAccountName: fileStorageAccountName
    fileStorageSkuName: fileStorageSkuName
    fileShareName: fileShareName
    fileShareQuotaGiB: fileShareQuotaGiB
    poolUamiPrincipalId: identity.outputs.principalId
    clientPrincipalId: clientPrincipalId
    clientPrincipalType: clientPrincipalType
    publicNetworkAccess: storagePublicNetworkAccess
    tags: tags
  }
}

module batch 'modules/batch.bicep' = {
  name: 'deploy-windows-batch-pool'
  params: {
    location: location
    batchAccountName: batchAccountName
    poolName: poolName
    vmSize: vmSize
    windowsImageSku: windowsImageSku
    targetDedicatedNodes: targetDedicatedNodes
    taskSlotsPerNode: taskSlotsPerNode
    poolUamiResourceId: identity.outputs.resourceId
    bootstrapContainerUrl: storage.outputs.bootstrapContainerUrl
    bootstrapBlobPrefix: bootstrapBlobPrefix
    subnetId: subnetId
    disablePublicIpAddresses: disablePublicIpAddresses
    tags: tags
  }
}

@description('Resource ID of the Batch pool User-Assigned Managed Identity.')
output poolUamiResourceId string = identity.outputs.resourceId

@description('Client ID of the Batch pool User-Assigned Managed Identity (pass to Connect-BatchSmbShare.ps1 -ClientId).')
output poolUamiClientId string = identity.outputs.clientId

@description('Name of the zero-shared-key Blob staging storage account.')
output stagingStorageAccountName string = stagingStorageAccountName

@description('Name of the Blob container hosting staged AzFilesSmbMIClient binaries.')
output bootstrapContainerName string = bootstrapContainerName

@description('Name of the zero-shared-key Azure Files storage account with SMBOAuth enabled.')
output fileStorageAccountName string = fileStorageAccountName

@description('Name of the Azure Files SMB share.')
output fileShareName string = fileShareName

@description('HTTPS endpoint of the Azure Files service (used for OAuth-to-Kerberos ticket exchange).')
output fileEndpointUri string = storage.outputs.fileEndpointUri

@description('Direct UNC path used by Windows Batch tasks after ticket insertion.')
output fileShareUncPath string = '\\\\${storage.outputs.fileHostFqdn}\\${fileShareName}'

@description('Name of the Azure Batch account.')
output batchAccountName string = batch.outputs.batchAccountName

@description('HTTPS endpoint of the Azure Batch account.')
output batchAccountEndpoint string = batch.outputs.batchAccountEndpoint

@description('Name of the Windows Server 2022 Gen2 Batch pool.')
output poolName string = batch.outputs.poolName
