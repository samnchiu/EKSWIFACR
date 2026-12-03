
using './main.bicep'

param uamiName = 'uami-eks-acrpull-lab'

param federatedCredentialName = 'fic-eks-acrpull-lab'

param oidcIssuer = 'https://oidc.eks.us-east-1.amazonaws.com/id/00000000000000000000'

param kubernetesNamespace = 'acr-wif-lab'

param kubernetesServiceAccountName = 'sa-acr-pull'

param tags = {
  environment: 'lab'
  purpose: 'eks-acr-workload-identity'
  managedBy: 'bicep'
  cloud: 'aws'
}
