@description('Azure region for both zero-shared-key storage accounts.')
param location string

@description('Globally unique name for the Blob staging storage account (3-24 lowercase letters and digits).')
@minLength(3)
@maxLength(24)
param stagingStorageAccountName string

@description('Blob container hosting staged AzFilesSmbMIClient binaries for the Batch startTask.')
param bootstrapContainerName string = 'batch-bootstrap'

@description('Globally unique name for the Azure Files storage account (3-24 lowercase letters and digits).')
@minLength(3)
@maxLength(24)
param fileStorageAccountName string

@description('SKU for the Azure Files storage account. Use Premium_LRS or Premium_ZRS (with FileStorage kind) for high-IOPS HPC workloads.')
@allowed([
  'Standard_LRS'
  'Standard_ZRS'
  'Standard_GRS'
  'Premium_LRS'
  'Premium_ZRS'
])
param fileStorageSkuName string = 'Standard_LRS'

@description('Name of the SMB file share accessed by Windows Batch tasks.')
param fileShareName string = 'hpcshare'

@description('Quota in GiB for the Azure Files SMB share.')
@minValue(1)
@maxValue(102400)
param fileShareQuotaGiB int = 100

@description('Principal (object) ID of the Batch pool User-Assigned Managed Identity.')
param poolUamiPrincipalId string

@description('Optional Microsoft Entra principal (object) ID of a developer, jumpbox, or orchestrator identity that uploads inputs / downloads outputs over FileREST HTTPS with --backup-intent.')
param clientPrincipalId string = ''

@description('Principal type for clientPrincipalId when provided.')
@allowed([
  'User'
  'ServicePrincipal'
  'Group'
])
param clientPrincipalType string = 'User'

@description('Public network access setting on both storage accounts. Set to Disabled when pairing with Private Endpoints and privatelink.blob/file.core.windows.net Private DNS zones.')
@allowed([
  'Enabled'
  'Disabled'
])
param publicNetworkAccess string = 'Enabled'

@description('Resource tags applied to storage resources.')
param tags object = {}

// Built-in Azure RBAC role definition GUIDs
var storageBlobDataReaderRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1'
)

// Required by Azure Files Managed Identity SMB (SMBOAuth). Managed Identities do not have
// individual Windows SIDs, so Azure Files maps authenticated MI Kerberos tickets to the
// built-in File Administrator SID when this role is assigned on the storage account.
var storageFileDataSmbMiAdminRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'a235d3ee-5935-4cfb-8cc5-a3303ad5995e'
)

var storageFileDataPrivilegedContributorRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '69566ab7-960f-475b-8e7c-b3118f30c6bd'
)

// Optional convenience role so the same client/orchestrator principal can upload staged
// AzFilesSmbMIClient binaries to the zero-shared-key staging account with --auth-mode login.
var storageBlobDataContributorRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
)

var isPremiumFiles = startsWith(fileStorageSkuName, 'Premium_')

// ---------------------------------------------------------------------------
// 1. Blob Staging Account (zero shared keys, hosts AzFilesSmbMIClient binaries)
// ---------------------------------------------------------------------------
resource stagingStorage 'Microsoft.Storage/storageAccounts@2025-01-01' = {
  name: stagingStorageAccountName
  location: location
  tags: tags
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    defaultToOAuthAuthentication: true
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: publicNetworkAccess
  }
}

resource stagingBlobService 'Microsoft.Storage/storageAccounts/blobServices@2025-01-01' = {
  parent: stagingStorage
  name: 'default'
}

resource bootstrapContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' = {
  parent: stagingBlobService
  name: bootstrapContainerName
  properties: {
    publicAccess: 'None'
  }
}

resource poolUamiStagingBlobReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(bootstrapContainer.id, poolUamiPrincipalId, storageBlobDataReaderRoleId)
  scope: bootstrapContainer
  properties: {
    roleDefinitionId: storageBlobDataReaderRoleId
    principalId: poolUamiPrincipalId
    principalType: 'ServicePrincipal'
  }
}

resource clientStagingBlobContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(clientPrincipalId)) {
  name: guid(bootstrapContainer.id, clientPrincipalId, storageBlobDataContributorRoleId)
  scope: bootstrapContainer
  properties: {
    roleDefinitionId: storageBlobDataContributorRoleId
    principalId: clientPrincipalId
    principalType: clientPrincipalType
  }
}

// ---------------------------------------------------------------------------
// 2. Azure Files Account (zero shared keys, SMBOAuth enabled for MI Kerberos)
// ---------------------------------------------------------------------------
resource fileStorage 'Microsoft.Storage/storageAccounts@2025-01-01' = {
  name: fileStorageAccountName
  location: location
  tags: tags
  sku: {
    name: fileStorageSkuName
  }
  kind: isPremiumFiles ? 'FileStorage' : 'StorageV2'
  properties: {
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    defaultToOAuthAuthentication: true
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: publicNetworkAccess
    // Enable Managed Identity OAuth-to-Kerberos ticket exchange (?restype=service&comp=kerbticket)
    // without requiring Active Directory or Microsoft Entra Kerberos domain join.
    azureFilesIdentityBasedAuthentication: {
      directoryServiceOptions: 'None'
      smbOAuthSettings: {
        isSmbOAuthEnabled: true
      }
    }
  }
}

// Note: Leave SMB Kerberos ticket encryption enabled (Azure Files default). If you apply a custom
// SMB security profile on fileServices, ensure Kerberos authentication and AES-256 encryption
// remain permitted so AES-256-CTS-HMAC-SHA1-96 service tickets issued by ?comp=kerbticket succeed.
resource fileService 'Microsoft.Storage/storageAccounts/fileServices@2025-01-01' = {
  parent: fileStorage
  name: 'default'
}

resource hpcShare 'Microsoft.Storage/storageAccounts/fileServices/shares@2025-01-01' = {
  parent: fileService
  name: fileShareName
  properties: {
    enabledProtocols: 'SMB'
    shareQuota: fileShareQuotaGiB
  }
}

resource poolUamiSmbMiAdmin 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(fileStorage.id, poolUamiPrincipalId, storageFileDataSmbMiAdminRoleId)
  scope: fileStorage
  properties: {
    roleDefinitionId: storageFileDataSmbMiAdminRoleId
    principalId: poolUamiPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// FileREST authorizes against "fileshares", not the ARM management resource "shares".
#disable-next-line BCP081
resource fileShareDataScope 'Microsoft.Storage/storageAccounts/fileServices/fileshares@2025-01-01' existing = {
  parent: fileService
  name: fileShareName
}

resource clientFileRestBackupRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(clientPrincipalId)) {
  name: guid(fileShareDataScope.id, clientPrincipalId, storageFileDataPrivilegedContributorRoleId)
  scope: fileShareDataScope
  dependsOn: [hpcShare]
  properties: {
    roleDefinitionId: storageFileDataPrivilegedContributorRoleId
    principalId: clientPrincipalId
    principalType: clientPrincipalType
  }
}

@description('Primary Blob service endpoint on the staging storage account (with trailing slash).')
output stagingBlobEndpoint string = stagingStorage.properties.primaryEndpoints.blob

@description('Full HTTPS URL of the bootstrap Blob container.')
output bootstrapContainerUrl string = '${stagingStorage.properties.primaryEndpoints.blob}${bootstrapContainerName}'

@description('Primary File service HTTPS endpoint on the Azure Files account (with trailing slash).')
output fileEndpointUri string = fileStorage.properties.primaryEndpoints.file

@description('FQDN of the Azure Files endpoint extracted from primaryEndpoints.file.')
output fileHostFqdn string = replace(replace(fileStorage.properties.primaryEndpoints.file, 'https://', ''), '/', '')

@description('Resource ID of the Azure Files storage account.')
output fileStorageResourceId string = fileStorage.id
