#requires -Version 7.5.1
# Offline coverage for field routing and the real standalone password import block.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
. "$repoRoot/Public/Get-ITGluePasswordMigrationData.ps1"
. "$repoRoot/Public/New-ITGlueFlexibleAssetPasswordManualAction.ps1"
. "$repoRoot/Public/Start-FlexAssets.ps1"
$checks = 0
function Assert-Otp {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}
function New-PasswordFixture {
    param([string]$Id, [int]$TraitId, [int]$ParentId, [bool]$OtpEnabled = $false, [AllowNull()][string]$Seed = $null)
    [pscustomobject]@{
        id=$Id; type='passwords'; relationships=@{fixture='retained'}
        attributes=[pscustomobject]@{
            name="Password $Id"; username="user-$Id"; password="api-value-$Id"; otp_secret=$Seed
            notes="notes-$Id"; url='https://example.invalid/login'; 'resource-url'="https://fixture.invalid/1/passwords/$Id"
            'organization-id'=1; 'organization-name'='Lab'; 'resource-type'='flexible-asset-traits'; 'resource-id'=$TraitId
            'parent-url'="https://fixture.invalid/1/assets/1-layout/records/$ParentId"; 'otp-enabled'=$OtpEnabled
        }
    }
}
$apiSeed = 'JBSWY3DPEHPK3PXP'
$csvSeed = 'GEZDGNBVGY3TQOJQ'
$fixtures = @{
    '1'=(New-PasswordFixture 1 11 101)
    '2'=(New-PasswordFixture 2 11 101 $true)
    '3'=(New-PasswordFixture 3 12 101)
    '4'=(New-PasswordFixture 4 13 102 $true $apiSeed)
    '5'=(New-PasswordFixture 5 14 103 $true)
    '6'=(New-PasswordFixture 6 15 104)
    '7'=(New-PasswordFixture 7 16 105)
    '8'=(New-PasswordFixture 8 16 105 $true)
    '9'=(New-PasswordFixture 9 900 900 $true $apiSeed)
    '10'=(New-PasswordFixture 10 17 999 $true $apiSeed)
    '11'=(New-PasswordFixture 11 18 106)
}
$fixtures['9'].attributes.'resource-type' = 'configurations'
$csvRows = @(1,2,3,5,6,7,8 | ForEach-Object {
    [pscustomobject]@{id=[string]$_;password="csv-value-$_";otp_secret=$(if ($_ -in 2,8) { $csvSeed.ToLowerInvariant() } elseif ($_ -eq 6) { 'INVALID-SEED-DO-NOT-LOG!' } else { '' })}
})
$csvMap = @{}
foreach ($row in $csvRows) { $csvMap[[string]$row.id] = $row }

$merged = Merge-ITGluePasswordExportValues $fixtures['4'] @{password='stale';otp_secret=''}
Assert-Otp ($merged.attributes.otp_secret -ceq $apiSeed -and $merged.attributes.password -ceq 'api-value-4') 'A blank CSV seed or stale password replaced API credentials.'
Assert-Otp ($merged.relationships.fixture -eq 'retained' -and $fixtures['4'].attributes.otp_secret -ceq $apiSeed) 'Credential merging lost relationships or changed the source object.'
$merged = Merge-ITGluePasswordExportValues $fixtures['2'] $csvMap['2']
Assert-Otp ($merged.attributes.otp_secret -ceq $csvSeed.ToLowerInvariant() -and [string]::IsNullOrEmpty($fixtures['2'].attributes.otp_secret)) 'CSV seeds were not merged without changing the source.'
foreach ($enabled in @($false, 'false', '0', $null)) {
    Assert-Otp (-not (Test-ITGluePasswordHasOtp @{attributes=@{'otp-enabled'=$enabled}})) 'A false/missing OTP flag enabled standalone routing.'
}
Assert-Otp (Test-ITGluePasswordHasOtp @{attributes=@{otp_secret=$apiSeed}}) 'An API seed without an enabled flag was overlooked.'
$flagMerge = Merge-ITGluePasswordExportValues $fixtures['1'] @{'otp-enabled'=$true}
Assert-Otp ($flagMerge.attributes.'otp-enabled' -eq $true -and -not $fixtures['1'].attributes.'otp-enabled') 'An OTP flag from detail metadata was lost or mutated the index source.'

$apiCalls = [System.Collections.Generic.List[string]]::new()
$failedRequests = @{}
$metadataOnlyRequests = @{}
function Get-ITGluePasswordsWithRetry {
    param($Id, $Include, $RequestGate)
    $apiCalls.Add([string]$Id)
    if ($failedRequests.ContainsKey([string]$Id) -or -not $fixtures.ContainsKey([string]$Id)) { throw 'Simulated missing metadata' }
    if ($metadataOnlyRequests.ContainsKey([string]$Id)) {
        $copy=$fixtures[[string]$Id] | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $copy.attributes.PSObject.Properties.Remove('password')
        return @{data=$copy}
    }
    @{data=$fixtures[[string]$Id]}
}
$assets = @(101..106 | ForEach-Object {
    $parentId = $_
    $traits = switch ($parentId) {
        101 { @{credential=[pscustomobject]@{values=@(@{id='1'},@{resource_id='2'})};other='3'} }
        102 { @{credential='4'} }
        103 { @{credential='5'} }
        104 { @{credential='6'} }
        105 { @{credential=@('7','8')} }
        106 { @{credential='11'} }
    }
    [pscustomobject]@{
        Name="Asset $parentId";PreparationIndex=$parentId;ITGID=[string]$parentId;HuduID=$parentId+900
        HuduObject=[pscustomobject]@{company_id=9;asset_layout_id=1;company_name='Lab';url="/assets/$($parentId+900)"}
        ITGObject=[pscustomobject]@{attributes=[pscustomobject]@{name="Asset $parentId";'organization-id'=1;'flexible-asset-type-id'=1;'resource-url'="https://fixture.invalid/1/assets/1-layout/records/$parentId";traits=[pscustomobject]$traits}}
        Imported='Created-By-Script'
    }
})
$plan = Get-ITGlueEmbeddedPasswordFieldPlan -Value $assets[0].ITGObject.attributes.traits.credential -Asset $assets[0] -FieldName Credential -PasswordExportMap $csvMap
Assert-Otp ($plan.UseStandalonePasswords -and $plan.Passwords.Count -eq 2 -and ($apiCalls -join ',') -eq '1,2') 'The last OTP password did not move the whole field, or dictionary IDs were lost.'
$plan = Get-ITGlueEmbeddedPasswordFieldPlan -Value @('1','1') -Asset $assets[0] -PasswordExportMap $csvMap
Assert-Otp (-not $plan.UseStandalonePasswords -and $plan.Passwords.Count -eq 1) 'A non-OTP password was duplicated or unnecessarily moved.'
$plan = Get-ITGlueEmbeddedPasswordFieldPlan -Value @('1','99') -Asset $assets[0] -PasswordExportMap @{'99'=@{password='csv-only';otp_secret=$csvSeed}}
Assert-Otp ($plan.UseStandalonePasswords -and $plan.Passwords.Count -eq 2 -and $plan.Passwords[1].attributes.password -eq 'csv-only') 'A metadata failure lost CSV credentials or wrote an uncertain field inline.'
Assert-Otp (($plan.Messages -join ' ') -notmatch "$apiSeed|$csvSeed|csv-only") 'Field diagnostics disclosed credentials.'

$sourceFields = @('credential','other' | ForEach-Object {
    [pscustomobject]@{id=$_;attributes=[pscustomobject]@{kind='Password';name=$_;'name-key'=$_;required=$false;'show-in-list'=$false;order=1;hint=''}}
})
$apiCalls.Clear()
$layoutOmissions = Get-ITGluePasswordLayoutOmissions -Fields $sourceFields -Assets (@($assets[5].ITGObject) + @($assets[0..4].ITGObject)) -PasswordExportMap $csvMap -PasswordMetadataMap $fixtures
Assert-Otp ($layoutOmissions.Count -eq 1 -and $layoutOmissions['credential'] -eq 'TOTP') 'Layout eligibility omitted a non-OTP field or retained an OTP field.'
Assert-Otp ($apiCalls.Count -eq 0) 'Layout eligibility ignored available password index metadata and refetched every password.'
$scopedOmissions = Get-ITGluePasswordLayoutOmissions -Fields $sourceFields -Assets @($assets[5].ITGObject) -PasswordExportMap $csvMap -PasswordMetadataMap $fixtures
Assert-Otp ($scopedOmissions.Count -eq 0) 'OTP on an out-of-scope asset caused a layout field to be omitted.'
$missingMetadataAsset = [pscustomobject]@{attributes=[pscustomobject]@{name='Missing metadata';traits=@{credential='99'};'resource-url'='https://fixture.invalid/1/assets/1-layout/records/999';'organization-id'=1}}
$unknownOmissions = Get-ITGluePasswordLayoutOmissions -Fields $sourceFields -Assets @($missingMetadataAsset) -PasswordExportMap $csvMap -PasswordMetadataMap $fixtures
Assert-Otp ($unknownOmissions['credential'] -eq 'Password metadata unavailable') 'Unavailable OTP metadata left an uncertain password field in the layout.'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "embedded-otp-test-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $tempRoot
$moduleFile = Join-Path $tempRoot 'OtpFixture.psm1'
try {
    $fixtures | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $tempRoot 'fixtures.json')
    @'
$script:fixtures = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures.json') -Raw | ConvertFrom-Json -AsHashtable
function Add-ITGlueBaseURI { param($base_uri) }
function Add-ITGlueAPIKey { param($ApiKey) }
function Get-ITGluePasswords {
    [CmdletBinding()]
    param($id, $include)
    if (-not $script:fixtures.ContainsKey([string]$id)) { throw 'Unexpected fixture password ID' }
    @{data=($script:fixtures[[string]$id] | ConvertTo-Json -Depth 20 | ConvertFrom-Json)}
}
Export-ModuleMember -Function Get-ITGluePasswords,Add-ITGlueBaseURI,Add-ITGlueAPIKey
'@ | Set-Content -LiteralPath $moduleFile
    $publicPath = Join-Path $repoRoot 'Public'
    $preparationCode = Get-Content -LiteralPath (Join-Path $publicPath 'Invoke-FastFlexibleAssetFieldPreparation.ps1') -Raw
    $preparationCode = $preparationCode.Replace('Import-Module ITGlueAPIv2 -ErrorAction SilentlyContinue', "Import-Module '$($moduleFile.Replace("'", "''"))' -ErrorAction Stop")
    $preparationCode = $preparationCode.Replace('$PSScriptRoot', "'$($publicPath.Replace("'", "''"))'")
    . ([scriptblock]::Create($preparationCode))
    # Exercise the production field builder and the exact layout API payload.
    $main = Get-Content -LiteralPath (Join-Path $repoRoot 'ITGlue-Hudu-Migration.ps1') -Raw
    $layoutStart = $main.IndexOf('            $UpdateLayoutFields = foreach ($ITGField in $FlexLayoutFields)', [StringComparison]::Ordinal)
    $layoutEnd = $main.IndexOf('            $UpdatedLayout = Get-HuduAssetLayouts', $layoutStart, [StringComparison]::Ordinal)
    Assert-Otp ($layoutStart -ge 0 -and $layoutEnd -gt $layoutStart) 'Could not locate the production layout field builder.'
    $UpdateLayout = [pscustomobject]@{ITGID=1;HuduID=1;Name='Lab layout';HuduObject=@{Name='Lab layout';icon='fas fa-key';color='#000000';icon_color='#ffffff'}}
    $FlexLayoutFields=$sourceFields; $PasswordLayoutOmissions=$layoutOmissions; $fullyPopulated=@{}
    $AllFields=[System.Collections.ArrayList]::new()
    $layoutWrites=[System.Collections.Generic.List[object]]::new()
    function Set-HuduAssetLayout {
        param($id,$name,$icon,$color,$icon_color,$include_passwords,$include_photos,$include_comments,$include_files,$fields)
        $layoutWrites.Add(@($fields))
    }
    . ([scriptblock]::Create($main.Substring($layoutStart,$layoutEnd-$layoutStart))) 6>$null
    Assert-Otp ($layoutWrites.Count -eq 1 -and $layoutWrites[0].Count -eq 1 -and $layoutWrites[0][0].label -eq 'other' -and $layoutWrites[0][0].field_type -eq 'Password') 'The Hudu layout payload retained the ineligible password field or removed a valid field.'
    $omittedField = $AllFields | Where-Object ITGParsedName -eq 'credential'
    Assert-Otp (-not $omittedField.Supported -and $null -eq $omittedField.HuduLayoutField -and $omittedField.PasswordDestination -eq 'Standalone password') 'Omitting a layout field lost the source mapping or standalone routing decision.'
    # Saved field mappings must keep the layout-wide decision after a resume.
    $fields = @($AllFields | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
    $prepared = @(Invoke-FastFlexibleAssetFieldPreparation -Assets @($assets[0..3] + $assets[5]) -AllFields $fields -ITGPasswordsRaw $csvRows -ITGKey 'fake' -ITGAPIEndpoint 'https://example.invalid' -ThrottleLimit 4)
    Assert-Otp ($prepared.Count -eq 5 -and @($prepared | Where-Object Status -ne 'prepared').Count -eq 0) "Parallel password preparation failed: $($prepared.Error -join '; ')"
    foreach ($result in $prepared) {
        $wire = @{}
        foreach ($entry in $result.AssetUpdateRequest.Fields) { foreach ($key in $entry.Keys) { $wire[$key] = $entry[$key] } }
        Assert-Otp (-not $wire.ContainsKey('credential')) 'An OTP field was also populated inline.'
        if ($result.Index -eq 101) { Assert-Otp ($wire.other -eq 'api-value-3') 'Moving one field changed a separate non-OTP password field or lost the API password value.' }
        Assert-Otp ($result.ManualActions.Count -eq 0) 'Whole-field OTP routing generated additional-password review actions.'
    }
    $fieldMappings = @($prepared | ForEach-Object {$_.MatchedAssetPasswords})
    Assert-Otp ($fieldMappings.Count -eq 7 -and @($fieldMappings | Where-Object Imported -eq 'Pending standalone').Count -eq 6) 'Preparation lost passwords or marked standalone passwords as already imported.'
    Assert-Otp (@($fieldMappings | Where-Object { $_.Destination -eq 'Standalone password' -and ($_.HuduID -or $_.Matched) }).Count -eq 0) 'A pending standalone password was reported as migrated.'
    Assert-Otp (@($fieldMappings | Where-Object { $_.ITGID -eq '11' -and $_.Imported -eq 'Pending standalone' }).Count -eq 1) 'An asset without OTP still wrote to a field omitted because another asset had OTP.'

    # Both serial entry points use the same OTP decision without calling a live service.
    $AllFields=$fields; $ITGPasswordsRaw=$csvRows
    foreach ($entryPoint in 'Start-FlexibleAssetContents','Start-FlexibleAssetContentsExample') {
        $MatchedAssetPasswords=[System.Collections.ArrayList]::new(); $ManualActions=[System.Collections.ArrayList]::new()
        function Set-HuduAsset { param($asset_id,$name,$company_id,$asset_layout_id,$fields) Assert-Otp (-not $fields.ContainsKey('credential')) 'Serial import populated an OTP password field.'; @{asset=$assets[1].HuduObject} }
        $null = & $entryPoint $assets[5] 6>$null
        Assert-Otp ($MatchedAssetPasswords.Count -eq 1 -and $MatchedAssetPasswords[0].Imported -eq 'Pending standalone') "Serial OTP routing failed in $entryPoint."
    }

    # Execute the actual CSV/API merge and password creation statements, with all
    # network-facing commands replaced. Do not dot-source the migration setup.
    $main = Get-Content -LiteralPath (Join-Path $repoRoot 'ITGlue-Hudu-Migration.ps1') -Raw
    $start = $main.IndexOf('    $IdOrganizationMap = @{}', [StringComparison]::Ordinal)
    $end = $main.IndexOf('    # Save the results to resume from if needed', $start, [StringComparison]::Ordinal)
    Assert-Otp ($start -ge 0 -and $end -gt $start) 'Could not locate the production password import statements.'
    $passwordImport = [scriptblock]::Create($main.Substring($start,$end-$start))
    $created = [System.Collections.Generic.List[object]]::new()
    $warningMessages = [System.Collections.Generic.List[string]]::new()
    $MatchedAssetPasswords = $fieldMappings
    $wrongOrg = [pscustomobject]@{ITGID='101';HuduID=9998;ITGObject=@{attributes=@{'organization-id'=2}}}
    $traitCollision = [pscustomobject]@{ITGID='11';HuduID=9999;ITGObject=@{attributes=@{'organization-id'=1}}}
    $MatchedAssets = @($wrongOrg,$traitCollision) + $assets
    $MatchedWebsites = @()
    $ITGPasswords = @($fixtures.Values | Where-Object id -ne '11' | ForEach-Object {
        $copy = $_ | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $copy.attributes.PSObject.Properties.Remove('password')
        $copy.attributes.PSObject.Properties.Remove('otp_secret')
        $copy
    })
    $CompaniesToMigrate = @([pscustomobject]@{CompanyName='Lab';ITGCompanyObject=@{id=1};HuduCompanyObject=@{id=9;url='/companies/9'}})
    $ManualActions = [System.Collections.ArrayList]::new()
    $PasswordsInCSV = [System.Collections.ArrayList]::new()
    $PasswordsNotInCSV = [System.Collections.ArrayList]::new()
    $ImportPasswords=$true; $ImportFlexibleAssets=$true; $AllowEmptyPasswords=$true; $ImportsMigrated=0
    function Get-ImportMode { param($ImportName) if (-not $ImportPasswords) { throw 'Ordinary password import is disabled; do not prompt to enable it.' }; 'A' }
    function Confirm-Import { param($ImportObjectName,$ImportObject,$ImportSetting) }
    function Get-ITGlueAccessData { param($Response) $Response.data }
    function Write-TimedMessage { param($Timeout,$Message,$DefaultResponse) }
    function Find-MigratedItem { param($ITGID) if ($ITGID -eq 900) { @{HuduID=9009} } else { throw 'Unexpected non-trait parent lookup' } }
    $passwordWrites=[System.Collections.Generic.List[object]]::new()
    function New-HuduPassword {
        param($name,$company_id,$description,$in_portal,$password,$url,$username,$otpsecret,$passwordable_type,$passwordable_id)
        $copy=@{}; foreach ($key in $PSBoundParameters.Keys) { $copy[$key]=$PSBoundParameters[$key] }
        $created.Add([pscustomobject]$copy)
        $passwordWrites.Add([pscustomobject]$copy)
        @{asset_password=[pscustomobject]@{id=2000+$created.Count;name=$name;url="/passwords/$($created.Count)"}}
    }
    # The main script uses non-strict property access for optional API attributes.
    & {
        Set-StrictMode -Off
        . $passwordImport 3>&1 6>$null | ForEach-Object {
            if ($_ -is [System.Management.Automation.WarningRecord]) { $warningMessages.Add($_.Message) }
        }
    }
    Assert-Otp ($created.Count -eq 9 -and @($created | Where-Object name -eq 'Password 3').Count -eq 0) 'Standalone creation omitted field members or duplicated an inline password.'
    $byName=@{}; foreach ($password in $created) {$byName[$password.name]=$password}
    Assert-Otp ($byName['Password 1'].passwordable_id -eq 1001 -and $byName['Password 2'].passwordable_id -eq 1001) 'Trait IDs or an organization collision were used as parent asset IDs.'
    Assert-Otp ($byName['Password 11'].passwordable_id -eq 1006 -and $byName['Password 11'].password -eq 'api-value-11') 'A non-OTP password from an omitted layout field was not created against its own parent asset.'
    Assert-Otp ($byName['Password 7'].passwordable_id -eq 1005 -and $byName['Password 8'].passwordable_id -eq 1005) 'Fallback grouping moved only the OTP member of a field.'
    Assert-Otp (@($created | Where-Object { $_.company_id -ne 9 -or $_.passwordable_type -ne 'Asset' }).Count -eq 0) 'Standalone passwords lost their company or asset attachment type.'
    Assert-Otp ($byName['Password 2'].otpsecret -ceq $csvSeed -and $byName['Password 4'].otpsecret -ceq $apiSeed -and $byName['Password 9'].otpsecret -ceq $apiSeed) 'CSV, cached API, or uncached API OTP seeds were lost during creation.'
    Assert-Otp ($byName['Password 1'].password -ceq 'api-value-1' -and $byName['Password 9'].passwordable_id -eq 9009) 'API password values or configuration password attachments regressed.'
    $otpActions = @($ManualActions | Where-Object Type -eq 'Password - TOTP')
    Assert-Otp ($otpActions.Count -eq 2 -and @($otpActions | Where-Object {-not $_.HuduID -or $_.Hudu_URL -notlike '/passwords/*'}).Count -eq 0) 'Missing/invalid OTP seeds were not reported with the created password links.'
    Assert-Otp (($otpActions | ConvertTo-Json -Depth 10) -notmatch "$apiSeed|$csvSeed|INVALID-SEED-DO-NOT-LOG|api-value|notes-") 'OTP manual actions disclosed credentials or private notes.'
    Assert-Otp (($warningMessages -join ' ') -notmatch "$apiSeed|$csvSeed|INVALID-SEED-DO-NOT-LOG|api-value|notes-") 'OTP warnings disclosed credentials or private notes.'
    $parentActions = @($ManualActions | Where-Object Type -eq 'Asset password field')
    Assert-Otp ($parentActions.Count -eq 1 -and $parentActions[0].Data -match 'Password ID: 10' -and -not $parentActions[0].HuduID) 'A password with no migrated parent was created unattached or omitted from manual review.'
    Assert-Otp (@($fieldMappings | Where-Object { $_.Destination -eq 'Standalone password' -and (-not $_.Matched -or $_.Imported -ne 'Created-By-Script' -or [int]$_.HuduID -lt 2000) }).Count -eq 0) 'Standalone field mappings were not updated after password creation.'

    $missingParent = [pscustomobject]@{ITGID='2';ITGObject=$fixtures['2']}
    Assert-Otp ($null -eq (Resolve-ITGlueFlexibleAssetPasswordParent $missingParent @($wrongOrg,$traitCollision))) 'A missing parent resolved across organizations or via the trait ID.'

    $runPasswordScenario = {
        param([bool]$ImportPasswordRecords, [bool]$ImportAssetRecords, [object[]]$Mappings, [object[]]$Records, [object[]]$ExportRows)
        Set-StrictMode -Off
        $created=[System.Collections.Generic.List[object]]::new()
        $warningMessages=[System.Collections.Generic.List[string]]::new()
        $MatchedAssetPasswords=@($Mappings | ConvertTo-Json -Depth 30 | ConvertFrom-Json)
        foreach ($mapping in $MatchedAssetPasswords) {
            if ($mapping.Destination -eq 'Standalone password') { $mapping.HuduID=''; $mapping.Matched=$false; $mapping.Imported='Pending standalone' }
        }
        $ITGPasswords=@($Records | ConvertTo-Json -Depth 30 | ConvertFrom-Json)
        $ITGPasswordsRaw=@($ExportRows)
        $PasswordsInCSV=[System.Collections.ArrayList]::new()
        $PasswordsNotInCSV=[System.Collections.ArrayList]::new()
        $ManualActions=[System.Collections.ArrayList]::new()
        $ImportPasswords=$ImportPasswordRecords; $ImportFlexibleAssets=$ImportAssetRecords; $ImportsMigrated=0
        $apiCalls.Clear()
        . $passwordImport 3>&1 6>$null | ForEach-Object {
            if ($_ -is [System.Management.Automation.WarningRecord]) { $warningMessages.Add($_.Message) }
        }
        [pscustomobject]@{Created=@($created);Warnings=@($warningMessages);ManualActions=@($ManualActions);FieldMappings=@($MatchedAssetPasswords);Passwords=@($MatchedPasswords);ApiCalls=@($apiCalls)}
    }
    $metadataRows = @($fixtures.Values | ForEach-Object {
        $copy=$_ | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $copy.attributes.PSObject.Properties.Remove('password')
        $copy.attributes.PSObject.Properties.Remove('otp_secret')
        $copy
    })
    $assetOnly = & $runPasswordScenario $false $true $fieldMappings $metadataRows $csvRows

    # Preparation failed, then the detail endpoint recovered before password import.
    # A previously merged seed must survive even when the CSV is now unavailable.
    $fixtures['12']=New-PasswordFixture 12 19 106 $true
    $failedRequests['12']=$true
    $failedPlan=Get-ITGlueEmbeddedPasswordFieldPlan -Value '12' -Asset $assets[5] -FieldName credential -PasswordExportMap @{'12'=@{otp_secret=$csvSeed}}
    $failedRequests.Remove('12')
    $unresolvedMapping=[pscustomobject]@{ITGID='12';Name='Password 12';HuduID='';ParentHuduID=1006;Matched=$false;Imported='Pending standalone';Destination='Standalone password';ITGObject=$failedPlan.Passwords[0]}
    $metadata12=$fixtures['12'] | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $metadata12.attributes.PSObject.Properties.Remove('password')
    $metadata12.attributes.PSObject.Properties.Remove('otp_secret')
    $recovered = & $runPasswordScenario $true $true @($unresolvedMapping) @($metadata12) @()
    Assert-Otp ($assetOnly.Created.Count -eq 6 -and @($assetOnly.Created | Where-Object name -in @('Password 7','Password 8','Password 9')).Count -eq 0) 'Disabling ordinary password import dropped routed asset passwords or imported unrelated passwords.'
    Assert-Otp ($assetOnly.ApiCalls.Count -eq 0 -and @($assetOnly.Passwords | Where-Object ITGID -eq '9').Count -eq 1) 'Asset-only import fetched unrelated credentials or removed skipped password metadata from reporting.'
    Assert-Otp ($recovered.ApiCalls.Count -eq 1 -and $recovered.ApiCalls[0] -eq '12' -and $recovered.Created[0].password -eq 'api-value-12' -and $recovered.Created[0].otpsecret -ceq $csvSeed) 'An unresolved cache entry bypassed hydration or lost its cached OTP seed.'

    $bothDisabled = & $runPasswordScenario $false $false $fieldMappings $metadataRows $csvRows
    Assert-Otp ($bothDisabled.Created.Count -eq 0 -and $bothDisabled.ApiCalls.Count -eq 0) 'Disabling both imports still migrated or hydrated passwords.'
    $writesBeforeFailure=$passwordWrites.Count
    $failedRequests['12']=$true
    $detailFailure=$null
    try { $null = & $runPasswordScenario $true $true @($unresolvedMapping) @($metadata12) @() }
    catch { $detailFailure=$_ }
    finally { $failedRequests.Remove('12') }
    Assert-Otp ($null -ne $detailFailure -and $detailFailure.Exception.Message -match 'Simulated missing metadata' -and $passwordWrites.Count -eq $writesBeforeFailure) 'A repeated hydration failure created a placeholder or was marked migrated.'
    $metadataOnlyRequests['12']=$true
    $missingValueFailure=$null
    try { $null = & $runPasswordScenario $true $true @($unresolvedMapping) @($metadata12) @() }
    catch { $missingValueFailure=$_ }
    finally { $metadataOnlyRequests.Remove('12') }
    Assert-Otp ($null -ne $missingValueFailure -and $missingValueFailure.Exception.Message -match 'returned no password attribute' -and $passwordWrites.Count -eq $writesBeforeFailure) 'A detail response without a password attribute was treated as a confirmed empty password.'

    # Successfully retrieved empty/vaulted values still honor AllowEmptyPasswords.
    $fixtures['13']=New-PasswordFixture 13 20 106
    $fixtures['13'].attributes.password=$null
    $vaultMapping=[pscustomobject]@{ITGID='13';Name='Password 13';HuduID='';ParentHuduID=1006;Matched=$false;Imported='Pending standalone';Destination='Standalone password';ITGObject=$fixtures['13']}
    $vaulted = & $runPasswordScenario $true $true @($vaultMapping) @($fixtures['13']) @()
    Assert-Otp ($vaulted.ApiCalls.Count -eq 1 -and $vaulted.Created.Count -eq 1 -and $vaulted.Created[0].password -eq 'A256GCM.WAS-BLANK-REPLACE-WITH-REAL-PASSWORD') 'A successfully retrieved empty/vaulted password no longer honored the explicit placeholder setting.'

    $staleIndex=$fixtures['5'] | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $staleIndex.attributes.'otp-enabled'=$false
    $staleIndex.attributes.PSObject.Properties.Remove('password')
    $staleIndex.attributes.PSObject.Properties.Remove('otp_secret')
    $cachedOtp = & $runPasswordScenario $true $true @($fieldMappings | Where-Object ITGID -eq '5') @($staleIndex) @()
    Assert-Otp ($cachedOtp.Created.Count -eq 1 -and @($cachedOtp.ManualActions | Where-Object Type -eq 'Password - TOTP').Count -eq 1) 'OTP-enabled detail metadata was lost when an earlier index response reported false.'
    Write-Output "Passed $checks embedded password OTP checks (offline)."
} finally {
    # Delete only the known temporary files and then the empty test directory.
    foreach ($name in 'OtpFixture.psm1','fixtures.json') { Remove-Item -LiteralPath (Join-Path $tempRoot $name) -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $tempRoot -ErrorAction SilentlyContinue
}
