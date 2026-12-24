[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MigrationLogsPath,
    [string]$ApiEndpoint,
    [string]$ApiKey,
    [string]$HuduBaseUrl,
    [string]$ITGlueBaseUrl,
    [string]$ReportOutputPath,
    [switch]$LocalOnly
)

. "$PSScriptRoot\..\ITGlueAccessReport.ps1"
. "$PSScriptRoot\..\MigrationReports.ps1"

$accessReportTitle = 'ITGlue Access Restrictions Report'
$accessReportIssues = [System.Collections.Generic.List[string]]::new()
$accessReportSources = [System.Collections.Generic.List[object]]::new()
$accessReportCompanyMap = @{}
$accessReportMatchesByType = @{}
$accessReportOutputPath = if ($ReportOutputPath) { $ReportOutputPath } else { $MigrationLogsPath }
if (-not (Test-Path -LiteralPath $accessReportOutputPath -PathType Container)) {
    $null = New-Item -Path $accessReportOutputPath -ItemType Directory -Force
}
$accessReportCompanies = Get-Variable -Name MatchedCompanies -ValueOnly -ErrorAction Ignore
if ($null -eq $accessReportCompanies -and (Test-Path -LiteralPath (Join-Path $MigrationLogsPath 'Companies.json'))) {
    try { $accessReportCompanies = Get-Content -LiteralPath (Join-Path $MigrationLogsPath 'Companies.json') -Raw | ConvertFrom-Json -Depth 100 }
    catch { $accessReportIssues.Add('Could not read saved company mappings.') }
}
foreach ($company in $accessReportCompanies) { $accessReportCompanyMap[[string](Get-ITGlueAccessProperty $company 'ITGID')] = $company }

# Prefer the responses already retrieved for relations; read their saved envelopes
# when this job is rerun in a session without the in-memory Fresh* variables.
$accessReportTypes = @(
    @{ Type='Passwords'; Matched='MatchedPasswords'; Fresh='FreshPasswords'; Cache='Passwords'; File='Passwords.json' }
    @{ Type='Flexible assets'; Matched='MatchedAssets'; Fresh='FreshITGAssets'; Cache='Assets'; File='Assets.json' }
    @{ Type='Configurations'; Matched='MatchedConfigurations'; Fresh='FreshConfigurations'; Cache='Configs'; File='Configurations.json' }
    @{ Type='Contacts'; Matched='MatchedContacts'; Fresh='FreshContacts'; Cache='Contacts'; File='Contacts.json' }
    @{ Type='Locations'; Matched='MatchedLocations'; Fresh='FreshLocations'; Cache='Locations'; File='Locations.json' }
    @{ Type='Documents'; Matched='MatchedArticles'; Fresh='FreshDocuments'; Cache='Articles'; File='Articles.json' }
    @{ Type='Password folders'; Matched='MatchedPasswordFolders'; File='created-passwordfolders.json' }
    @{ Type='Checklists'; Matched='MatchedChecklists'; File='Checklists.json' }
)
foreach ($type in $accessReportTypes) {
    $matches = Get-Variable -Name $type.Matched -ValueOnly -ErrorAction Ignore
    $matchesPath = Join-Path $MigrationLogsPath $type.File
    if ($null -eq $matches -and (Test-Path -LiteralPath $matchesPath -PathType Leaf)) {
        try { $matches = Get-Content -LiteralPath $matchesPath -Raw | ConvertFrom-Json -Depth 100 }
        catch { $accessReportIssues.Add("Could not read saved $($type.Type) migration items.") }
    }
    $accessReportMatchesByType[$type.Type] = @($matches)
    $responses = @{}
    if ($type.ContainsKey('Fresh')) {
        $fresh = Get-Variable -Name $type.Fresh -ValueOnly -ErrorAction Ignore
        $cachePath = Join-Path $MigrationLogsPath "RelationsPreload-$($type.Cache).json"
        if ($null -eq $fresh -and (Test-Path -LiteralPath $cachePath -PathType Leaf)) {
            try { $fresh = Get-Content -LiteralPath $cachePath -Raw | ConvertFrom-Json -Depth 100 }
            catch { $accessReportIssues.Add("Could not read $($type.Cache) relation metadata; using saved migration items where available.") }
        }
        foreach ($response in $fresh) {
            $id = [string](Get-ITGlueAccessProperty (Get-ITGlueAccessProperty $response 'data') 'id')
            if ($id) { $responses[$id] = $response }
        }
    }
    foreach ($match in $matches) {
        if ($null -eq $match) { continue }
        $source = Get-ITGlueAccessProperty $match 'ITGObject'
        if ($type.Type -eq 'Password folders') {
            $folder = Get-ITGlueAccessProperty $match 'ITGPasswordFolder'
            $source = Get-ITGlueAccessProperty $folder 'ITGObject'
            if (-not $source) { $source = $folder }
        }
        if (-not $source) { $source = $match }
        $id = [string](Get-ITGlueAccessProperty $source 'id')
        if (-not $id) { $id = [string](Get-ITGlueAccessProperty $match 'ITGID') }
        if (-not $id) { continue }
        $itemType = $type.Type
        if ($itemType -eq 'Checklists' -and (Get-ITGlueAccessProperty $match 'IsTemplate') -eq $true) { $itemType = 'Checklist templates' }
        $accessReportSources.Add([pscustomobject]@{ Type=$itemType; Id=$id; Item=$source; Match=$match; Response=$responses[$id] })
    }
}
# Include fetched ancestor/unused password folders as well: their restrictions can
# matter even when no Hudu folder was created for them.
$accessReportFolders = Get-Variable -Name ITGPasswordFolders -ValueOnly -ErrorAction Ignore
if ($accessReportFolders -is [System.Collections.IDictionary]) {
    foreach ($folderList in $accessReportFolders.Values) {
        foreach ($folder in $folderList) {
            $source = Get-ITGlueAccessProperty $folder 'ITGObject'
            if (-not $source) { $source = $folder }
            $accessReportSources.Add([pscustomobject]@{ Type='Password folders'; Id=[string](Get-ITGlueAccessProperty $source 'id'); Item=$source; Match=$folder; Response=$null })
        }
    }
}

$accessReportEmbeddedPasswords = Get-Variable -Name MatchedAssetPasswords -ValueOnly -ErrorAction Ignore
$embeddedPasswordsPath = Join-Path $MigrationLogsPath 'AssetPasswords.json'
if ($null -eq $accessReportEmbeddedPasswords -and (Test-Path -LiteralPath $embeddedPasswordsPath -PathType Leaf)) {
    try { $accessReportEmbeddedPasswords = Get-Content -LiteralPath $embeddedPasswordsPath -Raw | ConvertFrom-Json -Depth 100 }
    catch { $accessReportIssues.Add('Could not read saved embedded password mappings.') }
}
$accessReportEmbeddedMap = @{}
foreach ($embedded in $accessReportEmbeddedPasswords) {
    $embeddedHuduId = Get-ITGlueAccessProperty $embedded 'HuduID'
    if ((Get-ITGlueAccessProperty $embedded 'Imported') -eq 'Into Asset' -and $embeddedHuduId) {
        $accessReportEmbeddedMap[[string](Get-ITGlueAccessProperty $embedded 'ITGID')] = [string]$embeddedHuduId
    }
}
$accessReportHuduAssetMap = @{}
foreach ($asset in $accessReportMatchesByType['Flexible assets']) {
    $assetHuduId = (Get-ITGlueAccessProperty $asset 'HuduID') ?? (Get-ITGlueAccessProperty (Get-ITGlueAccessProperty $asset 'HuduObject') 'id')
    if ($asset -and $assetHuduId) { $accessReportHuduAssetMap[[string]$assetHuduId] = $asset }
}

$accessReportSeen = @{}
$accessReportRows = @(
    foreach ($entry in $accessReportSources) {
        $key = "$($entry.Type)/$($entry.Id)"
        if (-not $entry.Id -or $accessReportSeen.ContainsKey($key)) { continue }
        $accessReportSeen[$key] = $true
        $source = $entry.Item
        $snapshot = Get-ITGlueAccessSnapshot -Item $source
        if ($entry.Response) {
            $source = Get-ITGlueAccessProperty $entry.Response 'data'
            $included = Get-ITGlueAccessProperty $entry.Response 'included'
            $freshSnapshot = Get-ITGlueAccessSnapshot -Item $source -Included @($included)
            if ($freshSnapshot.Status -eq 'Complete' -or $snapshot.Status -ne 'Complete') { $snapshot = $freshSnapshot }
        }
        $attributes = Get-ITGlueAccessProperty $source 'attributes'
        $restricted = ConvertTo-ITGlueAccessBoolean (Get-ITGlueAccessProperty $attributes 'restricted')
        if ($null -eq $restricted) { $restricted = $snapshot.Restricted }
        $orgId = [string](Get-ITGlueAccessProperty $attributes 'organization-id')
        $company = $accessReportCompanyMap[$orgId]
        if (-not $company) { $company = Get-ITGlueAccessProperty $entry.Match 'Company' }
        $companyName = [string](Get-ITGlueAccessProperty $attributes 'organization-name')
        if (-not $companyName) { $companyName = [string](Get-ITGlueAccessProperty $company 'CompanyName') }
        if (-not $companyName) { $companyName = [string](Get-ITGlueAccessProperty $entry.Match 'CompanyName') }
        $name = [string](Get-ITGlueAccessProperty $attributes 'name')
        if (-not $name) { $name = [string](Get-ITGlueAccessProperty $entry.Match 'Name') }
        $hudu = Get-ITGlueAccessProperty $entry.Match 'HuduObject'
        foreach ($property in 'HuduPasswordFolder', 'HuduProcedureRun', 'HuduProcedure') {
            if (-not $hudu) { $hudu = Get-ITGlueAccessProperty $entry.Match $property }
        }
        $huduTargetType = $entry.Type
        if ($entry.Type -eq 'Passwords' -and -not $hudu -and $accessReportEmbeddedMap.ContainsKey($entry.Id)) {
            $parent = $accessReportHuduAssetMap[$accessReportEmbeddedMap[$entry.Id]]
            $parentOrg = Get-ITGlueAccessProperty (Get-ITGlueAccessProperty (Get-ITGlueAccessProperty $parent 'ITGObject') 'attributes') 'organization-id'
            if ($parent -and [string]$parentOrg -eq $orgId) {
                $hudu = Get-ITGlueAccessProperty $parent 'HuduObject'
                $huduTargetType = 'Asset password field'
            }
        }
        $itgUrl = [string](Get-ITGlueAccessProperty $attributes 'resource-url')
        $locator = [string](Get-ITGlueAccessProperty $entry.Match 'ITGLocator')
        if (-not $itgUrl -and $locator -and $ITGlueBaseUrl) { $itgUrl = "$($ITGlueBaseUrl.TrimEnd('/'))/$($locator.TrimStart('/'))" }
        [pscustomobject]@{
            ItemType=$entry.Type; ITGlueID=$entry.Id; ItemName=$name; CompanyName=$companyName; OrganizationID=$orgId
            Restricted=$restricted; Users=@($snapshot.Users); Groups=@($snapshot.Groups)
            UserListAvailable=$snapshot.UserListAvailable; GroupListAvailable=$snapshot.GroupListAvailable
            AccessStatus=$snapshot.Status; UnresolvedAccessCount=$snapshot.UnresolvedAccessCount
            UnresolvedUserAccessCount=(Get-ITGlueAccessProperty $snapshot 'UnresolvedUserAccessCount') ?? $snapshot.UnresolvedAccessCount
            UnresolvedGroupAccessCount=(Get-ITGlueAccessProperty $snapshot 'UnresolvedGroupAccessCount') ?? $snapshot.UnresolvedAccessCount
            HuduID=[string](Get-ITGlueAccessProperty $hudu 'id'); HuduUrl=[string](Get-ITGlueAccessProperty $hudu 'url'); ITGlueUrl=$itgUrl; HuduTargetType=$huduTargetType
        }
    }
) | Sort-Object CompanyName, ItemType, ItemName, ITGlueID
$accessReportRows = @($accessReportRows)
$accessReportDirectory = Get-ITGlueAccessDirectory -MigrationLogs $MigrationLogsPath -ApiEndpoint $ApiEndpoint -ApiKey $ApiKey
foreach ($issue in $accessReportDirectory.Issues) { $accessReportIssues.Add($issue) }
$accessReport = [pscustomobject]@{
    Title=$accessReportTitle; GeneratedAt=[datetime]::UtcNow.ToString('o')
    Items=$accessReportRows; Directory=$accessReportDirectory; Issues=@($accessReportIssues.ToArray())
}
$accessReportHtml = New-ITGlueAccessReportHtml -Rows $accessReportRows -Directory $accessReportDirectory -Issues $accessReport.Issues -HuduBaseUrl $HuduBaseUrl
ConvertTo-Json -InputObject $accessReport -Depth 30 | Out-File -LiteralPath (Join-Path $accessReportOutputPath 'ITGlueAccessReport.json') -Encoding utf8
$accessReportHtml | Out-File -LiteralPath (Join-Path $accessReportOutputPath 'ITGlueAccessReport.html') -Encoding utf8
$accessReportCsvRows = @(ConvertTo-ITGlueAccessReportCsvRows -Rows $accessReportRows -Directory $accessReportDirectory -Issues $accessReport.Issues -HuduBaseUrl $HuduBaseUrl)
Export-MigrationReportCsv -Rows $accessReportCsvRows -Path (Join-Path $accessReportOutputPath 'ITGlueAccessReport.csv') -Columns @(
    'RecordType', 'CompanyName', 'ItemType', 'ItemName', 'ITGlueID', 'HuduID', 'HuduUrl', 'ITGlueUrl', 'HuduTargetType',
    'Restricted', 'AccessStatus', 'Users', 'Groups', 'UserListAvailable', 'GroupListAvailable',
    'UnresolvedAccessCount', 'UnresolvedUserAccessCount', 'UnresolvedGroupAccessCount',
    'PrincipalID', 'PrincipalName', 'Email', 'Role', 'AllOrganizations', 'Members', 'Organizations', 'UsersAvailable', 'OrganizationsAvailable', 'Issue'
)

if ($LocalOnly) {
    Write-Host "Saved local ITGlue access report to $accessReportOutputPath" -ForegroundColor Cyan
    return
}

Publish-HuduMigrationReportSet -HuduBaseUrl $HuduBaseUrl -Reports @([pscustomobject]@{
    Title=$accessReportTitle
    HtmlPath=(Join-Path $accessReportOutputPath 'ITGlueAccessReport.html')
    CsvPath=(Join-Path $accessReportOutputPath 'ITGlueAccessReport.csv')
})
