建置筆記：

# 登入應該要先做

```pwsh
$env:AWS_PROFILE = "lab"
$env:AWS_EC2_METADATA_DISABLED = "true"

aws sso login
aws sts get-caller-identity
```

## 建立資源

這次甚至可以先不做 WIF，只驗證建立及銷毀能力，確定成本是可控的。
A. 建立

```pwsh
eksctl create cluster -f cluster.yaml
```

B. 驗證

```pwsh
kubectl config current-context

kubectl get nodes -o wide

kubectl get pods -A

eksctl get cluster --region us-east-1
```

C. 記錄第一次的 OIDC Issuer

```pwsh
$issuer = aws eks describe-cluster `
    --name eks-azure-wif-lab `
    --region us-east-1 `
    --query "cluster.identity.oidc.issuer" `
    --output text

$issuer

$issuer | Set-Content issuer-first.txt
```

D. 記錄這次建立的 VPC ID

```
$vpcId = aws eks describe-cluster `
    --name eks-azure-wif-lab `
    --region us-east-1 `
    --query "cluster.resourcesVpcConfig.vpcId" `
    --output text

$vpcId

```
E. 完整銷毀

```
eksctl delete cluster -f cluster.yaml --wait
```

> 務必加上 --wait。

AWS 官方特別提醒，不加上這個參數，eksctl 可能只會送出 CloudFormation 的刪除請求，而不等待最終刪除結果。
Eksctl User Guide


同名 Cluster 也應該等到前一次資源完整刪除後，才重新建立，避免 CloudFormation Stack 名稱衝突。


F. 確認沒有殘留資源

```pwsh
aws eks list-clusters

aws cloudformation list-stacks `
    --query "StackSummaries[?starts_with(StackName, 'eksctl-eks-azure-wif-lab-') && StackStatus!='DELETE_COMPLETE'].{Name:StackName,Status:StackStatus}" `
    --output table
```

另外檢查 EC2 與磁碟：

```pwsh
aws ec2 describe-instances `
    --filters "Name=vpc-id,Values=$vpcId" `
    --query "Reservations[].Instances[].{ID:InstanceId,State:State.Name}" `
    --output table

aws ec2 describe-volumes `
    --query "Volumes[].{ID:VolumeId,Size:Size,State:State}" `
    --output table

```
確認這次 Lab 的資源均已刪除。注意 EC2 可能暫時保留 terminated 的歷史紀錄，這是正常的；也不要誤刪原本就存在的其他資源。

未來如果實驗涉及 Load Balancer 或 Persistent Volume，則需要額外留意 Kubernetes 建立的外部 AWS 資源是否已清除。
