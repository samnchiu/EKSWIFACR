
targetScope = 'resourceGroup'

@description('Location of the user-assigned managed identity.')
param location string = resourceGroup().location

@description('Name of the user-assigned managed identity.')
param uamiName string

@description('Name of the federated identity credential.')
param federatedCredentialName string

@description('OIDC issuer URL of the EKS cluster.')
param oidcIssuer string

@description('Kubernetes namespace.')
param kubernetesNamespace string

@description('Kubernetes service account name.')
param kubernetesServiceAccountName string

@description('Resource tags.')
param tags object = {}

// Workload Identity Contract
var subject = 'system:serviceaccount:${kubernetesNamespace}:${kubernetesServiceAccountName}'
var audience = 'api://AzureADTokenExchange'

// Built-in Role: AcrPull
var acrPullRoleDefinitionId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '7f951dda-4ed3-4680-a7ca-43fe172d538d'
)

// 1. User-Assigned Managed Identity
resource uami 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: uamiName
  location: location
  tags: tags
}

// 2. Federated Identity Credential
resource federatedCredential 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = {
  parent: uami
  name: federatedCredentialName
  properties: {
    issuer: oidcIssuer
    subject: subject
    audiences: [
      audience
    ]
  }
}

// 3. AcrPull Role Assignment at Resource Group Scope
resource acrPullRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, uami.id, acrPullRoleDefinitionId)
  properties: {
    roleDefinitionId: acrPullRoleDefinitionId
    principalId: uami.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Outputs
output uamiResourceId string = uami.id
output uamiClientId string = uami.properties.clientId
output uamiPrincipalId string = uami.properties.principalId
output tenantId string = subscription().tenantId

output federatedCredentialId string = federatedCredential.id
output federatedIssuer string = oidcIssuer
output federatedSubject string = subject
output federatedAudience string = audience

output roleAssignmentId string = acrPullRoleAssignment.id
output roleAssignmentScope string = resourceGroup().id
