
# Install required tools on the jumpbox VM

# create a resource group for the jumpbox VM
$VMResourceGroup = "vm-jumpbox-rg"
$Location = "southafricanorth"  
az group create --name $VMResourceGroup --location $Location


# create a storage account. it should be open to the internet

$StorageAccountName = "<STORAGE_ACCOUNT_NAME>"
az storage account create `
  --name $StorageAccountName `
  --resource-group $ResourceGroup `
  --location $Location `
  --sku Standard_LRS `
  --public-network-access Enabled `
  --default-action Allow

# create a container within the storage account for WordPress migration files
$ContainerName = "wordpress-migration"
az storage container create `
  --name $ContainerName `
  --account-name $StorageAccountName

# create a sas token for the storage account. Give it all permissions
$SasToken = az storage account generate-sas `
  --account-name $StorageAccountName `
  --permissions rwlacup `
  --expiry (Get-Date).AddDays(1).ToString("yyyy-MM-ddTHH:mm:ssZ") `
  --https-only `
  -o tsv

Write-Output "SAS Token for storage account: $SasToken"
Write-Output "Storage account URL: https://$StorageAccountName.blob.core.windows.net/$ContainerName"
Write-Output "Full URL with SAS Token: https://$StorageAccountName.blob.core.windows.net/$ContainerName?$SasToken"

# create a windows server VM without a public IP; remote access requires private connectivity or Azure Bastion
$VMName = "jumpboxvm"
$VMSize = "Standard_D2s_v5"
$AdminUsername = "azureuser"
$AdminPassword = "P2ssw0rd123!!!!"
$VMLocation="swedencentral"
$ImageName="MicrosoftWindowsServer:WindowsServer:2025-datacenter-g2:latest"
az vm create `
  --resource-group $VMResourceGroup `
  --name $VMName `
  --image $ImageName `
  --location $VMLocation `
  --size $VMSize `
  --admin-username $AdminUsername `
  --admin-password $AdminPassword `
  --public-ip-address '""'


Install-Module Posh-SSH -Scope CurrentUser

# Use Winget to install Azure CLI, and git, azcopy
winget install --id Microsoft.AzureCLI -e --source winget
winget install --id Git.Git -e --source winget
winget install --id Microsoft.AzCopy -e --source winget

# create the resource group if it doesn't exist
$ResourceGroup = "<RESOURCE_GROUP_NAME>"
$Location = "<LOCATION>"
az group create --name $ResourceGroup --location $Location

# create the shared resource group only if it doesn't exist
$SharedResourceGroup = "<SHARED_RESOURCE_GROUP_NAME>"
az group create --name $SharedResourceGroup --location $Location




# below needs to be checked. 
# In principal needed for policy exemptions with customers with enterprise landing zones 


$SubscriptionId = az account show --query id -o tsv
$ResourceGroup = "<RESOURCE_GROUP_NAME>"

az policy assignment list --query "[?policyDefinitionId=='Deny-Subnet-Without-Nsg'].name" --output tsv

az policy exemption create `
  --name "DenySubnetNsgWaiver" `
  --policy-assignment "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/policyAssignments/<ASSIGNMENT_ID>" `
  --exemption-category "Waiver" `
  --scope "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup" `
  --display-name "Exemption for subnet without NSG" `

az policy assignment list --query "[?policyDefinitionId=='Deny-PublicPaaSEndpoints'].name" --output tsv

  az policy exemption create `
  --name "exempt-public-paas-waiver" `
  --policy-assignment "Deny-PublicPaaSEndpoints" `
  --exemption-category "Waiver" `
  --scope "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup" `
  --description "Exempting this resource group due to explicit business need for public ingress." 
