#requires -Version 7.5.1
# Offline regression checks: no live ITGlue or Hudu calls are permitted here.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
. "$repoRoot/Public/ITGlueAccessReport.ps1"
$checks = 0
function Assert-AccessReport {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}
function New-AccessFixture {
    param([string]$Id = '11', $Restricted = $true)
    [pscustomobject]@{
        data = [pscustomobject]@{
            id=$Id; type='passwords'
            attributes=[pscustomobject]@{
                name='VPN <admin>'; restricted=$Restricted; 'organization-id'=3; 'organization-name'='Client & Co'
                'resource-url'="https://fixture.itglue.test/3/passwords/$Id"; password='DO-NOT-REPORT-SECRET'; notes='DO-NOT-REPORT-NOTES'
            }
            relationships=[pscustomobject]@{
                'user-resource-accesses'=[pscustomobject]@{data=@([pscustomobject]@{type='resource-accesses';id='900'})}
                'group-resource-accesses'=[pscustomobject]@{data=@([pscustomobject]@{type='group-resource-accesses';id='901'})}
                'related-items'=[pscustomobject]@{data=@()}
            }
        }
        included=@(
            [pscustomobject]@{type='resource-accesses';id='900';attributes=[pscustomobject]@{'accessor-type'='User';'accessor-id'=7}}
            [pscustomobject]@{type='resource-accesses';id='901';attributes=[pscustomobject]@{'accessor-type'='Group';'accessor-id'=8}}
            [pscustomobject]@{type='resource-accesses';id='999';attributes=[pscustomobject]@{'accessor-type'='User';'accessor-id'=99}}
        )
    }
}
$fixture = New-AccessFixture
$item = Get-ITGlueAccessData -Response $fixture
Assert-AccessReport ($item.ITGlueAccess.Restricted -eq $true -and $item.ITGlueAccess.Status -eq 'Complete') 'The restriction flag or list completeness was lost.'
Assert-AccessReport ($item.ITGlueAccess.Users.Count -eq 1 -and $item.ITGlueAccess.Users[0].Id -eq '7' -and $item.ITGlueAccess.Groups[0].Id -eq '8') 'Access record IDs were used as principal IDs, or another item leaked into the allowlist.'
$roundtrip = $item | ConvertTo-Json -Depth 20 | ConvertFrom-Json
Assert-AccessReport ((Get-ITGlueAccessSnapshot $roundtrip).Users[0].Id -eq '7') 'Resume JSON lost the normalized access snapshot.'
Assert-AccessReport ((Get-ITGlueAccessSnapshot (New-AccessFixture -Restricted 'false').data).Restricted -eq $false) 'A false string was treated as restricted.'
Assert-AccessReport ($null -eq (Get-ITGlueAccessSnapshot ([pscustomobject]@{attributes=@{}})).Restricted) 'An absent restriction flag was treated as unrestricted.'
$empty = [pscustomobject]@{attributes=@{restricted=$true};relationships=@{'user_resource_accesses'=@{data=@()};'group_resource_accesses'=@{data=@()}}}
$snapshot = Get-ITGlueAccessSnapshot $empty
Assert-AccessReport ($snapshot.Status -eq 'Complete' -and $snapshot.Users.Count -eq 0 -and $snapshot.Groups.Count -eq 0) 'An explicit empty allowlist was treated as unavailable.'
$incomplete = New-AccessFixture
$incomplete.included = @()
$snapshot = Get-ITGlueAccessSnapshot -Item $incomplete.data
Assert-AccessReport ($snapshot.Status -eq 'Partial' -and $snapshot.UnresolvedAccessCount -eq 2 -and $snapshot.Users.Count -eq 0) 'Unresolved access pointers were presented as users or a complete allowlist.'
Assert-AccessReport ($snapshot.UnresolvedUserAccessCount -eq 1 -and $snapshot.UnresolvedGroupAccessCount -eq 1) 'Unresolved access counts were not tracked separately for users and groups.'
$aliases = New-AccessFixture
$aliases.data.relationships.'user-resource-accesses'.data[0].type = 'user_resource_accesses'
$aliases.included[0].attributes | Add-Member -NotePropertyName name -NotePropertyValue 'Included user name'
$aliasedSnapshot = Get-ITGlueAccessSnapshot -Item $aliases.data -Included $aliases.included
Assert-AccessReport ($aliasedSnapshot.Status -eq 'Complete' -and $aliasedSnapshot.Users[0].Name -eq 'Included user name' -and $aliasedSnapshot.Groups[0].Id -eq '8') 'Relationship type aliases or names in included access records were lost.'
$aliases.included[1].attributes.'accessor-type' = 'User'
$mismatch = Get-ITGlueAccessSnapshot -Item $aliases.data -Included $aliases.included
Assert-AccessReport ($mismatch.Status -eq 'Partial' -and $mismatch.Groups.Count -eq 0 -and $mismatch.UnresolvedGroupAccessCount -eq 1 -and $mismatch.UnresolvedUserAccessCount -eq 0) 'An included accessor from the wrong principal type was accepted.'
$nullPointer = [pscustomobject]@{attributes=@{restricted=$true};relationships=@{'user-resource-accesses'=@{data=@()};'group-resource-accesses'=@{data=@($null)}}}
Assert-AccessReport ((Get-ITGlueAccessSnapshot $nullPointer).UnresolvedGroupAccessCount -eq 1) 'A null access pointer was presented as an explicitly empty allowlist.'
Assert-AccessReport (@(Get-ITGlueAccessData -Response ([pscustomobject]@{data=@();included=@()})).Count -eq 0) 'An empty page produced a phantom item.'
Assert-AccessReport ((New-ITGlueAccessReportLink -Url 'javascript:alert(1)' -Label ITGlue) -eq 'Not available') 'An unsafe URL was allowed in the report.'
Assert-AccessReport ((New-ITGlueAccessReportLink -Url '/a?x=1&y=2' -Label '<Hudu>' -BaseUrl 'https://hudu.fixture.test') -like '*https://hudu.fixture.test/a?x=1&amp;y=2*&lt;Hudu&gt;*') 'Relative URLs or labels were not encoded.'

$tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$testRoot = Join-Path $tempParent "itglue-access-tests-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -Path $testRoot -ItemType Directory
try {
    $requests = [Collections.Generic.List[string]]::new()
    $failGroups = $false
    $requestMode = 'directory'
    function Invoke-RestMethod {
        [CmdletBinding()]
        param($Method, $Uri, $Headers, $Body)
        if ($requestMode -eq 'checklists') {
            Assert-AccessReport ($Headers.Authorization -eq 'Bearer fake-jwt' -and $Body.include -eq 'user_resource_accesses,group_resource_accesses') 'Checklist includes were rejected, lost, or incorrectly serialized.'
            return (New-AccessFixture)
        }
        if ($requestMode -eq 'folders') {
            Assert-AccessReport ($Uri -like '*include=user_resource_accesses,group_resource_accesses*') 'Password folder includes were omitted.'
            $response = New-AccessFixture
            $response.data.attributes | Add-Member -NotePropertyName 'parent-id' -NotePropertyValue $null
            $response.data.attributes | Add-Member -NotePropertyName 'ancestor-ids' -NotePropertyValue @()
            return [pscustomobject]@{data=@($response.data);included=$response.included;meta=@{pagination=@{'total-pages'=1}}}
        }
        $requests.Add([string]$Uri)
        Assert-AccessReport ($Headers['x-api-key'] -eq 'fake-key' -and $Method -eq 'Get') 'Directory requests lost their authentication or method.'
        if ($Uri -like '*/users?*') {
            $page = if ($Uri -like '*number]=2*') { 2 } else { 1 }
            $user = if ($page -eq 1) {
                [pscustomobject]@{id='7';type='users';attributes=@{'first-name'='Alice <Ops>'; 'last-name'='Tester';email='alice@example.test';'role-name'='Editor';'all-organizations'='false'}}
            } else {
                [pscustomobject]@{id='9';type='users';attributes=@{name='Admin';email='admin@example.test';'role-name'='Administrator';'all-organizations'=$true}}
            }
            return [pscustomobject]@{data=@($user);meta=@{'total-pages'=2};included=@()}
        }
        if ($Uri -like '*/groups?*') {
            if ($failGroups) { throw 'Fixture group directory failure' }
            Assert-AccessReport ($Uri -like '*include=users,organizations') 'Group memberships or organization includes were omitted.'
            return [pscustomobject]@{
                data=@([pscustomobject]@{id='8';type='groups';attributes=@{name='Tier 2 & Support'};relationships=@{users=@{data=@(@{id='7';type='users'})};organizations=@{data=@(@{id='3';type='organizations'})}}})
                included=@([pscustomobject]@{id='3';type='organizations';attributes=@{name='Client & Co'}}, [pscustomobject]@{id='7';type='users';attributes=@{name='Sparse group include'}})
            }
        }
        throw "Unexpected network request: $Uri"
    }
    $directory = Get-ITGlueAccessDirectory -MigrationLogs $testRoot -ApiEndpoint 'https://api.fixture.test' -ApiKey 'fake-key'
    Assert-AccessReport ($requests.Count -eq 3 -and $directory.Users.Count -eq 2 -and $directory.Groups.Count -eq 1 -and $directory.Complete) 'Directory pagination or includes were lost.'
    Assert-AccessReport (($directory.Users | Where-Object Id -eq 7).Name -eq 'Alice <Ops> Tester') 'Sparse included users overwrote the authoritative user directory.'
    Assert-AccessReport ($directory.Groups[0].UserIds[0] -eq '7' -and $directory.Groups[0].OrganizationIds[0] -eq '3') 'Group member or organization IDs were lost.'
    $cached = Get-ITGlueAccessDirectory -MigrationLogs $testRoot -ApiEndpoint 'https://api.fixture.test' -ApiKey 'fake-key'
    Assert-AccessReport ($requests.Count -eq 3 -and $cached.Complete) 'A complete directory was fetched again instead of cached.'
    Assert-AccessReport ((Get-Content -LiteralPath (Join-Path $testRoot 'ITGlueAccessDirectory.json') -Raw) -notmatch 'fake-key|x-api-key') 'The directory cache contains authentication secrets.'

    $MatchedPasswords = @([pscustomobject]@{ITGID='11';Name='VPN <admin>';ITGObject=$item;HuduObject=@{id=101;url='/passwords/101'}})
    $FreshPasswords = @($fixture)
    $MatchedAssets = @([pscustomobject]@{ITGID='11';Name='Old asset';ITGObject=@{id='11';attributes=@{name='Old asset';'organization-id'=3}};HuduObject=@{id=102;url='/assets/102'}})
    $MatchedArticles = @([pscustomobject]@{ITGID='22';Name='Runbook';ITGLocator='3/docs/22';Company=@{CompanyName='Client & Co'};HuduObject=@{id=103;url='/articles/103'}})
    $FreshDocuments = @([pscustomobject]@{data=@{id='22';type='documents';attributes=@{name='Runbook';restricted=$true;'organization-id'=3}};included=@()})
    $MatchedCompanies = @([pscustomobject]@{ITGID='3';CompanyName='Client & Co'})
    $writes = [Collections.Generic.List[object]]::new()
    $existingArticle = $false
    $failHudu = $false
    function Get-HuduArticles {
        [CmdletBinding()]param($Name)
        # Never update a customer article that happens to have the same title.
        [pscustomobject]@{id=333;name=$Name;company_id=88}
        if ($existingArticle) { [pscustomobject]@{article=[pscustomobject]@{id=444;name=$Name;company_id=$null;url='/kb/access-report';content=$writes[-1].Content}} }
    }
    function New-HuduArticle {
        [CmdletBinding()]param($Name, $Content)
        if ($failHudu) { throw 'Fixture Hudu failure' }
        $writes.Add([pscustomobject]@{Action='New';Id=444;Content=$Content})
        [pscustomobject]@{article=[pscustomobject]@{id=444;name=$Name;company_id=$null;url='/kb/access-report'}}
    }
    function Set-HuduArticle {
        [CmdletBinding()]param($Id, $Name, $Content)
        if ($failHudu) { throw 'Fixture Hudu failure' }
        $writes.Add([pscustomobject]@{Action='Set';Id=$Id;Content=$Content})
        @{article=@{id=$Id;name=$Name;company_id=$null;url='/kb/access-report';content=$Content}}
    }
    $csvUploads = [Collections.Generic.List[object]]::new()
    function Get-HuduUploads { [CmdletBinding()]param() @() }
    function New-HuduUpload {
        [CmdletBinding()]param($FilePath, $uploadable_id, $uploadable_type)
        $csvUploads.Add([pscustomobject]@{Path=$FilePath;Id=$uploadable_id;Type=$uploadable_type})
        [pscustomobject]@{upload=[pscustomobject]@{id=(500 + $csvUploads.Count)}}
    }
    $jobArgs = @{MigrationLogsPath=$testRoot;ApiEndpoint='https://api.fixture.test';ApiKey='fake-key';HuduBaseUrl='https://hudu.fixture.test';ITGlueBaseUrl='https://fixture.itglue.test'}
    . "$repoRoot/Public/Jobs/Write-ITGlueAccessReport.ps1" @jobArgs 6>$null
    $json = Get-Content -LiteralPath (Join-Path $testRoot 'ITGlueAccessReport.json') -Raw
    $report = $json | ConvertFrom-Json -Depth 30
    $html = Get-Content -LiteralPath (Join-Path $testRoot 'ITGlueAccessReport.html') -Raw
    $csv = Get-Content -LiteralPath (Join-Path $testRoot 'ITGlueAccessReport.csv') -Raw
    $csvRows = @(Import-Csv -LiteralPath (Join-Path $testRoot 'ITGlueAccessReport.csv'))
    Assert-AccessReport ($writes.Count -eq 2 -and $writes[0].Action -eq 'New' -and $writes[1].Action -eq 'Set' -and $report.Items.Count -eq 3) 'The report missed an item, conflated type/ID pairs, or updated a customer article.'
    Assert-AccessReport ($csvUploads.Count -eq 1 -and $csvUploads[0].Id -eq 444 -and $csvUploads[0].Type -eq 'Article') 'The companion CSV was not attached to the report article.'
    Assert-AccessReport (@($csvRows | Where-Object RecordType -eq Item).Count -eq 3 -and @($csvRows | Where-Object RecordType -eq User).Count -eq 2 -and @($csvRows | Where-Object RecordType -eq Group).Count -eq 1) 'The CSV lost item or directory rows.'
    Assert-AccessReport (($csvRows | Where-Object { $_.RecordType -eq 'Item' -and $_.ItemType -eq 'Passwords' }).Users -like '*Alice <Ops> Tester*ID 7*' -and ($csvRows | Where-Object RecordType -eq Group).Organizations -eq 'Client & Co (ID 3)') 'The CSV did not flatten access identities or organization memberships.'
    Assert-AccessReport (($report.Items | Where-Object ItemType -eq Documents).AccessStatus -eq 'Unavailable' -and $null -eq ($report.Items | Where-Object ItemType -eq 'Flexible assets').Restricted) 'Missing document lists or older resume metadata were treated as empty/unrestricted.'
    Assert-AccessReport ($html -match 'Alice &lt;Ops&gt; Tester' -and $html -match 'Tier 2 &amp; Support' -and $html -match 'VPN &lt;admin&gt;') 'Item, user, or group HTML was not escaped.'
    Assert-AccessReport ($html -match 'global ITGlue access' -and $html -match 'Document folders are not fetched' -and $html -match 'have not been applied in Hudu' -and $html -match 'unavailable restriction status') 'Coverage gaps or the administrator bypass are absent.'
    Assert-AccessReport ($html -match 'https://hudu.fixture.test/passwords/101' -and $html -match 'https://fixture.itglue.test/3/docs/22') 'Source or destination links were lost.'
    Assert-AccessReport (($json + $html + $csv) -notmatch 'DO-NOT-REPORT|fake-key|x-api-key|System.Object\[\]') 'Item contents, credentials, or unreadable arrays leaked into report artifacts.'
    $existingArticle = $true
    . "$repoRoot/Public/Jobs/Write-ITGlueAccessReport.ps1" @jobArgs 6>$null
    Assert-AccessReport ($writes.Count -eq 3 -and $writes[2].Action -eq 'Set' -and $writes[2].Id -eq 444 -and $requests.Count -eq 3) 'A repeated run duplicated the article or fetched the directories again.'
    # A successful rerun with no restrictions must replace the previous content.
    $fixture.data.attributes.restricted = $false
    $FreshDocuments[0].data.attributes.restricted = $false
    . "$repoRoot/Public/Jobs/Write-ITGlueAccessReport.ps1" @jobArgs 6>$null
    Assert-AccessReport ($writes[-1].Content -match 'No restricted items were identified' -and $writes[-1].Content -notmatch '<td>VPN &lt;admin&gt;') 'A zero-restriction rerun left the previous restricted-items table in Hudu.'
    $failHudu = $true
    . "$repoRoot/Public/Jobs/Write-ITGlueAccessReport.ps1" @jobArgs -WarningVariable reportWarnings -WarningAction SilentlyContinue 6>$null
    Assert-AccessReport (@($reportWarnings).Count -gt 0 -and (Test-Path -LiteralPath (Join-Path $testRoot 'ITGlueAccessReport.html'))) 'Hudu failure prevented saving the local report or lacked a warning.'

    & {
        $reviewPath = Join-Path $testRoot 'review'
        $embeddedFixture = New-AccessFixture -Id 55
        $embeddedItem = Get-ITGlueAccessData -Response $embeddedFixture
        $MatchedPasswords = @([pscustomobject]@{ITGID='55';Name='Embedded field';ITGObject=$embeddedItem;HuduObject='';HuduID=''})
        $MatchedAssets = @([pscustomobject]@{ITGID='66';HuduID=102;Name='Parent asset';ITGObject=@{id='66';attributes=@{'organization-id'=3;name='Parent asset'}};HuduObject=@{id=102;url='/assets/102'}})
        $MatchedAssetPasswords = @([pscustomobject]@{ITGID='55';HuduID=102;Imported='Into Asset'})
        $MatchedArticles = @(); $FreshPasswords = @()
        $writesBefore = $writes.Count; $requestsBefore = $requests.Count
        . "$repoRoot/Public/Jobs/Write-ITGlueAccessReport.ps1" @jobArgs -ReportOutputPath $reviewPath -LocalOnly 6>$null
        $embeddedReport = Get-Content -LiteralPath (Join-Path $reviewPath 'ITGlueAccessReport.json') -Raw | ConvertFrom-Json -Depth 30
        $embeddedRow = $embeddedReport.Items | Where-Object ItemType -eq Passwords
        Assert-AccessReport ($embeddedRow.HuduID -eq '102' -and $embeddedRow.HuduUrl -eq '/assets/102' -and $embeddedRow.HuduTargetType -eq 'Asset password field') 'A successfully migrated embedded password was not linked to its Hudu parent asset.'
        Assert-AccessReport ($writes.Count -eq $writesBefore -and $requests.Count -eq $requestsBefore -and (Get-Content -LiteralPath (Join-Path $reviewPath 'ITGlueAccessReport.html') -Raw) -match 'Hudu asset \(password field\)') 'Local report regeneration published content, refetched directories, or hid the embedded destination.'
        $MatchedAssetPasswords[0].Imported = 'Skipped'
        . "$repoRoot/Public/Jobs/Write-ITGlueAccessReport.ps1" @jobArgs -ReportOutputPath $reviewPath -LocalOnly 6>$null
        $skipped = Get-Content -LiteralPath (Join-Path $reviewPath 'ITGlueAccessReport.json') -Raw | ConvertFrom-Json -Depth 30
        Assert-AccessReport (-not ($skipped.Items | Where-Object ItemType -eq Passwords).HuduUrl) 'A skipped embedded password was shown as migrated.'
        $MatchedAssetPasswords[0].Imported = 'Into Asset'
        $MatchedAssets[0].ITGObject.attributes['organization-id'] = 999
        . "$repoRoot/Public/Jobs/Write-ITGlueAccessReport.ps1" @jobArgs -ReportOutputPath $reviewPath -LocalOnly 6>$null
        $wrongOrg = Get-Content -LiteralPath (Join-Path $reviewPath 'ITGlueAccessReport.json') -Raw | ConvertFrom-Json -Depth 30
        Assert-AccessReport (-not ($wrongOrg.Items | Where-Object ItemType -eq Passwords).HuduUrl) 'An embedded password was linked across organizations.'
        $MatchedAssets[0].ITGObject.attributes['organization-id'] = 3
        ConvertTo-Json -InputObject $MatchedPasswords -Depth 30 | Set-Content -LiteralPath (Join-Path $testRoot 'Passwords.json')
        ConvertTo-Json -InputObject $MatchedAssets -Depth 30 | Set-Content -LiteralPath (Join-Path $testRoot 'Assets.json')
        ConvertTo-Json -InputObject $MatchedAssetPasswords -Depth 30 | Set-Content -LiteralPath (Join-Path $testRoot 'AssetPasswords.json')
        $MatchedPasswords=$null; $MatchedAssets=$null; $MatchedAssetPasswords=$null
        . "$repoRoot/Public/Jobs/Write-ITGlueAccessReport.ps1" @jobArgs -ReportOutputPath $reviewPath -LocalOnly 6>$null
        $savedReport = Get-Content -LiteralPath (Join-Path $reviewPath 'ITGlueAccessReport.json') -Raw | ConvertFrom-Json -Depth 30
        Assert-AccessReport ($savedReport.Items.Count -eq 2 -and ($savedReport.Items | Where-Object ItemType -eq Passwords).HuduID -eq '102' -and $writes.Count -eq $writesBefore) 'A standalone local report did not reuse saved mappings.'
        Assert-AccessReport ((Get-Content -LiteralPath (Join-Path $reviewPath 'ITGlueAccessReport.json') -Raw) -notmatch 'DO-NOT-REPORT|fake-key') 'Saved migration item contents leaked into the regenerated report.'
    }

    $partialPath = Join-Path $testRoot 'partial'
    $null = New-Item -Path $partialPath -ItemType Directory
    $failGroups = $true
    $partial = Get-ITGlueAccessDirectory -MigrationLogs $partialPath -ApiEndpoint 'https://api.fixture.test' -ApiKey 'fake-key' -WarningAction SilentlyContinue
    Assert-AccessReport (-not $partial.Complete -and $partial.Users.Count -eq 2 -and $partial.Issues.Count -eq 1) 'Partial directory failure lost successful users or claimed completeness.'
    $failGroups = $false
    $recovered = Get-ITGlueAccessDirectory -MigrationLogs $partialPath -ApiEndpoint 'https://api.fixture.test' -ApiKey 'fake-key'
    Assert-AccessReport ($recovered.Complete -and $recovered.Groups.Count -eq 1) 'An incomplete directory cache was never retried.'

    $requestMode = 'checklists'
    . "$repoRoot/Public/Get-Checklists.ps1"
    $checklists = Get-ITGlueCheckLists -JWTAuthToken 'fake-jwt' -ITGBaseURI 'https://api.fixture.test' -include user_resource_accesses,group_resource_accesses
    Assert-AccessReport ($checklists.data.ITGlueAccess.Groups[0].Id -eq '8') 'Checklist access data was dropped before the preload was saved.'
    $requestMode = 'folders'
    . "$repoRoot/Public/Get-PasswordFolders.ps1"
    $folders = @(Get-ITGPasswordFolders -ITGKey 'fake-key' -ITGBaseURI 'https://api.fixture.test' -ComputePaths)
    Assert-AccessReport ($folders.Count -eq 1 -and $folders[0].ITGObject.ITGlueAccess.Users[0].Id -eq '7') 'Computing folder paths dropped restriction/access metadata.'

    # Adding access includes must not invent ordinary Hudu asset relations.
    . "$repoRoot/Public/Get-PreloadedRelationData.ps1"
    Assert-AccessReport (-not (Test-ITGlueResponseHasRelationData $fixture)) 'Access metadata was counted as asset relations.'
    & {
        $resolveCalls = [Collections.Generic.List[string]]::new()
        function Get-HuduIdFromItglueObject { param($AssetType,$ITGObjectId) [pscustomobject]@{type='AssetPassword';HuduObject=@{id=101}} }
        function Resolve-ITGlueRelationReference {
            param($ITGlueRelationObject)
            $resolveCalls.Add($ITGlueRelationObject.type)
            [pscustomobject]@{AssetType='configuration';ResourceId='55'}
        }
        function Get-HuduItemsFromItglueObject { param($AssetType,$ITGObjectId,$RelationReference) [pscustomobject]@{type='Asset';HuduObject=@{id=202}} }
        $relationFixture = New-AccessFixture
        $relationFixture.included += [pscustomobject]@{id='55';type='configurations';attributes=@{name='Server'}}
        $relations = @(Get-HuduRelationObject -ITGlueSourceObjects @($relationFixture) 6>$null)
        Assert-AccessReport ($relations.Count -eq 1 -and $relations[0].ToableID -eq 202 -and ($resolveCalls -join ',') -eq 'configurations') 'Access includes changed ordinary Hudu relations or reached the relation resolver.'
    }
    & {
        $preloadRequests = [Collections.Generic.List[string]]::new()
        function Initialize-ITGlueRelationPreloadApiContext { param($ITGKey,$ITGAPIEndpoint) }
        function Get-ITGlueFlexibleAssets { param($id,$include) $preloadRequests.Add($include); New-AccessFixture }
        function Get-ITGlueConfigurations { param($id,$include) $preloadRequests.Add($include); New-AccessFixture }
        function Get-ITGlueLocations { param($id,$include) $preloadRequests.Add($include); New-AccessFixture }
        function Get-ITGlueContacts { param($id,$include) $preloadRequests.Add($include); New-AccessFixture }
        function Get-ITGluePasswordsWithRetry { param($id,$include) $preloadRequests.Add($include); New-AccessFixture }
        foreach ($type in 'Assets', 'Configs', 'Locations', 'Contacts', 'Passwords') {
            $preload = Get-PreloadedRelationData -RelationType $type -ItgObjects @(@{ITGObject=@{id='11'}}) -ITGKey 'fake-key' -ITGAPIEndpoint 'https://api.fixture.test' -MigrationLogs $testRoot 6>$null
            Assert-AccessReport ($preload.FetchedCount -eq 1 -and $preload.RelatedCount -eq 0) "The $type preload lost its response or treated access records as relations."
        }
        Assert-AccessReport ($preloadRequests.Count -eq 5 -and @($preloadRequests | Where-Object { $_ -ne 'related_items,user_resource_accesses,group_resource_accesses' }).Count -eq 0) 'Relation preloads added item calls or lost their existing includes.'
    }
} finally {
    $resolved = [IO.Path]::GetFullPath($testRoot)
    if (-not $resolved.StartsWith($tempParent, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path $resolved -Leaf) -notlike 'itglue-access-tests-*') { throw 'Unsafe test cleanup path.' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
Write-Output "Passed $checks ITGlue access report checks (offline)."
