# Amazon EKS → Azure Container Registry 跨雲無密碼認證

繁體中文 | [English](./README.en.md)

本文是〈詳解 Amazon EKS 至 Azure Container Registry 跨雲無密碼認證〉的範例專案，示範如何以 **Workload Identity Federation（WIF）**，讓 Amazon EKS 拉取 Azure Container Registry（ACR）中的私有映像檔。

實驗分為兩個階段：

1. **手動驗證跨雲信任**：使用 EKS 簽發的 ServiceAccount JWT，交換 Microsoft Entra ID Access Token，再取得 ACR Refresh Token，建立 `imagePullSecret` 並拉取映像檔。
2. **透過 External Secrets Operator（ESO）自動更新**：使用 `ACRAccessToken` Generator 與 `ExternalSecret`，定期取得新憑證並更新相同的 Secret。

無密碼化仍會使用短效 Token 與 Kubernetes Secret；這個範例省去的是預先建立、分發與輪替長效靜態密碼的工作。

## 認證流程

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

    C->>K: TokenRequest（ServiceAccount + audience）
    K-->>C: ① ServiceAccount JWT
    C->>E: JWT + UAMI Client ID
    E->>O: 取得公開簽章驗證資訊（可快取）
    O-->>E: Discovery / JWKS
    E->>E: 驗證簽章及 issuer、subject、audience
    E-->>C: ② Entra Access Token
    C->>A: POST /oauth2/exchange
    A-->>C: ③ ACR Refresh Token
    C->>S: 建立／更新 acr-pull-secret
    S-->>R: Kubelet 取得並提供登入憑證
    R->>A: Refresh Token + repository scope
    A-->>R: ④ ACR Access Token
    R->>D: 拉取映像檔
```

| Token | 簽發者 | 使用對象 | 用途 |
| --- | --- | --- | --- |
| ServiceAccount JWT | EKS | Entra ID | 證明指定 Namespace / ServiceAccount 的身分 |
| Entra Access Token | Entra ID | ACR Token Service | 以 UAMI 身分請求 ACR 憑證 |
| ACR Refresh Token | ACR | Registry Token Service | 作為 `imagePullSecret` 中的登入憑證 |
| ACR Access Token | ACR | Registry API | 存取指定 Repository / Action |

ACR Refresh Token 與 Access Token 的交換由 Registry Client／Container Runtime 處理，流程可參考 [ACR 官方認證說明](https://azure.github.io/acr/AAD-OAuth.html)。

## 專案內容

```text
.
├── cluster.yaml                              # eksctl 實驗叢集設定
├── Note.MD                                   # EKS 建置與資源清理筆記
├── azure/
│   ├── main.bicep                            # UAMI、Federated Credential、AcrPull 授權
│   ├── main.bicepparam                       # 部署參數，使用前需填入 EKS Issuer
│   └── main.json                             # Bicep 編譯產生的 ARM Template
├── eso/
│   ├── install.ps1                           # 安裝指定版本的 ESO Helm Chart
│   ├── values.yaml                           # 單副本、安裝 CRD 等實驗設定
│   └── README.MD                             # ESO 安裝後的檢查方式
└── kubernetes/
    ├── namespace-service-account.yaml         # 第一階段：Namespace 與 ServiceAccount
    ├── namespace-service-account-ESO.yaml     # 第二階段：增加 Azure 身分 annotations
    ├── acr-token-generator.yaml              # 使用 WIF 取得 ACR Refresh Token
    ├── external-secret.yaml                  # 每 5 分鐘更新 Docker Registry Secret
    └── deployment.yaml                       # 使用該 Secret 拉取私有映像檔
```

本專案不包含 ACR 建立流程、`hello-api` 原始碼或映像檔建置流程。請先準備自己的 ACR 與可執行的映像檔，並依需要調整 Deployment。

## 事前準備

- PowerShell 7、AWS CLI、`eksctl`、Azure CLI（含 Bicep）、`kubectl`、Helm。
- 已登入 AWS 與 Azure，具備建立實驗資源的權限；Azure 部署需能建立 UAMI、Federated Credential 與角色指派。
- 可操作 EKS API 的 Kubernetes 權限；手動驗證需能對指定 ServiceAccount 建立 TokenRequest。
- 既有 ACR 位於 Bicep 部署的資源群組中，且映像檔已推送完成。
- ESO 所在環境可連線至 Entra ID、ACR 與 EKS API；EKS 節點可存取 ACR Registry 與映像檔資料端點。Entra ID 必須能取得 EKS 的公開 OIDC Discovery / JWKS。

範例 `cluster.yaml` 指定 Kubernetes `1.37`、`us-east-1` 與一台 `t3.medium` 節點；`eso/install.ps1` 固定 Helm Chart 版本為 `2.15.0`。使用前請確認工具版本、目標區域與 Chart 的可用性。EKS 支援版本可查閱 [AWS 官方版本文件](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html)。建立叢集與跨雲傳輸會產生費用。

> Azure 範本會在**資源群組層級**授予 UAMI `AcrPull`，因此權限可涵蓋群組內適用的 ACR。若 Registry 使用 `RBAC Registry + ABAC Repository Permissions` 模式，`AcrPull` 不適用，需先調整範本使用適當的 Repository 角色。參考 [ACR 權限模式說明](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-rbac-abac-repository-permissions)。

## 共用設定：準備 EKS 與 Azure 信任關係

以下命令皆從專案根目錄執行，並沿用同一個 PowerShell 工作階段的變數。

### 1. 設定自己的環境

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

AWS 請使用自己的登入方式與 Profile；例如已設定 IAM Identity Center 的環境可執行 `aws sso login --profile <YOUR-AWS-PROFILE>`，再將該 Profile 設為後續命令的使用對象。

### 2. 建立或連接 EKS

若尚未有實驗叢集：

```powershell
eksctl create cluster --config-file .\cluster.yaml
```

若使用既有叢集，請先調整 `$clusterName` 與 `$region`。接著設定 kubeconfig 並確認目前 Context：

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

`cluster.yaml` 的 `iam.withOIDC: false` 表示不建立 AWS IAM OIDC Provider；本例由 Entra ID 信任 EKS 的 Issuer，未使用 AWS IRSA 取得 AWS 角色憑證。EKS 自身提供的公開 OIDC Discovery Endpoint 可供外部系統驗證 ServiceAccount JWT，參考 [AWS 官方說明](https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html)。

### 3. 部署 UAMI 與 Federated Credential

編輯 `azure/main.bicepparam`，將 `oidcIssuer` 的全零佔位值替換成上一步的 `$issuer`。若修改 Namespace 或 ServiceAccount，請同步修改參數與 Kubernetes YAML。

Federated Credential 必須對應以下三項設定：

| 欄位 | 本範例設定 |
| --- | --- |
| Issuer | 該次建立的 EKS OIDC Issuer URL |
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

EKS 刪除後重建，即使名稱相同也可能取得不同的 Issuer，必須重新查詢並更新 Federated Credential。角色與信任設定也可能需要時間傳播。

### 4. 替換 Kubernetes 範例中的佔位值

目前 YAML 使用全零 GUID 與 `acrargocd0000000000000.azurecr.io` 作為佔位值，無法直接拿來拉取映像檔。

| 檔案 | 需要調整的欄位 |
| --- | --- |
| `kubernetes/namespace-service-account-ESO.yaml` | `azure.workload.identity/client-id` → `$clientId`；`azure.workload.identity/tenant-id` → `$tenantId` |
| `kubernetes/acr-token-generator.yaml` | `spec.tenantId` → `$tenantId`；`spec.registry` → `$acrServer` |
| `kubernetes/external-secret.yaml` | `.dockerconfigjson` 中 `auths` 的 Registry 主機名稱 → `$acrServer` |
| `kubernetes/deployment.yaml` | `image` → 自己的 `<ACR-LOGIN-SERVER>/<REPOSITORY>:<TAG>` |

三個檔案中的 Registry 主機名稱必須一致，Secret 與 Deployment 必須位於同一個 Namespace。`hello-api:474b18ca` 是文章的映像檔範例，請換成自己已推送的映像檔。

## 第一階段：手動驗證 Token 交換

若只想驗證 ESO 自動更新，可完成共用設定後直接前往第二階段。

### 1. 取得 ServiceAccount JWT 並交換 Entra Token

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

### 2. 交換 ACR Refresh Token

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

### 3. 建立 imagePullSecret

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

此處全零 GUID 是 ACR Refresh Token 登入使用的固定 Username，與範例中待替換的 Tenant ID／Client ID 佔位值用途不同，請保留。Token 僅透過記憶體與管線傳遞，不需要另存 Secret YAML。

### 4. 驗證映像檔拉取

```powershell
kubectl apply -f .\kubernetes\deployment.yaml
kubectl rollout status deployment/hello-api -n $namespace --timeout=120s
kubectl get pods -n $namespace
kubectl get events -n $namespace --sort-by=.metadata.creationTimestamp
```

預期可觀察到 `Pulling`、`Pulled`、`Created`、`Started`，並完成 Deployment rollout。此階段的 Secret 不會自動更新，Token 到期前需重新交換；持續運作請接續第二階段。

## 第二階段：ESO 自動更新短效憑證

### 1. 套用 Azure 身分設定並安裝 ESO

```powershell
kubectl apply -f .\kubernetes\namespace-service-account-ESO.yaml
.\eso\install.ps1

kubectl get pods -n external-secrets
kubectl get crd acraccesstokens.generators.external-secrets.io externalsecrets.external-secrets.io
```

ESO 透過 `serviceAccountRef` 對指定 ServiceAccount 請求 Token，再使用 annotations 中的 Azure 身分完成 WIF。此流程未依賴 Pod 注入 Azure Token 的 Webhook；`automountServiceAccountToken: false` 不會停用 TokenRequest API。

### 2. 建立 Generator 與 ExternalSecret

```powershell
kubectl apply -f .\kubernetes\acr-token-generator.yaml
kubectl apply -f .\kubernetes\external-secret.yaml

kubectl wait --for=condition=Ready externalsecret/acr-pull-secret `
    -n $namespace --timeout=120s

kubectl get externalsecret -n $namespace
kubectl get secret acr-pull-secret -n $namespace
```

`acr-token-generator.yaml` 未設定 `spec.scope`，因此取得的是 **ACR Refresh Token**；Generator 產生的 `username` 與 `password` 會透過模板寫入 `kubernetes.io/dockerconfigjson` Secret。這個 Generator 流程無需 `SecretStore` 或 `ClusterSecretStore`，可參考 [ESO ACR Generator 文件](https://external-secrets.io/latest/api/generator/acr/)。

`external-secret.yaml` 設定 `refreshPolicy: Periodic`、`refreshInterval: 5m`，由 ESO 定期重新取得 Token。文章實驗曾觀察到約 195 分鐘的 ACR Refresh Token 效期，實際效期應以當次 Token 為準；更新週期需保留重試與故障恢復的時間。

### 3. 驗證 Secret 更新與映像檔拉取

```powershell
kubectl get externalsecret acr-pull-secret -n $namespace `
    -o custom-columns='NAME:.metadata.name,REFRESH-TIME:.status.refreshTime'

kubectl apply -f .\kubernetes\deployment.yaml
kubectl rollout status deployment/hello-api -n $namespace --timeout=120s
```

間隔超過 5 分鐘後，再查詢 `refreshTime`，確認同步時間持續前進。若已執行第一階段，想驗證 ESO 同步完成後的新 Pod 拉取，可執行：

```powershell
kubectl rollout restart deployment/hello-api -n $namespace
kubectl rollout status deployment/hello-api -n $namespace --timeout=120s
kubectl get events -n $namespace --sort-by=.metadata.creationTimestamp
```

應用程式仍使用同一個 `acr-pull-secret`，憑證交換與更新改由 ESO 維護；應用 Pod 無需持有 UAMI 身分或自行交換 Token。

## 常見問題

| 現象 | 優先檢查 |
| --- | --- |
| Entra ID 找不到相符的 Federated Credential | Issuer、Subject、Audience 是否完全一致；叢集重建後是否更新 Issuer |
| `ExternalSecret` 未進入 Ready | ServiceAccount annotations、Tenant ID、ESO TokenRequest RBAC、Controller 日誌與網路連線 |
| Registry 回傳 401／403 | UAMI 角色指派、權限傳播、ACR RBAC／ABAC 模式與防火牆設定 |
| `ImagePullBackOff` | 三處 Registry 名稱、Repository／Tag、Secret 名稱與 Namespace、Token 是否有效 |
| Helm 找不到版本或缺少 CRD | Chart 版本是否存在，ESO 安裝是否完成，CRD 是否包含範例使用的 API Version |

```powershell
kubectl describe externalsecret acr-pull-secret -n $namespace
kubectl logs -n external-secrets deployment/external-secrets --tail=100
kubectl describe pods -n $namespace
```

本範例採實驗設定：單一節點、ESO 單副本、停用 Leader Election、開放 EKS Public API Endpoint、未啟用 Control Plane 日誌。正式環境需依需求調整可用性、網路、權限與稽核設定，並監控 ESO 同步失敗。

## 清理實驗資源

僅在 `acr-wif-lab` 是本次實驗專用 Namespace 時執行；刪除會移除其內全部資源：

```powershell
kubectl delete namespace $namespace
```

若 ESO 也是本次實驗專用安裝，可額外執行 `helm uninstall external-secrets -n external-secrets`。共用 ESO 請保留；Helm 卸載後的 CRD 是否保留，需依 Chart 行為確認。

使用共用設定步驟保留的部署輸出，刪除本次新增的 Azure 角色指派與 UAMI：

```powershell
az role assignment delete --ids $outputs.roleAssignmentId.value
az identity delete --ids $outputs.uamiResourceId.value
```

既有 ACR 與資源群組不在清理範圍內。若這些身分資源已與其他用途共用，請先確認相依關係。

若 EKS 是透過本專案建立且僅供實驗使用：

```powershell
eksctl delete cluster --config-file .\cluster.yaml --wait
```

其他殘留資源的確認方式可參考 [建置筆記](./Note.MD)。

## 公開範例與機敏資訊

範例使用佔位值表示環境設定。實際執行後，請勿提交完整 JWT、ACR Refresh Token、私鑰、AWS 金鑰、kubeconfig 或匯出的 Secret；Base64 編碼也不等於加密。

Tenant ID、Subscription ID、Client ID、Registry 名稱與 OIDC Issuer 屬於環境識別資訊，本身不能直接取代登入憑證；若要求完整脫敏，仍應同步檢查文章、截圖、記錄檔及 Git 歷史。刪除檔案或修改最新版本，不會移除過去的 commit 內容。
