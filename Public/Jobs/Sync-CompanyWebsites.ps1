[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MigrationLogsPath,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$CompanyMappings,
    [object[]]$WebsiteMappings = @(),
    [bool]$CreateMissingWebsites = $true,
    [bool]$DisableWebsiteMonitoring = $true
)

. "$PSScriptRoot/../CompanyWebsites.ps1"

$CompanyWebsiteSyncResults = @()
$companyWebsiteScope = @{}
foreach ($mapping in $CompanyMappings) {
    $id = [string](Get-HuduCompanyProperty $mapping 'HuduID')
    if ($id -match '^\d+$' -and [long]$id -gt 0) { $companyWebsiteScope[$id] = $mapping }
}
if ($companyWebsiteScope.Count -eq 0) { return }

try {
    # Refresh destination data on normal and resumed runs. Saved company mappings
    # can predate a homepage entered by a user, or a previously created website.
    $HuduCompanies = @(Expand-HuduCompanyWebsiteResponse -Response (Get-HuduCompanies -ErrorAction Stop) -Resource company)
    $HuduWebsites = @(Expand-HuduCompanyWebsiteResponse -Response (Get-HuduWebsites -ErrorAction Stop) -Resource website)
    $companyWebsiteCurrent = @{}
    foreach ($company in $HuduCompanies) { $companyWebsiteCurrent[[string](Get-HuduCompanyProperty $company 'id')] = $company }
    $companyWebsiteScopedCompanies = @(foreach ($id in $companyWebsiteScope.Keys) {
        if ($companyWebsiteCurrent.ContainsKey($id)) { $companyWebsiteCurrent[$id] }
    })
    $companyWebsiteSuffixRules = Import-HuduWebsiteSuffixRules
    $companyWebsiteSourceAddresses = Get-HuduCompanyITGlueWebsiteAddresses -CompanyMappings $CompanyMappings -WebsiteMappings $WebsiteMappings -SuffixRules $companyWebsiteSuffixRules
    $CompanyWebsiteSyncResults = @(Sync-HuduCompanyWebsites -Companies $companyWebsiteScopedCompanies -Websites $HuduWebsites `
        -SuffixRules $companyWebsiteSuffixRules -ITGlueWebsiteAddressesByCompany $companyWebsiteSourceAddresses -CreateMissingWebsites $CreateMissingWebsites -DisableWebsiteMonitoring $DisableWebsiteMonitoring)
    foreach ($id in $companyWebsiteScope.Keys) {
        if (-not $companyWebsiteCurrent.ContainsKey($id)) {
            $CompanyWebsiteSyncResults += New-HuduCompanyWebsiteSyncResult -Company @{id=$id;name=(Get-HuduCompanyProperty $companyWebsiteScope[$id] 'CompanyName')} -Status Failed -Reason 'The mapped company was not returned by Hudu; its saved website was not used.'
        }
    }
    foreach ($mapping in $CompanyMappings) {
        $id = [string](Get-HuduCompanyProperty $mapping 'HuduID')
        if (-not $companyWebsiteCurrent.ContainsKey($id)) { continue }
        if ($mapping -is [Collections.IDictionary]) { $mapping['HuduCompanyObject'] = $companyWebsiteCurrent[$id] }
        else { $mapping | Add-Member -NotePropertyName HuduCompanyObject -NotePropertyValue $companyWebsiteCurrent[$id] -Force }
    }
    foreach ($result in $CompanyWebsiteSyncResults) {
        if ($result.CreatedWebsite) { $HuduWebsites += $result.CreatedWebsite }
    }
} catch {
    $CompanyWebsiteSyncResults = @(New-HuduCompanyWebsiteSyncResult -Company @{id=0;name='Company website reconciliation'} -Status Failed -Reason "Could not reconcile company websites: $($_.Exception.Message)")
}

# Replace this phase's review entries on resume, preserving other manual actions.
$companyWebsiteExistingActions = Get-Variable -Name ManualActions -ValueOnly -ErrorAction Ignore
$ManualActions = [Collections.ArrayList]@($companyWebsiteExistingActions | Where-Object {
    $null -ne $_ -and (Get-HuduCompanyProperty $_ 'ManualActionKey') -notlike 'CompanyWebsiteSync:*'
})
foreach ($result in $CompanyWebsiteSyncResults) {
    if ($result.Status -notin 'Review', 'Failed') { continue }
    Write-Warning "$($result.CompanyName): $($result.Reason)"
    $mapping = $companyWebsiteScope[[string]$result.CompanyID]
    $source = Get-HuduCompanyProperty (Get-HuduCompanyProperty $mapping 'ITGCompanyObject') 'attributes'
    $null = $ManualActions.Add([pscustomobject]@{
        ManualActionKey="CompanyWebsiteSync:$($result.CompanyID)"; Type='Company - Website'; Document_Name=$result.CompanyName
        Company_Name=$result.CompanyName; HuduID=$result.CompanyID; Field_Name='Website'; Notes=$result.Reason
        Action='Review the company website field and its Websites collection in Hudu.'; Data=($result.Candidates -join '; ')
        Hudu_URL=(Get-HuduCompanyProperty $result.Company 'url'); ITG_URL=(Get-HuduCompanyProperty $source 'resource-url')
    })
}
$CompanyWebsiteSyncResults | Select-Object CompanyID, CompanyName, Status, Website, Reason, Candidates, ITGlueDomainID, ITGlueOrganizationID, @{Name='CreatedWebsiteID';Expression={ Get-HuduCompanyProperty $_.CreatedWebsite 'id' }} |
    ConvertTo-Json -Depth 10 -AsArray | Set-Content -LiteralPath (Join-Path $MigrationLogsPath 'CompanyWebsiteSync.json') -Encoding utf8 -ErrorAction Stop
ConvertTo-Json -InputObject @($ManualActions) -Depth 100 | Set-Content -LiteralPath (Join-Path $MigrationLogsPath 'ManualActions.json') -Encoding utf8 -ErrorAction Stop
Write-Host "Company websites: $(@($CompanyWebsiteSyncResults | Where-Object Status -eq UpdatedCompany).Count) homepage(s) filled; $(@($CompanyWebsiteSyncResults | Where-Object Status -eq CreatedWebsite).Count) website record(s) created; $(@($CompanyWebsiteSyncResults | Where-Object { $_.Status -in 'Review', 'Failed' }).Count) item(s) need review." -ForegroundColor Cyan
