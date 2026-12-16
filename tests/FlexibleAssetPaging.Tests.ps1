#requires -Version 7.5.1
# Offline regression for a missing second page and embedded-password diagnostics.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
. "$repoRoot/Private/Import-Items.ps1"
. "$repoRoot/Public/Get-ITGluePasswordWithRetry.ps1"
. "$repoRoot/Public/ITGlueAccessReport.ps1"
. "$repoRoot/Public/New-ITGlueFlexibleAssetPasswordManualAction.ps1"
$checks = 0
function Assert-FlexiblePaging {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}

$firstPage = @(1..1000 | ForEach-Object {
    [pscustomobject]@{id=[string]$_;attributes=[pscustomobject]@{restricted=$false;'organization-id'=999};relationships=@{}}
})
$secondPage = @([pscustomobject]@{
    id='2668069'; attributes=[pscustomobject]@{restricted=$true;'organization-id'=91778}; relationships=@{}
})
$calls = [Collections.Generic.List[int]]::new()
$sleeps = [Collections.Generic.List[int]]::new()
$failure = 'Transient'
function Start-Sleep { param([int]$Seconds) $sleeps.Add($Seconds) }
function Get-ITGlueFlexibleAssets {
    [CmdletBinding()]
    param($page_size, $page_number, $filter_flexible_asset_type_id, $include)
    $calls.Add($page_number)
    Assert-FlexiblePaging ($page_size -eq 1000 -and $filter_flexible_asset_type_id -eq 4338 -and $include -eq 'related_items,user_resource_accesses,group_resource_accesses') 'The page request lost its layout, size, or includes.'
    if ($page_number -eq 2) {
        if ($failure -eq 'Permanent') { Write-Error 'HTTP 403 fixture failure'; return }
        if ($failure -eq 'Transient' -and @($calls | Where-Object { $_ -eq 2 }).Count -eq 1) { Write-Error 'HTTP 503 fixture failure'; return }
    }
    $data = if ($page_number -eq 1) { $firstPage } else { $secondPage }
    [pscustomobject]@{data=@($data);included=@()}
}

$tokens = $null; $parseErrors = $null
$main = [Management.Automation.Language.Parser]::ParseFile("$repoRoot/ITGlue-Hudu-Migration.ps1", [ref]$tokens, [ref]$parseErrors)
Assert-FlexiblePaging ($parseErrors.Count -eq 0) 'The migration script failed to parse.'
$selectors = @($main.FindAll({param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$FlexAssetsSelect'}, $true))
Assert-FlexiblePaging ($selectors.Count -eq 2) 'The regression no longer covers both flexible-asset list paths.'
$UnmatchedLayout = @{ITGID=4338}; $UpdateLayout = @{ITGID=4338}; $MigrationName = 'Offline Users'
foreach ($selector in $selectors) {
    # Execute the real callback assignment, including its retry policy.
    . ([scriptblock]::Create($selector.Extent.Text))
    $calls.Clear(); $sleeps.Clear(); $failure = 'Transient'
    $result = @(Import-ITGlueItems -ItemSelect $FlexAssetsSelect -WarningAction SilentlyContinue 6>$null)
    Assert-FlexiblePaging ($result.Count -eq 1001 -and @($result | Where-Object id -eq '2668069').Count -eq 1) 'The second-page asset was silently lost after a transient request failure.'
    Assert-FlexiblePaging (($calls -join ',') -eq '1,2,2' -and $sleeps.Count -eq 1) 'Retry repeated a successful page, skipped a page, or did not back off.'
    Assert-FlexiblePaging (@($result | Where-Object { $_.attributes.'organization-id' -eq 91778 }).Count -eq 1) 'Filtering to the selected organization lost the second-page asset.'

    $calls.Clear(); $failure = 'Permanent'
    $escaped = [Collections.Generic.List[object]]::new(); $caught = $false
    try { Import-ITGlueItems -ItemSelect $FlexAssetsSelect 6>$null | ForEach-Object { $escaped.Add($_) } }
    catch { $caught = $true }
    Assert-FlexiblePaging ($caught -and $escaped.Count -eq 0 -and ($calls -join ',') -eq '1,2') 'A permanent later-page failure returned a partial import or was retried.'
}
& {
    # A client that emits a nonterminating error must still abort the collection,
    # even when the caller normally permits nonterminating errors.
    $ErrorActionPreference = 'Continue'
    $caught = $false; $escaped = [Collections.Generic.List[object]]::new()
    $selection = { if ($i -eq 1) { $firstPage } else { Write-Error 'HTTP 503 fixture failure' } }
    try { Import-ITGlueItems -ItemSelect $selection 6>$null | ForEach-Object { $escaped.Add($_) } }
    catch { $caught = $true }
    Assert-FlexiblePaging ($caught -and $escaped.Count -eq 0) 'A failed page was treated as an empty last page.'
}
foreach ($invalidResponse in @($null, [pscustomobject]@{errors=@(@{status='503'})}, [pscustomobject]@{included=@()})) {
    $caught = $false
    try { $null = Get-ITGlueAccessData -Response $invalidResponse } catch { $caught = $true }
    Assert-FlexiblePaging $caught 'A malformed/missing API response was treated as an empty page.'
}
Assert-FlexiblePaging (@(Get-ITGlueAccessData -Response ([pscustomobject]@{data=@();included=@()})).Count -eq 0) 'A legitimate empty page was rejected.'

$password = [pscustomobject]@{
    ITGID='3195435'; ITGObject=[pscustomobject]@{attributes=[pscustomobject]@{
        'parent-url'='https://fixture.itglue.test/91778/assets/4338-users/records/2668069'
        'organization-id'=91778; 'organization-name'='Fixture company'; 'cached-resource-name'='Fixture user'
        name='email Password'; 'resource-id'=29274588; 'resource-type'='flexible-asset-traits'
        password='DO-NOT-REPORT-PASSWORD'; notes='DO-NOT-REPORT-NOTES'
    }}
}
$missing = New-ITGlueFlexibleAssetPasswordManualAction -Password $password
Assert-FlexiblePaging ($missing.Document_Name -eq 'Fixture user' -and $missing.Company_Name -eq 'Fixture company' -and $missing.Notes -match '2668069 was not retrieved') 'Missing-parent diagnostics lost the item/company or described an unavailable password value.'
Assert-FlexiblePaging ($missing.HuduID -eq '' -and $missing.Hudu_URL -eq '' -and $missing.ITG_URL -eq $password.ITGObject.attributes.'parent-url') 'A missing parent was linked to an unrelated Hudu item.'
$parent = [pscustomobject]@{ITGID='2668069';Name='Migrated fixture';HuduID=101;ITGObject=@{attributes=@{'organization-id'=91778}};HuduObject=@{url='https://hudu.fixture.test/assets/101'}}
$collision = [pscustomobject]@{ITGID='29274588';Name='Wrong trait-ID collision';HuduID=102;ITGObject=@{attributes=@{'organization-id'=91778}};HuduObject=@{url='https://hudu.fixture.test/assets/102'}}
$found = New-ITGlueFlexibleAssetPasswordManualAction -Password $password -MatchedAssets @($collision,$parent)
Assert-FlexiblePaging ($found.Document_Name -eq 'Migrated fixture' -and $found.HuduID -eq 101 -and $found.Notes -match 'not prepared') 'An embedded password was related using its trait ID instead of its parent asset ID.'
$parent.ITGObject.attributes['organization-id'] = 999
$wrongOrg = New-ITGlueFlexibleAssetPasswordManualAction -Password $password -MatchedAssets @($parent)
Assert-FlexiblePaging ($wrongOrg.HuduID -eq '' -and $wrongOrg.Notes -match 'not retrieved') 'The password diagnostic crossed organization boundaries.'
Assert-FlexiblePaging (($missing,$found,$wrongOrg | ConvertTo-Json -Depth 8) -notmatch 'DO-NOT-REPORT') 'A password value or private notes leaked into manual actions.'
Write-Output "Passed $checks flexible asset paging and password-parent checks (offline)."
