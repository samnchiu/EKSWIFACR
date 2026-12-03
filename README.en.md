# Passwordless Cross-Cloud Authentication from Amazon EKS to Azure Container Registry

[繁體中文](./README.MD) | English

This repository accompanies the article “A Detailed Guide to Passwordless Cross-Cloud Authentication from Amazon EKS to Azure Container Registry.” It demonstrates how to use **Workload Identity Federation (WIF)** to let Amazon EKS pull private images from Azure Container Registry (ACR).

The lab has two stages:

1. **Manually validate cross-cloud trust**: Exchange an EKS-issued ServiceAccount JWT for a Microsoft Entra ID access token, obtain an ACR refresh token, create an `imagePullSecret`, and pull an image.
2. **Automate credential renewal with External Secrets Operator (ESO)**: Use an `ACRAccessToken` generator and an `ExternalSecret` to periodically obtain fresh credentials and update the same Secret.

Passwordless authentication still uses short-lived tokens and Kubernetes Secrets. This example removes the need to create, distribute, and rotate long-lived static passwords in advance.

## Authentication flow

```mermaid
sequenceDiagram
    participant C as PowerShell / ESO
    participant K as EKS API Server
    participant O as EKS OIDC Discovery / JWKS
    participant E as Microsoft Entra ID
    participant A as ACR Token Service
    participant S as Kubernetes Secret
    participant R as Kubelet / Container Runtime
    participant D as ACR Registry

    C->>K: TokenRequest (ServiceAccount + audience)
    K-->>C: ① ServiceAccount JWT
    C->>E: JWT + UAMI Client ID
    E->>O: Retrieve public signature verification data (cacheable)
    O-->>E: Discovery / JWKS
    E->>E: Validate signature, issuer, subject, and audience
    E-->>C: ② Entra Access Token
    C->>A: POST /oauth2/exchange
    A-->>C: ③ ACR Refresh Token
    C->>S: Create / update acr-pull-secret
    S-->>R: Kubelet retrieves and supplies login credentials
    R->>A: Refresh Token + repository scope
    A-->>R: ④ ACR Access Token
    R->>D: Pull image
```

| Token | Issuer | Consumer | Purpose |
| --- | --- | --- | --- |
| ServiceAccount JWT | EKS | Entra ID | Prove the identity of a specific Namespace / ServiceAccount |
| Entra Access Token | Entra ID | ACR Token Service | Request ACR credentials as the user-assigned managed identity (UAMI) |
| ACR Refresh Token | ACR | Registry Token Service | Serve as the login credential stored in the `imagePullSecret` |
| ACR Access Token | ACR | Registry API | Access a specific repository / action |

The registry client / container runtime exchanges the ACR refresh token for an access token. See the [official ACR authentication documentation](https://azure.github.io/acr/AAD-OAuth.html) for the flow.

## Repository contents

```text
.
├── cluster.yaml                              # eksctl lab cluster configuration
├── Note.MD                                   # EKS setup and resource cleanup notes (Chinese)
├── azure/
│   ├── main.bicep                            # UAMI, federated credential, and AcrPull assignment
│   ├── main.bicepparam                       # Deployment parameters; set the EKS issuer before use
│   └── main.json                             # ARM template compiled from Bicep
├── eso/
│   ├── install.ps1                           # Install a pinned version of the ESO Helm chart
│   ├── values.yaml                           # Lab settings, including one replica and CRD installation
│   └── README.MD                             # Post-installation ESO checks (Chinese)
└── kubernetes/
    ├── namespace-service-account.yaml         # Stage 1: Namespace and ServiceAccount
    ├── namespace-service-account-ESO.yaml     # Stage 2: Add Azure identity annotations
    ├── acr-token-generator.yaml              # Obtain an ACR refresh token using WIF
    ├── external-secret.yaml                  # Refresh the Docker registry Secret every 5 minutes
    └── deployment.yaml                       # Pull a private image using the Secret
```

This repository does not include ACR provisioning, the `hello-api` source code, or an image build pipeline. Prepare your own ACR and runnable image, and adjust the Deployment as needed.

## Prerequisites

- PowerShell 7, AWS CLI, `eksctl`, Azure CLI with Bicep, `kubectl`, and Helm.
- Authenticated AWS and Azure sessions with permission to create the lab resources. The Azure deployment requires permission to create a UAMI, a federated credential, and role assignments.
- Kubernetes permissions to access the EKS API. Manual validation requires permission to create a TokenRequest for the specified ServiceAccount.
- An existing ACR in the resource group targeted by the Bicep deployment, with your image already pushed.
- Connectivity from ESO to Entra ID, ACR, and the EKS API, and from the EKS nodes to the ACR registry and image data endpoints. Entra ID must be able to retrieve the EKS public OIDC discovery document and JWKS.

The sample `cluster.yaml` specifies Kubernetes `1.37`, `us-east-1`, and one `t3.medium` node. `eso/install.ps1` pins the Helm chart to version `2.15.0`. Before running the lab, verify tool versions and availability in your target region and chart repository. See the [official AWS version documentation](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html) for supported EKS versions. Cluster creation and cross-cloud data transfer incur charges.

> The Azure template assigns `AcrPull` to the UAMI at the **resource group scope**, so its permissions can extend to applicable ACR registries in that group. If the registry uses `RBAC Registry + ABAC Repository Permissions` mode, `AcrPull` does not apply; first adapt the template to use an appropriate repository role. See the [ACR permissions mode documentation](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-rbac-abac-repository-permissions).

## Shared setup: Prepare EKS and Azure trust

Run all commands from the repository root, reusing the variables in the same PowerShell session.

### 1. Configure your environment

```powershell
$clusterName = 'eks-azure-wif-lab'
$region = 'us-east-1'
$namespace = 'acr-wif-lab'
$serviceAccount = 'sa-acr-pull'
$audience = 'api://AzureADTokenExchange'

$subscriptionId = '<YOUR-AZURE-SUBSCRIPTION-ID>'
$resourceGroup = '<EXISTING-ACR-RESOURCE-GROUP>'
$acrName = '<YOUR-ACR-NAME>'

az login
az account set --subscription $subscriptionId
```

Use your preferred AWS authentication method and profile. For example, if IAM Identity Center is configured, run `aws sso login --profile <YOUR-AWS-PROFILE>` and configure subsequent commands to use that profile.

### 2. Create or connect to EKS

If you do not already have a lab cluster:

```powershell
eksctl create cluster --config-file .\cluster.yaml
```

If you are using an existing cluster, update `$clusterName` and `$region` first. Then configure kubeconfig and check the current context:

```powershell
aws eks update-kubeconfig --name $clusterName --region $region
kubectl config current-context
kubectl get nodes

kubectl apply -f .\kubernetes\namespace-service-account.yaml

$issuer = aws eks describe-cluster `
    --name $clusterName `
    --region $region `
    --query 'cluster.identity.oidc.issuer' `
    --output text
```

Setting `iam.withOIDC: false` in `cluster.yaml` skips the creation of an AWS IAM OIDC provider. In this example, Entra ID trusts the EKS issuer; AWS IRSA is not used to obtain AWS role credentials. EKS itself provides a public OIDC discovery endpoint that external systems can use to validate ServiceAccount JWTs. See the [official AWS documentation](https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html).

### 3. Deploy the UAMI and federated credential

Edit `azure/main.bicepparam` and replace the all-zero `oidcIssuer` placeholder with the `$issuer` obtained above. If you change the Namespace or ServiceAccount, update both the parameters and the Kubernetes YAML files.

The federated credential must match these three settings:

| Field | Value in this example |
| --- | --- |
| Issuer | The OIDC issuer URL of the EKS cluster you created |
| Subject | `system:serviceaccount:acr-wif-lab:sa-acr-pull` |
| Audience | `api://AzureADTokenExchange` |

```powershell
$outputs = az deployment group create `
    --name eks-acr-wif-lab `
    --resource-group $resourceGroup `
    --parameters .\azure\main.bicepparam `
    --query properties.outputs `
    --output json | ConvertFrom-Json

$tenantId = $outputs.tenantId.value
$clientId = $outputs.uamiClientId.value
$acrServer = az acr show --name $acrName --query loginServer --output tsv
```

Deleting and recreating an EKS cluster can produce a different issuer even if the cluster name stays the same. Query the issuer again and update the federated credential. Role assignments and trust configuration may also take time to propagate.

### 4. Replace the placeholders in the Kubernetes examples

The YAML files currently use all-zero GUIDs and `acrargocd0000000000000.azurecr.io` as placeholders. These values cannot be used to pull your images.

| File | Fields to update |
| --- | --- |
| `kubernetes/namespace-service-account-ESO.yaml` | `azure.workload.identity/client-id` → `$clientId`; `azure.workload.identity/tenant-id` → `$tenantId` |
| `kubernetes/acr-token-generator.yaml` | `spec.tenantId` → `$tenantId`; `spec.registry` → `$acrServer` |
| `kubernetes/external-secret.yaml` | The registry hostname under `auths` in `.dockerconfigjson` → `$acrServer` |
| `kubernetes/deployment.yaml` | `image` → your own `<ACR-LOGIN-SERVER>/<REPOSITORY>:<TAG>` |

The registry hostname must match across all three files that reference it. The Secret and Deployment must be in the same Namespace. `hello-api:474b18ca` is the image example from the article; replace it with an image you have already pushed.

## Stage 1: Manually validate the token exchange

If you only want to validate automated renewal with ESO, complete the shared setup and proceed directly to Stage 2.

### 1. Obtain a ServiceAccount JWT and exchange it for an Entra token

```powershell
$k8sToken = kubectl create token $serviceAccount `
    --namespace $namespace `
    --audience $audience `
    --duration 10m

$entraResponse = Invoke-RestMethod `
    -Method Post `
    -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token" `
    -ContentType 'application/x-www-form-urlencoded' `
    -Body @{
        client_id = $clientId
        scope = 'https://containerregistry.azure.net/.default'
        grant_type = 'client_credentials'
        client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        client_assertion = $k8sToken
    }

$entraAccessToken = $entraResponse.access_token
```

### 2. Exchange the Entra token for an ACR refresh token

```powershell
$acrResponse = Invoke-RestMethod `
    -Method Post `
    -Uri "https://$acrServer/oauth2/exchange" `
    -ContentType 'application/x-www-form-urlencoded' `
    -Body @{
        grant_type = 'access_token'
        service = $acrServer
        tenant = $tenantId
        access_token = $entraAccessToken
    }

$acrRefreshToken = $acrResponse.refresh_token
```

### 3. Create the imagePullSecret

```powershell
$dockerConfig = @{
    auths = @{
        $acrServer = @{
            username = '00000000-0000-0000-0000-000000000000'
            password = $acrRefreshToken
        }
    }
} | ConvertTo-Json -Depth 10 -Compress

$secret = @{
    apiVersion = 'v1'
    kind = 'Secret'
    metadata = @{
        name = 'acr-pull-secret'
        namespace = $namespace
    }
    type = 'kubernetes.io/dockerconfigjson'
    stringData = @{
        '.dockerconfigjson' = $dockerConfig
    }
}

$secret | ConvertTo-Json -Depth 10 | kubectl apply --server-side -f -
```

Keep the all-zero GUID here: it is the fixed username used to sign in with an ACR refresh token. It serves a different purpose from the Tenant ID / Client ID placeholders that must be replaced. The token is passed through memory and the pipeline, so there is no need to save a Secret YAML file.

### 4. Verify image pulling

```powershell
kubectl apply -f .\kubernetes\deployment.yaml
kubectl rollout status deployment/hello-api -n $namespace --timeout=120s
kubectl get pods -n $namespace
kubectl get events -n $namespace --sort-by=.metadata.creationTimestamp
```

You should see `Pulling`, `Pulled`, `Created`, and `Started` events, followed by a completed Deployment rollout. The Secret is not renewed automatically in this stage, so repeat the exchange before the token expires. Continue to Stage 2 for ongoing operation.

## Stage 2: Automate short-lived credential renewal with ESO

### 1. Apply the Azure identity settings and install ESO

```powershell
kubectl apply -f .\kubernetes\namespace-service-account-ESO.yaml
.\eso\install.ps1

kubectl get pods -n external-secrets
kubectl get crd acraccesstokens.generators.external-secrets.io externalsecrets.external-secrets.io
```

ESO uses `serviceAccountRef` to request a token for the specified ServiceAccount, then completes WIF using the Azure identity in its annotations. This flow does not depend on a webhook injecting an Azure token into the Pod. Setting `automountServiceAccountToken: false` does not disable the TokenRequest API.

### 2. Create the generator and ExternalSecret

```powershell
kubectl apply -f .\kubernetes\acr-token-generator.yaml
kubectl apply -f .\kubernetes\external-secret.yaml

kubectl wait --for=condition=Ready externalsecret/acr-pull-secret `
    -n $namespace --timeout=120s

kubectl get externalsecret -n $namespace
kubectl get secret acr-pull-secret -n $namespace
```

Because `acr-token-generator.yaml` does not set `spec.scope`, it obtains an **ACR refresh token**. The generator's `username` and `password` outputs are written to a `kubernetes.io/dockerconfigjson` Secret through the template. This generator flow does not require a `SecretStore` or `ClusterSecretStore`. See the [ESO ACR generator documentation](https://external-secrets.io/latest/api/generator/acr/).

`external-secret.yaml` sets `refreshPolicy: Periodic` and `refreshInterval: 5m`, so ESO periodically obtains a new token. The experiment described in the article observed an ACR refresh token lifetime of approximately 195 minutes. Use the actual token's expiration as the reference, and leave enough time between renewal and expiration for retries and recovery.

### 3. Verify Secret renewal and image pulling

```powershell
kubectl get externalsecret acr-pull-secret -n $namespace `
    -o custom-columns='NAME:.metadata.name,REFRESH-TIME:.status.refreshTime'

kubectl apply -f .\kubernetes\deployment.yaml
kubectl rollout status deployment/hello-api -n $namespace --timeout=120s
```

After more than 5 minutes, query `refreshTime` again and confirm that the synchronization timestamp advances. If you completed Stage 1 and want to verify image pulling by new Pods after ESO has synchronized the Secret, run:

```powershell
kubectl rollout restart deployment/hello-api -n $namespace
kubectl rollout status deployment/hello-api -n $namespace --timeout=120s
kubectl get events -n $namespace --sort-by=.metadata.creationTimestamp
```

The application continues to use the same `acr-pull-secret`, while ESO handles credential exchange and renewal. Application Pods do not need the UAMI identity or their own token exchange logic.

## Troubleshooting

| Symptom | Check first |
| --- | --- |
| Entra ID cannot find a matching federated credential | Exact matches for issuer, subject, and audience; whether the issuer was updated after recreating the cluster |
| `ExternalSecret` does not become Ready | ServiceAccount annotations, Tenant ID, ESO TokenRequest RBAC, controller logs, and network connectivity |
| The registry returns 401 / 403 | UAMI role assignments, permission propagation, ACR RBAC / ABAC mode, and firewall settings |
| `ImagePullBackOff` | Registry hostname in all three locations, repository / tag, Secret name and Namespace, and token validity |
| Helm cannot find the chart version, or CRDs are missing | Chart version availability, whether ESO installation completed, and whether the CRDs support the API versions used in the examples |

```powershell
kubectl describe externalsecret acr-pull-secret -n $namespace
kubectl logs -n external-secrets deployment/external-secrets --tail=100
kubectl describe pods -n $namespace
```

This example uses lab settings: one node, one ESO replica, leader election disabled, an enabled EKS public API endpoint, and no control plane logging. For production, adjust availability, networking, permissions, and auditing to your requirements, and monitor ESO synchronization failures.

## Clean up lab resources

Run the following only if `acr-wif-lab` is dedicated to this lab. Deleting the Namespace removes all resources inside it:

```powershell
kubectl delete namespace $namespace
```

If ESO was also installed exclusively for this lab, you can additionally run `helm uninstall external-secrets -n external-secrets`. Keep shared ESO installations. Whether CRDs remain after uninstalling Helm depends on the chart's behavior and should be checked separately.

Using the deployment outputs retained from the shared setup, delete the Azure role assignment and UAMI created for this lab:

```powershell
az role assignment delete --ids $outputs.roleAssignmentId.value
az identity delete --ids $outputs.uamiResourceId.value
```

The existing ACR and resource group are outside the cleanup scope. If the identity resources are now shared with other workloads, check their dependencies first.

If the EKS cluster was created through this project and is used only for the lab:

```powershell
eksctl delete cluster --config-file .\cluster.yaml --wait
```

See the [setup notes (Chinese)](./Note.MD) for additional checks for leftover resources.

## Public examples and sensitive information

The examples use placeholders for environment settings. After running the lab, do not commit complete JWTs, ACR refresh tokens, private keys, AWS keys, kubeconfig files, or exported Secrets. Base64 encoding is not encryption.

Tenant IDs, Subscription IDs, Client IDs, registry names, and OIDC issuers identify an environment; they cannot directly replace login credentials. If full anonymization is required, also inspect articles, screenshots, logs, and Git history. Deleting files or changing the latest version does not remove content from earlier commits.
