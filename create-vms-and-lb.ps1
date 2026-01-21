# PowerShell script to create 2 Ubuntu VMs and a Standard Load Balancer in Azure,
# then download all README* and *.gitignore files from a GitHub repo onto each VM.
# Usage example:
#   .\create-vms-and-lb.ps1 -ResourceGroupName my-rg -Location eastus -AdminUsername azureuser -AdminPassword (Read-Host -AsSecureString) -GitHubRepo 'owner/repo' -GitHubBranch 'main' -GitHubPAT '<optional>'
param(
    [string]$ResourceGroupName = "rg-vms-lb",
    [string]$Location = "eastus",
    [string]$VNetName = "vnet-app",
    [string]$SubnetName = "snet-app",
    [string]$LBName = "std-lb",
    [string]$VMSize = "Standard_B1s",
    [string]$ImagePublisher = "Canonical",
    [string]$ImageOffer = "0001-com-ubuntu-server-focal", # Ubuntu 20.04 LTS marketplace alias may vary
    [string]$ImageSku = "20_04-lts",
    [string]$AdminUsername = "azureuser",
    [System.Security.SecureString]$AdminPassword,
    [string]$GitHubRepo = "",      # owner/repo — e.g. yottasdo/myrepo1
    [string]$GitHubBranch = "main",
    [string]$GitHubPAT = ""        # Optional: token for private repos
)

# Validate password if not provided
if (-not $AdminPassword) {
    Write-Host "Please enter an admin password for the VMs:"
    $AdminPassword = Read-Host -AsSecureString
}

# Convert to credential object
$cred = New-Object System.Management.Automation.PSCredential ($AdminUsername, $AdminPassword)

# Helper: Convert SecureString to plain for inline script use (only for local provisioning)
Function ConvertTo-PlainText([System.Security.SecureString]$s) {
    $ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
    try { [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) } finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
}

$plainPassword = ConvertTo-PlainText $AdminPassword

# Create resource group
Write-Host "Creating resource group $ResourceGroupName in $Location..."
New-AzResourceGroup -Name $ResourceGroupName -Location $Location | Out-Null

# Create VNet and Subnet
Write-Host "Creating virtual network $VNetName with subnet $SubnetName..."
$subnetConfig = New-AzVirtualNetworkSubnetConfig -Name $SubnetName -AddressPrefix "10.0.1.0/24"
$vnet = New-AzVirtualNetwork -ResourceGroupName $ResourceGroupName -Location $Location -Name $VNetName -AddressPrefix "10.0.0.0/16" -Subnet $subnetConfig

# Create a basic NSG allowing SSH (22) and HTTP (80) — adjust as needed
Write-Host "Creating network security group and rules..."
$nsg = New-AzNetworkSecurityGroup -ResourceGroupName $ResourceGroupName -Location $Location -Name "$($VNetName)-nsg"
$ruleSsh = New-AzNetworkSecurityRuleConfig -Name "Allow-SSH" -Protocol Tcp -Direction Inbound -Priority 1000 -SourceAddressPrefix '*' -SourcePortRange '*' -DestinationAddressPrefix '*' -DestinationPortRange 22 -Access Allow
$ruleHttp = New-AzNetworkSecurityRuleConfig -Name "Allow-HTTP" -Protocol Tcp -Direction Inbound -Priority 1010 -SourceAddressPrefix '*' -SourcePortRange '*' -DestinationAddressPrefix '*' -DestinationPortRange 80 -Access Allow
$nsg.SecurityRules = @($ruleSsh, $ruleHttp)
$nsg | Set-AzNetworkSecurityGroup | Out-Null

# Create Standard Public IP for the Load Balancer
Write-Host "Creating Standard Public IP for Load Balancer..."
$pip = New-AzPublicIpAddress -Name "$LBName-pip" -ResourceGroupName $ResourceGroupName -Location $Location -AllocationMethod Static -Sku Standard

# Create Load Balancer frontend, backend pool, probe, and rule
Write-Host "Configuring Standard Load Balancer $LBName..."
$frontendIP = New-AzLoadBalancerFrontendIpConfig -Name "LB-FrontEnd" -PublicIpAddress $pip
$backendPool = New-AzLoadBalancerBackendAddressPoolConfig -Name "LB-BackEndPool"
$probe = New-AzLoadBalancerProbeConfig -Name "http-probe" -Protocol Tcp -Port 80 -IntervalInSeconds 15 -ProbeCount 2
$rule = New-AzLoadBalancerRuleConfig -Name "http-rule" -FrontendIpConfiguration $frontendIP -BackendAddressPool $backendPool -Probe $probe -Protocol Tcp -FrontendPort 80 -BackendPort 80 -IdleTimeoutInMinutes 4

$lb = New-AzLoadBalancer -ResourceGroupName $ResourceGroupName -Name $LBName -Location $Location -FrontendIpConfiguration $frontendIP -BackendAddressPool $backendPool -Probe $probe -LoadBalancingRule $rule -Sku Standard

# Prepare subnet reference and backend pool id
$vnet = Get-AzVirtualNetwork -Name $VNetName -ResourceGroupName $ResourceGroupName
$subnet = $vnet.Subnets | Where-Object { $_.Name -eq $SubnetName }
$backendPoolId = ($lb.BackendAddressPools | Where-Object { $_.Name -eq "LB-BackEndPool" }).Id

# Create two NICs and two VMs and add NICs to LB backend pool
$vmNames = @("vm1","vm2")
$createdVMs = @()
for ($i = 0; $i -lt $vmNames.Count; $i++) {
    $vmName = $vmNames[$i]
    $nicName = "$vmName-nic"
    Write-Host "Creating NIC $nicName and attaching to LB backend pool..."
    $ipConfig = New-AzNetworkInterfaceIpConfig -Name "ipconfig1" -Subnet $subnet -LoadBalancerBackendAddressPoolId $backendPoolId -PrivateIpAddressVersion IPv4
    $nic = New-AzNetworkInterface -Name $nicName -ResourceGroupName $ResourceGroupName -Location $Location -IpConfiguration $ipConfig -NetworkSecurityGroup $nsg

    # Create VM configuration
    Write-Host "Creating VM $vmName..."
    $vmConfig = New-AzVMConfig -VMName $vmName -VMSize $VMSize |
        Set-AzVMOperatingSystem -Linux -ComputerName $vmName -Credential $cred -DisablePasswordAuthentication $false |
        Set-AzVMSourceImage -PublisherName $ImagePublisher -Offer $ImageOffer -Skus $ImageSku -Version "latest" |
        Add-AzVMNetworkInterface -Id $nic.Id

    # Create VM
    $vm = New-AzVM -ResourceGroupName $ResourceGroupName -Location $Location -VM $vmConfig -AsJob
    $createdVMs += $vmName
}

Write-Host "VM creation started (jobs). Waiting for VM provisioning to finish..."
# Wait for VM provisioning to complete (simple polling)
foreach ($vmName in $createdVMs) {
    Write-Host "Waiting for $vmName to be provisioned..."
    $finished = $false
    while (-not $finished) {
        Start-Sleep -Seconds 10
        $instanceView = Get-AzVM -ResourceGroupName $ResourceGroupName -Name $vmName -Status -ErrorAction SilentlyContinue
        if ($instanceView -and $instanceView.Statuses.DisplayStatus -join "|" -match "Provisioning succeeded") { $finished = $true }
    }
    Write-Host "$vmName provisioned."
}

# Prepare Custom Script extension payload to download README* and *.gitignore files
# The script will:
#  - If GitHubRepo is empty, skip download
#  - If GitHubPAT provided, use GitHub API to list repository tree and download matching files
#  - Else, assume the repo is public and attempt raw.githubusercontent.com downloads for common README locations and root .gitignore
if ([string]::IsNullOrWhiteSpace($GitHubRepo)) {
    Write-Host "No GitHubRepo provided — skipping download of README and .gitignore files."
    return
}

# Build extension script (bash) to run on each Linux VM
$bashScript = @"
#!/bin/bash
set -e
OUTDIR=/home/$AdminUsername/repo-files
mkdir -p \$OUTDIR
chown $AdminUsername:$AdminUsername \$OUTDIR

REPO='$GitHubRepo'
BRANCH='$GitHubBranch'
PAT='$GitHubPAT'

# Helper to download a file via raw URL
download_raw() {
  local path="\$1"
  echo "Attempting to download raw file: \$path"
  rawurl="https://raw.githubusercontent.com/\$REPO/\$BRANCH/\$path"
  if [ -n "\$PAT" ]; then
    # Use API to get content (base64)
    apiurl="https://api.github.com/repos/\$REPO/contents/\$path?ref=\$BRANCH"
    echo "Using API to fetch \$path"
    curl -s -H "Authorization: token \$PAT" -H 'Accept: application/vnd.github.v3.raw' "\$apiurl" -o "\$OUTDIR/\$(basename \$path)"
  else
    curl -fsSL "\$rawurl" -o "\$OUTDIR/\$(basename \$path)" || echo "Failed to download \$rawurl"
  fi
}

# If PAT provided, enumerate repository tree and fetch README* and *.gitignore files
if [ -n "\$PAT" ]; then
  echo "Using GitHub API to enumerate files for repo \$REPO..."
  api_tree="https://api.github.com/repos/\$REPO/git/trees/\$BRANCH?recursive=1"
  curl -s -H "Authorization: token \$PAT" "\$api_tree" | \
    jq -r '.tree[] | select(.type=="blob") | .path' | \
    egrep -i '(^|/)(readme([^/]*)$|\\.gitignore$)' | while read -r path; do
      echo "Downloading: \$path"
      download_raw "\$path"
  done
else
  # Try common locations for README files and root .gitignore (public repo)
  echo "No PAT provided: attempting raw.githubusercontent.com downloads..."
  candidates=("README.md" "README" "README.txt" ".gitignore")
  for c in "\${candidates[@]}"; do
    download_raw "\$c"
  done
  # Also try README in docs/ and other common folders
  moreCandidates=("docs/README.md" "docs/README" "src/README.md" "README.MD")
  for c in "\${moreCandidates[@]}"; do
    download_raw "\$c"
  done
fi

# Fix permissions
chown -R $AdminUsername:$AdminUsername \$OUTDIR
echo "Download complete. Files saved to \$OUTDIR"
"@

# For each VM, apply Custom Script Extension to run the bashScript
foreach ($vmName in $createdVMs) {
    Write-Host "Installing Custom Script Extension on $vmName to download repo files..."
    $scriptBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($bashScript))
    # Use the CustomScriptExtension to run the inline bash (we echo the script to a file then execute)
    $command = @"
bash -c 'echo $scriptBase64 | base64 --decode > /tmp/fetch_repo_files.sh && chmod +x /tmp/fetch_repo_files.sh && /tmp/fetch_repo_files.sh'
"@
    Set-AzVMExtension -ResourceGroupName $ResourceGroupName -VMName $vmName -Name "fetchRepoFiles" -Publisher "Microsoft.Azure.Extensions" -ExtensionType "CustomScript" -TypeHandlerVersion "2.1" -Settings @{ "commandToExecute" = $command } -Location $Location | Out-Null
    Write-Host "Extension applied to $vmName."
}

# Final output: Load Balancer public IP
$lbPip = Get-AzPublicIpAddress -ResourceGroupName $ResourceGroupName -Name "$LBName-pip"
Write-Host "Deployment complete."
Write-Host "Load Balancer public IP:" $lbPip.IpAddress
Write-Host "Backend VMs:" ($createdVMs -join ", ")
Write-Host "On each VM, repository files (README* and *.gitignore) will be in /home/$AdminUsername/repo-files (if found)."