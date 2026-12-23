[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MigrationLogsPath,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$CompanyMappings,
    [object[]]$WebsiteMappings = @(),
    [bool]$CreateMissingWebsites = $true,
    [bool]$DisableWebsiteMonitoring = $false
)

. "$PSScriptRoot/../CompanyWebsites.ps1"

$CompanyWebsiteSyncResults = @()
$companyWebsiteScope = @{}
foreach ($mapping in $CompanyMappings) {
    $id = [string](Get-HuduCompanyProperty $mapping 'HuduID')
    if ($id -match '^\d+$' -and [long]$id -gt 0) { $companyWebsiteScope[$id] = $mapping }
}
# Website enrichment is optional. Clear its older review entries on resume,
# preserving manual actions for migration data that actually needs attention.
$companyWebsiteExistingActions = Get-Variable -Name ManualActions -ValueOnly -ErrorAction Ignore
$ManualActions = [Collections.ArrayList]@($companyWebsiteExistingActions | Where-Object {
    $null -ne $_ -and (Get-HuduCompanyProperty $_ 'ManualActionKey') -notlike 'CompanyWebsiteSync:*'
})
$companyWebsiteManualActionsPath = Join-Path $MigrationLogsPath 'ManualActions.json'
if (Test-Path -LiteralPath $companyWebsiteManualActionsPath -PathType Leaf) {
    # On a cold resume the caller may not have loaded other stages' actions yet.
    # Clean the saved snapshot independently so those actions are preserved.
    try {
        $companyWebsiteSavedActions = @(Get-Content -LiteralPath $companyWebsiteManualActionsPath -Raw -ErrorAction Stop | ConvertFrom-Json -Depth 100)
        $companyWebsiteRetainedActions = @($companyWebsiteSavedActions | Where-Object {
            $null -ne $_ -and (Get-HuduCompanyProperty $_ 'ManualActionKey') -notlike 'CompanyWebsiteSync:*'
        })
        if ($companyWebsiteRetainedActions.Count -ne $companyWebsiteSavedActions.Count) {
            ConvertTo-Json -InputObject $companyWebsiteRetainedActions -Depth 100 | Set-Content -LiteralPath $companyWebsiteManualActionsPath -Encoding utf8 -ErrorAction Stop
        }
    } catch { Write-Warning "Could not clear older website-enrichment manual actions from the saved snapshot: $($_.Exception.Message)" }
} else {
    ConvertTo-Json -InputObject @($ManualActions) -Depth 100 | Set-Content -LiteralPath $companyWebsiteManualActionsPath -Encoding utf8 -ErrorAction Stop
}
if ($companyWebsiteScope.Count -eq 0) { return }

try {
    # Refresh destination data on normal and resumed runs. Saved company mappings
    # can predate a homepage entered by a user, or a previously created website.
    $HuduCompanies = @(Expand-HuduCompanyWebsiteResponse -Response (Get-HuduCompanies -ErrorAction Stop) -Resource company)
    $companyWebsiteReadErrors = @()
    $HuduWebsites = @(Expand-HuduCompanyWebsiteResponse -Response (Get-HuduWebsites -ErrorAction Stop -ErrorVariable companyWebsiteReadErrors) -Resource website)
    # HuduAPI can catch a failed page internally and return an empty/partial list.
    if ($companyWebsiteReadErrors.Count) { throw 'Hudu could not verify the complete website collection; optional reconciliation was skipped.' }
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

foreach ($result in $CompanyWebsiteSyncResults) {
    if ($result.Status -eq 'Failed') { Write-Warning "$($result.CompanyName): $($result.Reason)" }
}
$CompanyWebsiteSyncResults | Select-Object CompanyID, CompanyName, Status, Website, Reason, Candidates, ITGlueDomainID, ITGlueOrganizationID, @{Name='CreatedWebsiteID';Expression={ Get-HuduCompanyProperty $_.CreatedWebsite 'id' }} |
    ConvertTo-Json -Depth 10 -AsArray | Set-Content -LiteralPath (Join-Path $MigrationLogsPath 'CompanyWebsiteSync.json') -Encoding utf8 -ErrorAction Stop
Write-Host "Company websites: $(@($CompanyWebsiteSyncResults | Where-Object Status -eq UpdatedCompany).Count) homepage(s) filled; $(@($CompanyWebsiteSyncResults | Where-Object Status -eq CreatedWebsite).Count) website record(s) created." -ForegroundColor Cyan
