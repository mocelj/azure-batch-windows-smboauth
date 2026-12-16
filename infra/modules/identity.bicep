@description('Azure region for the User-Assigned Managed Identity.')
param location string

@description('Name of the User-Assigned Managed Identity attached to the Windows Batch pool.')
param uamiName string

@description('Resource tags applied to the managed identity.')
param tags object = {}

resource poolUami 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: uamiName
  location: location
  tags: tags
}

@description('ARM resource ID of the pool User-Assigned Managed Identity.')
output resourceId string = poolUami.id

@description('Object (principal) ID of the pool User-Assigned Managed Identity.')
output principalId string = poolUami.properties.principalId

@description('Application (client) ID passed to AzFilesSmbMIClient --clientId.')
output clientId string = poolUami.properties.clientId

@description('Name of the pool User-Assigned Managed Identity.')
output name string = poolUami.name
