安裝後確認：

```pwsh
kubectl get pods -n external-secrets

kubectl get crd | Select-String "external-secrets.io"

helm list -n external-secrets
```

正常情況下，會看到三種主要的元件：

|元件|	責任|
|--|--|
|external-secrets|	Controller，負責 Secret 的取得與同步|
|external-secrets-webhook|	驗證自訂資源等 Admission Webhook 工作|
|external-secrets-cert-controller|	管理 Webhook 所需的憑證|