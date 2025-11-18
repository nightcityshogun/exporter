# EntraBackup.ps1
# Backup Entra ID configuration and optionally specific object types, then upload to Blob

[CmdletBinding()]
param(
    # What to export from Entra: 'All' (default) or any combination like "Config","Users","Applications",...
    [string[]]$EntraType = @('All'),

    # Optional: Graph access token (for Azure DevOps workload identity)
    [string]$GraphAccessToken,

    # Tenant and app settings (used for Automation / SP+cert auth)
    [string]$TenantId              = 'bea5fdc5-1115-4663-b801-403359fb0561',
    [string]$ApplicationId         = 'f64f5e0d-6943-44ff-a07a-e7de2c9ee03b',
    [string]$CertificateThumbprint = '4FB92AC4B27D1153ECEF2BFAFAF6796DD7F1187F',

    # Export / storage settings
    [string]$ExportRoot        = "$env:TEMP\EntraExport",
    [string]$FilePrefix        = 'EntraExport',
    [string]$StorageAccount    = 'm365dscsa1',
    [string]$ContainerName     = 'm365dsc'
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------
# Detect environment
# ---------------------------------------------------------------------
$inAzureAutomation = [bool]$env:AUTOMATION_JOB_ID -or [bool]$env:AzureWebJobsStorage
$inAzDevOps        = [bool]$env:TF_BUILD          # true in Azure DevOps pipeline jobs

# ---------------------------------------------------------------------
# Ensure modules
#   - In CI/Automation: assume modules already installed, just Import-Module
#   - Locally: install missing ones in CurrentUser scope
# ---------------------------------------------------------------------
$moduleNames = @(
    'Az.Accounts',
    'Az.Storage',
    'Microsoft.Graph.Authentication',
    'EntraExporter'
)

foreach ($name in $moduleNames) {
    if (-not (Get-Module -ListAvailable -Name $name)) {
        if (-not ($inAzureAutomation -or $inAzDevOps)) {
            # Local run: install missing modules
            Write-Host "Installing module $name in CurrentUser scope..."
            Install-Module -Name $name -Scope CurrentUser -Force -AllowClobber
        }
    }

    Import-Module $name -ErrorAction Stop | Out-Null
}

# ---------------------------------------------------------------------
# Prepare export paths
# ---------------------------------------------------------------------
if (-not (Test-Path $ExportRoot)) {
    New-Item -ItemType Directory -Path $ExportRoot | Out-Null
}

$DateStamp    = Get-Date -Format 'yyyyMMdd'
$ExportFolder = Join-Path $ExportRoot "$FilePrefix-$DateStamp"
$ZipFileName  = "$FilePrefix-$DateStamp.zip"
$ZipFilePath  = Join-Path $ExportRoot $ZipFileName

if (Test-Path $ExportFolder) { Remove-Item $ExportFolder -Recurse -Force }
if (Test-Path $ZipFilePath)  { Remove-Item $ZipFilePath -Force }

New-Item -ItemType Directory -Path $ExportFolder | Out-Null

# ---------------------------------------------------------------------
# Authentication
#   1) If GraphAccessToken is supplied  -> DevOps pipeline (workload identity)
#   2) Else if Azure Automation        -> SP + cert
#   3) Else                            -> Local interactive (Connect-EntraExporter)
# ---------------------------------------------------------------------
if ($GraphAccessToken) {
    Write-Host "Using Graph access token (DevOps / workload identity)..."
    Connect-MgGraph -AccessToken $GraphAccessToken -NoWelcome | Out-Null
}
elseif ($inAzureAutomation) {
    Write-Host "Using Service Principal + certificate (Azure Automation)..."

    Connect-AzAccount `
        -ServicePrincipal `
        -ApplicationId         $ApplicationId `
        -TenantId              $TenantId `
        -CertificateThumbprint $CertificateThumbprint `
        | Out-Null

    Connect-MgGraph `
        -ClientId              $ApplicationId `
        -TenantId              $TenantId `
        -CertificateThumbprint $CertificateThumbprint `
        -NoWelcome `
        | Out-Null
}
else {
    Write-Host "Local interactive run – Connect-EntraExporter will prompt if needed..."
    Connect-EntraExporter -TenantId $TenantId
}

# ---------------------------------------------------------------------
# Run Entra Exporter
# ---------------------------------------------------------------------
Write-Host "Starting Entra export to $ExportFolder ..."

if (($EntraType -contains 'All') -or ($EntraType.Count -eq 0)) {
    Export-Entra -Path $ExportFolder -All
}
else {
    Export-Entra -Path $ExportFolder -Type $EntraType
}

# ---------------------------------------------------------------------
# Zip export
# ---------------------------------------------------------------------
Add-Type -AssemblyName System.IO.Compression.FileSystem

[System.IO.Compression.ZipFile]::CreateFromDirectory(
    $ExportFolder,
    $ZipFilePath
)

if (-not (Test-Path $ZipFilePath)) {
    throw "Export ZIP file not found: $ZipFilePath"
}

# ---------------------------------------------------------------------
# Upload ZIP to Blob storage
#   - In Azure DevOps: run script inside AzurePowerShell@5 so Az context already exists
#   - In Automation: Connect-AzAccount already done above
# ---------------------------------------------------------------------
$BlobName = Split-Path $ZipFilePath -Leaf

$ctx = New-AzStorageContext `
    -StorageAccountName $StorageAccount `
    -UseConnectedAccount

Set-AzStorageBlobContent `
    -File      $ZipFilePath `
    -Container $ContainerName `
    -Blob      $BlobName `
    -Context   $ctx `
    -Force `
    | Out-Null

Write-Output "Entra export uploaded to blob: https://$StorageAccount.blob.core.windows.net/$ContainerName/$BlobName"
