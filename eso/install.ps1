$esoVersion = "2.15.0"

helm repo add external-secrets https://charts.external-secrets.io

helm repo update

helm upgrade --install external-secrets `
    external-secrets/external-secrets `
    --namespace external-secrets `
    --create-namespace `
    --version $esoVersion `
    --values "$PSScriptRoot/values.yaml" `
    --wait `
    --timeout 5m