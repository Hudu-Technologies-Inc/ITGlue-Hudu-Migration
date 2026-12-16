[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MigrationLogsPath,
    [string]$ApiEndpoint,
    [string]$ApiKey,
    [string]$HuduBaseUrl,
    [string]$ITGlueBaseUrl
)

. "$PSScriptRoot\..\ITGlueAccessReport.ps1"

$accessReportTitle = 'ITGlue Access Restrictions Report'
$accessReportIssues = [System.Collections.Generic.List[string]]::new()
$accessReportSources = [System.Collections.Generic.List[object]]::new()
$accessReportCompanyMap = @{}
$accessReportCompanies = Get-Variable -Name MatchedCompanies -ValueOnly -ErrorAction Ignore
foreach ($company in $accessReportCompanies) { $accessReportCompanyMap[[string](Get-ITGlueAccessProperty $company 'ITGID')] = $company }

# Prefer the responses already retrieved for relations; read their saved envelopes
# when this job is rerun in a session without the in-memory Fresh* variables.
$accessReportTypes = @(
    @{ Type='Passwords'; Matched='MatchedPasswords'; Fresh='FreshPasswords'; Cache='Passwords' }
    @{ Type='Flexible assets'; Matched='MatchedAssets'; Fresh='FreshITGAssets'; Cache='Assets' }
    @{ Type='Configurations'; Matched='MatchedConfigurations'; Fresh='FreshConfigurations'; Cache='Configs' }
    @{ Type='Contacts'; Matched='MatchedContacts'; Fresh='FreshContacts'; Cache='Contacts' }
    @{ Type='Locations'; Matched='MatchedLocations'; Fresh='FreshLocations'; Cache='Locations' }
    @{ Type='Documents'; Matched='MatchedArticles'; Fresh='FreshDocuments'; Cache='Articles' }
    @{ Type='Password folders'; Matched='MatchedPasswordFolders' }
    @{ Type='Checklists'; Matched='MatchedChecklists' }
)
foreach ($type in $accessReportTypes) {
    $matches = Get-Variable -Name $type.Matched -ValueOnly -ErrorAction Ignore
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
        $itgUrl = [string](Get-ITGlueAccessProperty $attributes 'resource-url')
        $locator = [string](Get-ITGlueAccessProperty $entry.Match 'ITGLocator')
        if (-not $itgUrl -and $locator -and $ITGlueBaseUrl) { $itgUrl = "$($ITGlueBaseUrl.TrimEnd('/'))/$($locator.TrimStart('/'))" }
        [pscustomobject]@{
            ItemType=$entry.Type; ITGlueID=$entry.Id; ItemName=$name; CompanyName=$companyName; OrganizationID=$orgId
            Restricted=$restricted; Users=@($snapshot.Users); Groups=@($snapshot.Groups)
            UserListAvailable=$snapshot.UserListAvailable; GroupListAvailable=$snapshot.GroupListAvailable
            AccessStatus=$snapshot.Status; UnresolvedAccessCount=$snapshot.UnresolvedAccessCount
            HuduID=[string](Get-ITGlueAccessProperty $hudu 'id'); HuduUrl=[string](Get-ITGlueAccessProperty $hudu 'url'); ITGlueUrl=$itgUrl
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
ConvertTo-Json -InputObject $accessReport -Depth 30 | Out-File -LiteralPath (Join-Path $MigrationLogsPath 'ITGlueAccessReport.json') -Encoding utf8
$accessReportHtml | Out-File -LiteralPath (Join-Path $MigrationLogsPath 'ITGlueAccessReport.html') -Encoding utf8

try {
    $existing = @(Get-HuduArticles -Name $accessReportTitle -ErrorAction Stop | ForEach-Object {
        $article = (Get-ITGlueAccessProperty $_ 'articles') ?? (Get-ITGlueAccessProperty $_ 'article') ?? $_
        $article
    } | Where-Object { $_.name -eq $accessReportTitle -and -not (Get-ITGlueAccessProperty $_ 'company_id') }) | Select-Object -First 1
    if ($existing) { $null = Set-HuduArticle -Id $existing.id -Name $accessReportTitle -Content $accessReportHtml -ErrorAction Stop }
    else { $null = New-HuduArticle -Name $accessReportTitle -Content $accessReportHtml -ErrorAction Stop }
    Write-Host "Created or updated Hudu report: $accessReportTitle" -ForegroundColor Cyan
} catch {
    Write-Warning "Could not create or update the Hudu access report. Local HTML and JSON reports were saved. $($_.Exception.Message)"
}
