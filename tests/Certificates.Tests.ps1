#requires -Version 7.5.1
# Offline parser, scoped job, version gate, API failure, secret handling and resume checks.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.Management, Microsoft.PowerShell.Utility
$PSModuleAutoLoadingPreference = 'None'
$repoRoot = Split-Path $PSScriptRoot -Parent
. "$repoRoot/Public/CompanyMatching.ps1"
# Load the job's helper definitions without executing the migration.
$tokens=$null; $parseErrors=$null
$jobAst=[Management.Automation.Language.Parser]::ParseFile("$repoRoot/Public/Jobs/Sync-Certificates.ps1", [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw 'The certificate job failed to parse.' }
foreach ($definition in $jobAst.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] }) {
    . ([scriptblock]::Create($definition.Extent.Text))
}
$checks = 0
function Assert-Certificate {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}
function New-CertificateFixture {
    param([int]$ID=1, [string]$CommonName='server.example.com', [string[]]$Names=@('server.example.com'),
        [string]$Purpose='1.3.6.1.5.5.7.3.1', [switch]$CA, [switch]$WithKey, [switch]$Expired, [string]$Organization='Source')
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    $cert = $null
    try {
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$CommonName, OU=Test OU, O=Certificate Organization, C=US", $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new([bool]$CA, $false, 0, $true))
        if ($Purpose) {
            $oids = [Security.Cryptography.OidCollection]::new()
            $null = $oids.Add([Security.Cryptography.Oid]::new($Purpose))
            $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids, $false))
        }
        if ($Names.Count) {
            $san = [Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
            foreach ($name in $Names) {
                $ip = $null
                if ([net.ipaddress]::TryParse($name, [ref]$ip)) { $san.AddIpAddress($ip) } else { $san.AddDnsName($name) }
            }
            $request.CertificateExtensions.Add($san.Build())
        }
        $cert = if ($Expired) { $request.CreateSelfSigned([datetimeoffset]::UtcNow.AddDays(-20), [datetimeoffset]::UtcNow.AddDays(-1)) }
            else { $request.CreateSelfSigned([datetimeoffset]::UtcNow.AddDays(-1), [datetimeoffset]::UtcNow.AddDays(30)) }
        [pscustomobject]@{ id=[string]$ID;organization=$Organization;name=$CommonName;host='';certificate=$cert.ExportCertificatePem();private_key=$(if ($WithKey) {$rsa.ExportPkcs8PrivateKeyPem()} else {''});certificate_signing_request='';notes='';intermediate_chain='' }
    } finally { if ($cert) {$cert.Dispose()}; $rsa.Dispose() }
}

$server = New-CertificateFixture -WithKey
$plan = Get-ITGlueCertificatePlan $server
Assert-Certificate ($plan.Status -eq 'Ready' -and $plan.Website -eq 'https://server.example.com') 'Server CN/SAN planning failed.'
Assert-Certificate ($plan.Fingerprint.Length -eq 64 -and $plan.HasPrivateKey) 'Certificate identity/key presence was lost.'
Assert-Certificate ($plan.OU -eq 'Test OU' -and $plan.SubjectOrganization -eq 'Certificate Organization' -and $plan.Country -eq 'US' -and $plan.EKU) 'Subject organization/country or EKU metadata was not parsed.'
Assert-Certificate ($plan.TrackingMode -eq 'website' -and $plan.DisableNetworkChecks) 'Certificate should use SSL-only website tracking.'
foreach ($case in @(
    @{CommonName='*.example.com';Names=@('*.example.com');Expected='https://wildcard.example.com'},
    @{CommonName='intranet.local';Names=@('intranet.local');Expected='https://intranet.local'},
    @{CommonName='localhost';Names=@('localhost');Expected='https://localhost'},
    @{CommonName='10.0.0.5';Names=@('10.0.0.5');Expected='https://10.0.0.5'},
    @{CommonName='::1';Names=@('::1');Expected='https://[::1]'}
)) {
    $expected = $case.Expected; $args = @{} + $case; $args.Remove('Expected')
    $item = Get-ITGlueCertificatePlan (New-CertificateFixture @args)
    Assert-Certificate ($item.Status -eq 'Ready' -and $item.Website -eq $expected) "Host planning failed for $expected."
}
$item = Get-ITGlueCertificatePlan (New-CertificateFixture -CA)
Assert-Certificate ($item.Status -eq 'Ready') 'CA certificate was excluded locally.'
foreach ($purpose in @('1.3.6.1.5.5.7.3.2','1.3.6.1.5.5.7.3.3','1.3.6.1.5.5.7.3.4')) {
    Assert-Certificate ((Get-ITGlueCertificatePlan (New-CertificateFixture -Purpose $purpose)).Status -eq 'Ready') 'Non-server EKU was excluded locally.'
}
Assert-Certificate ((Get-ITGlueCertificatePlan (New-CertificateFixture -Purpose '')).Status -eq 'Ready') 'Unrestricted EKU was rejected.'
Assert-Certificate ((Get-ITGlueCertificatePlan (New-CertificateFixture -Expired)).Reason -like '*expired*') 'Expired certificate was not retained/flagged.'
Assert-Certificate ((Get-ITGlueCertificatePlan (New-CertificateFixture -CommonName 'Display Name' -Names @('a.example.com','b.example.com'))).Website -eq 'https://a.example.com') 'A multiple-SAN certificate was excluded.'
$bad = $server.PSObject.Copy(); $bad.host='wrong.example.com'
Assert-Certificate ((Get-ITGlueCertificatePlan $bad).Website -eq 'https://wrong.example.com') 'Exported mismatched hostname was excluded.'
foreach ($address in @('https://1.1.1.1','https://switch-01')) {
    $bad.host=$address
    Assert-Certificate ((Get-ITGlueCertificatePlan $bad).Website -eq $address) 'IP/device website address was discarded.'
}
$bad = $server.PSObject.Copy(); $bad.certificate='not PEM'
Assert-Certificate ((Get-ITGlueCertificatePlan $bad).Status -eq 'Ready') 'Unparseable PEM was excluded locally.'
$bad.certificate = $server.certificate + "`n" + $server.private_key
Assert-Certificate ((Get-ITGlueCertificatePlan $bad).Status -eq 'Ready') 'Combined PEM was excluded.'
$material=Get-ITGlueCertificateMaterial $bad
Assert-Certificate ($material.Certificate -notlike '*PRIVATE KEY*' -and $material.PrivateKey -ceq $server.private_key) 'Combined private key was not separated.'
foreach ($value in @('user:password@example.com','https://user:password@example.com','ftp://example.com','a..com','-bad.com','example.com/path','*.')) {
    Assert-Certificate ($null -eq (ConvertTo-HuduCertificateAddress $value)) "Invalid URL was accepted: $value."
}

$script:sites = @(); $script:keys = @(); $script:relations = @(); $script:writes = 0; $script:reads = 0
$script:failWebsite = $false; $script:failKey = $false; $script:failRelation = $false; $script:relationNoResponse=$false; $script:partialRead = $false; $script:failArchive = $false; $script:failAllWebsites = $false; $script:nextSiteID=100
$script:requestOptions=[pscustomobject]@{SkipPostRetry=$false;SkipRetry=$false;ErrorMode='Throw'}
$script:requestOptionCalls=0;$script:websiteCommitThenError='';$script:websiteAttempts=0;$script:websiteFailRefresh=$false;$script:passwordListOmitsValue=$false;$script:relationCommitThenError=$false
$script:omitAttachmentOnCreate=$false;$script:attachmentWriteFailure=$false;$script:attachmentResponse='Normal'
$script:passwordResponseShape='Wrapped';$script:passwordCreateResponse='Normal';$script:passwordDetailMode='Normal'
$script:readFailureTargets=@()
function Test-SilentReadFailure {
    param([string]$Target)
    if ($Target -notin $script:readFailureTargets) { return $false }
    # Match HuduAPI transport failures: skip policies override ErrorMode,
    # returning null under Silent even when the caller uses ErrorAction Stop.
    if ($script:requestOptions.SkipRetry -or $script:requestOptions.ErrorMode -eq 'Silent') { return $true }
    throw "Simulated $Target read failure."
}
foreach ($emptyResponse in @(@{asset_passwords=@()},[pscustomobject]@{asset_passwords=@()},@{asset_password=$null},[pscustomobject]@{asset_password=@()})) {
    Assert-Certificate (@(ConvertFrom-HuduCertificatePasswordResponse -Response $emptyResponse).Count -eq 0) 'An empty password wrapper was treated as a password record.'
}
function Format-PasswordResponseFixture {
    param($Records, [switch]$Collection)
    if ($script:passwordResponseShape -eq 'Raw') { return $Records }
    $name=if ($Collection) {'asset_passwords'} else {'asset_password'}
    if ($script:passwordResponseShape -eq 'Nested') {
        return [pscustomobject]@{ $name=@($Records | ForEach-Object { @{asset_password=@($_)} }) }
    }
    return [pscustomobject]@{ $name=$Records }
}
function Set-HuduRequestOption {
    [CmdletBinding()]param([bool]$SkipPostRetry,[bool]$SkipRetry,[ValidateSet('Continue','Silent','Throw')][string]$ErrorMode)
    $script:requestOptionCalls++
    if ($PSBoundParameters.ContainsKey('SkipPostRetry')) { $script:requestOptions.SkipPostRetry=$SkipPostRetry }
    if ($PSBoundParameters.ContainsKey('SkipRetry')) {
        $script:requestOptions.SkipRetry=$SkipRetry
        if (-not $PSBoundParameters.ContainsKey('ErrorMode')) { $script:requestOptions.ErrorMode=if ($SkipRetry) {'Silent'} else {'Continue'} }
    }
    if ($PSBoundParameters.ContainsKey('ErrorMode')) { $script:requestOptions.ErrorMode=$ErrorMode }
    [pscustomobject]@{SkipPostRetry=$script:requestOptions.SkipPostRetry;SkipRetry=$script:requestOptions.SkipRetry;ErrorMode=$script:requestOptions.ErrorMode}
}
function Get-HuduWebsites {
    [CmdletBinding()]param()
    $script:reads++
    if (Test-SilentReadFailure Websites) { return }
    if ($script:partialRead) { Write-Error 'A page failed.' -ErrorAction Continue }
    @{websites=$script:sites}
}
function New-HuduWebsite {
    [CmdletBinding()]param($CompanyId,$Name,$TrackingMode,$ManualSSL,$SSLCertificate,$DisableUptime,$DisableDNS,$DisableSSL,$DisableWhois,$EnableDMARC,$EnableDKIM,$EnableSPF,$Paused,$Notes)
    Assert-Certificate $script:requestOptions.SkipPostRetry 'Website POST retries were enabled.'
    $script:websiteAttempts++
    if ($script:failAllWebsites -or ($script:failWebsite -and $ManualSSL)) { throw "API rejected $SSLCertificate" }
    Assert-Certificate ($SSLCertificate -notlike '*PRIVATE KEY*') 'SSL API received private key.'
    $script:writes++
    $script:nextSiteID++
    $site=[pscustomobject]@{id=$script:nextSiteID;company_id=$CompanyId;name=$Name;notes=$Notes;manual_ssl=$ManualSSL;ssl_certificate=$SSLCertificate;tracking_mode=$TrackingMode;archived=$false;disable_ssl=$DisableSSL;disable_dns=$DisableDNS;disable_uptime=$DisableUptime;paused=$Paused}
    $script:sites += $site
    if ($script:websiteCommitThenError) {
        if ($script:websiteCommitThenError -eq 'Partial') { $site.manual_ssl=$false; $site.ssl_certificate='' }
        $script:websiteCommitThenError=''
        if ($script:websiteFailRefresh) { $script:partialRead=$true }
        throw 'Simulated lost website response after commit.'
    }
    @{website=$site}
}
function Set-HuduWebsite {
    [CmdletBinding()]param($Id,$ManualSSL,$SSLCertificate,$DisableUptime,$DisableDNS,$DisableSSL,$DisableWhois,$EnableDMARC,$EnableDKIM,$EnableSPF,$Paused,$Notes)
    if ($script:failAllWebsites -or ($script:failWebsite -and $ManualSSL)) { throw 'Website update rejected.' }
    $script:writes++
    $site=$script:sites | Where-Object id -eq $Id
    $site.manual_ssl=$ManualSSL; $site.notes=$Notes; $site.disable_ssl=$DisableSSL
    if ($PSBoundParameters.ContainsKey('DisableUptime')) { $site.disable_uptime=$DisableUptime }
    @{website=$site}
}
function Get-HuduPasswords {
    [CmdletBinding()]param($CompanyId,$Name,$Id)
    $script:reads++
    if (Test-SilentReadFailure Passwords) { return }
    if ($Id) {
        $key=$script:keys | Where-Object id -eq $Id
        $record=[pscustomobject]@{id=$key.id;company_id=$key.company_id;name=$key.name;description=$key.description;password=$key.value;passwordable_type=$key.passwordable_type;passwordable_id=$key.passwordable_id}
        switch ($script:passwordDetailMode) {
            Empty { return }
            WrongCompany { $record.company_id=999 }
            Multiple { return @{asset_password=@($record,$record)} }
            MissingValue { $record.PSObject.Properties.Remove('password') }
        }
        return Format-PasswordResponseFixture -Records $record
    }
    $found=@($script:keys | Where-Object { $_.company_id -eq $CompanyId -and $_.name -eq $Name })
    if ($script:passwordListOmitsValue) { $found=@($found | Select-Object id,company_id,name,description) }
    Format-PasswordResponseFixture -Records $found -Collection
}
function New-HuduPassword {
    [CmdletBinding()]param($CompanyId,$Name,$Password,$Description,$InPortal,$PasswordableType,$PasswordableId)
    Assert-Certificate $script:requestOptions.SkipPostRetry 'Password POST retries were enabled.'
    if (($script:failKey -and $Name -like '* - private key*') -or ($script:failArchive -and $Name -like '* - certificate*')) { throw "API rejected $Password" }
    Assert-Certificate ($InPortal -eq $false -and -not [string]::IsNullOrWhiteSpace($Password)) 'Original material was empty or exposed to portal.'
    $script:writes++
    if ($PasswordableId) { Assert-Certificate ($PasswordableType -ceq 'Asset') 'Asset password was created with an incorrect parent type.' }
    if ($script:omitAttachmentOnCreate) { $PasswordableType='';$PasswordableId=0 }
    $key=[pscustomobject]@{id=($script:keys.Count+200);company_id=$CompanyId;name=$Name;description=$Description;value=$Password;passwordable_type=$PasswordableType;passwordable_id=$PasswordableId}
    $script:keys += $key
    if ($script:passwordCreateResponse -eq 'ErrorAfterCommit') { throw 'Simulated lost password create response.' }
    if ($script:passwordCreateResponse -ne 'Empty') { Format-PasswordResponseFixture -Records $key }
}
function Set-HuduPassword {
    [CmdletBinding()]param($Id,$PasswordableType,$PasswordableId)
    throw 'Certificate attachment must avoid the module setter that double-wraps JSON.'
}
function Invoke-HuduRequest {
    [CmdletBinding()]param($Method,$Resource,$Body)
    $payload=$Body | ConvertFrom-Json -AsHashtable
    Assert-Certificate ($Method -eq 'PUT' -and $Resource -match '^/api/v1/asset_passwords/(\d+)$') 'Attachment used an unexpected endpoint.'
    $Id=[int]$Matches[1]
    Assert-Certificate ($payload.Count -eq 1 -and $payload.ContainsKey('asset_password') -and $payload.asset_password.Count -eq 2 -and
        $payload.asset_password.ContainsKey('passwordable_id') -and $payload.asset_password.ContainsKey('passwordable_type')) 'Password attachment payload is double-wrapped or contains unrelated values.'
    $PasswordableType=$payload.asset_password.passwordable_type;$PasswordableId=$payload.asset_password.passwordable_id
    if ($script:attachmentWriteFailure) { throw 'Password attachment update failed.' }
    $key=$script:keys | Where-Object id -eq $Id
    Assert-Certificate ($PasswordableType -ceq 'Asset' -and $PasswordableId -gt 0 -and -not $key.passwordable_id) 'An existing password parent would be replaced.'
    $script:writes++
    $key.passwordable_type=$PasswordableType;$key.passwordable_id=$PasswordableId
    if ($script:attachmentResponse -eq 'ErrorAfterCommit') { throw 'Simulated lost password attachment response.' }
    if ($script:attachmentResponse -ne 'Empty') { Format-PasswordResponseFixture -Records $key }
}
function New-HuduRelation {
    [CmdletBinding()]param($FromableType,$FromableID,$ToableType,$ToableID,$Description)
    Assert-Certificate $script:requestOptions.SkipPostRetry 'Relation POST retries were enabled.'
    Assert-Certificate ($FromableType -ne 'Asset') 'Asset password fallback used the relations endpoint.'
    if ($script:failRelation) { throw 'Relation failed.' }
    $script:writes++
    $relation=@{id=($script:relations.Count+300);from=$FromableID;to=$ToableID;fromType=$FromableType}
    $script:relations += $relation
    if ($script:relationCommitThenError) { $script:relationCommitThenError=$false; throw 'Simulated lost relation response after commit.' }
    if (-not $script:relationNoResponse) { $relation }
}
$websiteCreateMock=(Get-Command New-HuduWebsite).ScriptBlock
$websiteUpdateMock=(Get-Command Set-HuduWebsite).ScriptBlock
$temp = Join-Path ([IO.Path]::GetTempPath()) "CertificateTests-$([guid]::NewGuid())"
$null = [IO.Directory]::CreateDirectory($temp)
try {
    $source = @([pscustomobject]@{id=10;name='Source'},[pscustomobject]@{id=11;name='Outside'})
    $mapping = @([pscustomobject]@{ITGID=10;HuduID=20;CompanyName='Renamed destination';ITGCompanyObject=@{attributes=@{name='Source'}}})
    $outside = New-CertificateFixture -ID 2 -Organization Outside
    $csv = Join-Path $temp 'ssl-certificates.csv'
    @($server,$outside) | Export-Csv -LiteralPath $csv -NoTypeInformation
    $run = @{CsvPath=$csv;MigrationLogsPath=$temp;CompanyMappings=$mapping;SourceOrganizations=$source;HuduVersion=[version]'2.51.0';CertificatesAsAssets=$false}
    $job = "$repoRoot/Public/Jobs/Sync-Certificates.ps1"
    . $job @run -ImportDomains:$false
    . $job @run -HuduVersion '2.50.99'
    . $job @run -HuduVersion $null
    Assert-Certificate ($script:reads -eq 0 -and $script:writes -eq 0) 'Disabled/version gate touched Hudu.'
    . $job @run -PlanOnly
    Assert-Certificate ($script:requestOptionCalls -eq 0) 'Preview or disabled jobs changed request options.'
    Assert-Certificate ($CertificateMigrationResults.Count -eq 1 -and $CertificateMigrationResults[0].CompanyID -eq 20) 'Scoped CSV mapping failed.'
    Assert-Certificate ($script:reads -eq 0 -and $script:writes -eq 0) 'PlanOnly touched Hudu.'
    Assert-Certificate (-not (Test-Path (Join-Path $temp 'Certificates.json'))) 'PlanOnly changed the live checkpoint.'
    $unknown=$outside.PSObject.Copy();$unknown.id=4;$unknown.organization='Not in matched companies'
    @($server,$outside,$unknown) | Export-Csv -LiteralPath $csv -NoTypeInformation
    . $job @run -PlanOnly
    Assert-Certificate ($CertificateMigrationResults.Count -eq 1 -and $CertificateMigrationResults[0].ITGID -eq '1') 'Names absent from matched companies created out-of-scope review actions.'
    $duplicateMapping=@($mapping)+@([pscustomobject]@{ITGID=12;HuduID=21;CompanyName='Source'})
    . $job @run -CompanyMappings $duplicateMapping -PlanOnly
    Assert-Certificate ($CertificateMigrationResults[0].CompanyID -eq 20) 'A valid name match was blocked by duplicate global names or mapped destinations.'
    @(@{ITGID='4';Name='Old out-of-scope review';Organization=$unknown.organization;CompanyID=0;Status='Review';HuduID=0;KeyStatus='None'}) | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $temp 'Certificates.json')
    . $job @run
    Assert-Certificate (-not $script:requestOptions.SkipPostRetry -and -not $script:requestOptions.SkipRetry -and $script:requestOptions.ErrorMode -eq 'Throw') 'Website mode did not restore the caller request policy.'
    Assert-Certificate ($CertificateMigrationResults[0].Status -eq 'Imported' -and $CertificateMigrationResults[0].KeyStatus -eq 'Imported' -and $CertificateMigrationResults[0].KeyLinked) 'Pair import failed.'
    Assert-Certificate ($script:sites.Count -eq 1 -and $script:keys.Count -eq 1 -and $script:relations.Count -eq 1) 'Native import created redundant archive storage.'
    Assert-Certificate ($script:sites[0].disable_ssl -eq 'false' -and $script:sites[0].disable_uptime -and $script:sites[0].disable_dns -eq 'true') 'SSL-only monitoring flags were wrong.'
    Assert-Certificate ($CertificateMigrationResults[0].ArchiveStatus -eq 'NotNeeded' -and $CertificateMigrationResults[0].CertificatePasswordID -eq 0 -and $script:sites[0].ssl_certificate -ceq $server.certificate) 'Native SSL import changed the certificate or created an unnecessary archive.'
    Assert-Certificate (($script:keys | Where-Object name -like '* - private key').value -ceq $server.private_key) 'Original key text was changed in its archive.'
    Assert-Certificate (@(Get-Content -LiteralPath (Join-Path $temp 'Certificates.json') -Raw | ConvertFrom-Json | Where-Object ITGID -eq 4).Count -eq 0) 'Skipped company left a stale out-of-scope review entry in the checkpoint.'
    $writesBefore = $script:writes
    . $job @run
    Assert-Certificate ($script:writes -eq $writesBefore) 'Resume duplicated a website, key or relation.'
    $snapshot = Get-Content (Join-Path $temp 'Certificates.json') -Raw
    Assert-Certificate ($snapshot -notmatch 'BEGIN (CERTIFICATE|PRIVATE KEY)' -and -not $snapshot.Contains($server.private_key)) 'Checkpoint contains PEM material.'

    # Rotating only the key must retain the old password and migrate each new
    # value, even when the list endpoint omits password bodies.
    $originalKeyID=$CertificateMigrationResults[0].KeyID
    $previousKeyID=$originalKeyID
    $rotated=$server.PSObject.Copy();$script:passwordListOmitsValue=$true
    foreach ($keyValue in @('ROTATED-KEY-ONE','ROTATED-KEY-TWO')) {
        $rotated.private_key=$keyValue;$rotated | Export-Csv -LiteralPath $csv -NoTypeInformation
        . $job @run
        $newKeyID=$CertificateMigrationResults[0].KeyID
        Assert-Certificate ($newKeyID -ne $previousKeyID -and ($script:keys | Where-Object id -eq $newKeyID).value -ceq $keyValue -and
            ($script:keys | Where-Object id -eq $originalKeyID).value -ceq $server.private_key -and $CertificateMigrationResults[0].KeyLinked -and $script:sites.Count -eq 1) 'A changed private key reused old material or lost its relation.'
        $writesBefore=$script:writes
        . $job @run
        Assert-Certificate ($script:writes -eq $writesBefore -and $CertificateMigrationResults[0].KeyID -eq $newKeyID) 'Rotated-key resume created another password or relation.'
        $previousKeyID=$newKeyID
    }
    $script:passwordListOmitsValue=$false

    # Same URL, different source certificate must preserve the first import.
    $conflict = New-CertificateFixture -ID 3
    $conflict | Export-Csv -LiteralPath $csv -NoTypeInformation
    $passwordCountBefore=$script:keys.Count
    . $job @run
    Assert-Certificate ($CertificateMigrationResults[0].Status -eq 'Imported' -and $CertificateMigrationResults[0].Website -like '*3.authenticationkey.invalid' -and $script:sites.Count -eq 2) "A competing certificate was not preserved separately: $($CertificateMigrationResults[0].Website), sites=$($script:sites.Count)."
    Assert-Certificate (@(Get-Content (Join-Path $temp 'Certificates.json') -Raw | ConvertFrom-Json).Count -eq 2) 'Another scope/source checkpoint was lost.'
    Assert-Certificate ($script:keys.Count -eq $passwordCountBefore -and $CertificateMigrationResults[0].KeyStatus -eq 'None' -and $CertificateMigrationResults[0].ArchiveStatus -eq 'NotNeeded') 'Native certificate-only import created unnecessary passwords.'

    $ambiguous = @($source) + @([pscustomobject]@{id=12;name='Source'})
    . $job @run -SourceOrganizations $ambiguous -PlanOnly
    Assert-Certificate ($CertificateMigrationResults[0].Status -eq 'Ready' -and $CertificateMigrationResults[0].CompanyID -eq 20) 'Global duplicate organization names blocked a company already in the matched list.'

    # Failure after website creation retries the key without recreating website.
    $server | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:sites=@();$script:keys=@();$script:relations=@();$script:failKey=$true
    . $job @run -WarningAction SilentlyContinue
    Assert-Certificate ($CertificateMigrationResults[0].HuduID -gt 0 -and $CertificateMigrationResults[0].KeyStatus -eq 'Failed') 'Key failure lost the website checkpoint.'
    $script:failKey=$false; $script:failRelation=$true
    . $job @run -WarningAction SilentlyContinue
    Assert-Certificate ($script:sites.Count -eq 1 -and $script:keys.Count -eq 1 -and -not $CertificateMigrationResults[0].KeyLinked) 'Relation failure duplicated or lost the pair.'
    $script:failRelation=$false
    . $job @run
    Assert-Certificate ($script:sites.Count -eq 1 -and $script:keys.Count -eq 1 -and $CertificateMigrationResults[0].KeyLinked) 'Failed relation could not be resumed.'

    $script:sites=@(); $script:failWebsite=$true
    . $job @run -WarningAction SilentlyContinue
    Assert-Certificate ($CertificateMigrationResults[0].Status -eq 'Imported' -and $CertificateMigrationResults[0].SSLStatus -eq 'Disabled' -and $CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and $CertificateMigrationResults[0].KeyStatus -eq 'Imported') 'SSL rejection did not preserve the pair with an archival website.'
    $snapshot=Get-Content (Join-Path $temp 'Certificates.json') -Raw
    Assert-Certificate ($snapshot -notmatch 'BEGIN (CERTIFICATE|PRIVATE KEY)') 'API failure leaked request material.'
    $script:failWebsite=$false; $script:partialRead=$true
    $writesBefore=$script:writes; $failed=$false
    try { . $job @run 2>$null } catch {$failed=$true}
    Assert-Certificate (-not $failed -and $script:writes -eq $writesBefore -and $CertificateMigrationResults[0].HuduID -eq 0 -and $CertificateMigrationResults[0].ArchiveStatus -eq 'Imported') 'Partial website lookup allowed website writes or lost the archive.'
    $script:partialRead=$false
    $script:failWebsite=$true
    . $job @run
    Assert-Certificate ($script:writes -eq $writesBefore -and $CertificateMigrationResults[0].KeyLinked -and $CertificateMigrationResults[0].ArchiveLinked) 'Website lookup recovery duplicated previously successful links.'
    $script:failWebsite=$false

    # Existing automatic website: keep its notes and public-site monitoring.
    $script:sites=@([pscustomobject]@{id=99;company_id=20;name='https://server.example.com';notes='Keep these notes';manual_ssl=$false;tracking_mode='website';archived=$false;disable_ssl='false';disable_dns='false';disable_uptime=$false;paused='false'})
    . $job @run
    Assert-Certificate ($script:sites.Count -eq 1 -and $script:sites[0].notes.StartsWith('Keep these notes') -and -not $script:sites[0].disable_uptime) 'Existing website notes/monitoring were changed.'
    $script:sites[0].tracking_mode='domain'; $script:sites[0].notes=''
    $writesBefore=$script:writes
    . $job @run
    Assert-Certificate ($CertificateMigrationResults[0].Status -eq 'Imported' -and $CertificateMigrationResults[0].HuduID -ne 99 -and $script:sites[0].tracking_mode -eq 'domain') 'Domain collision was not preserved with a separate certificate website.'
    $script:sites[0].tracking_mode='website';$script:sites[0].archived=$true
    . $job @run
    Assert-Certificate ($CertificateMigrationResults[0].Status -eq 'Imported' -and $CertificateMigrationResults[0].HuduID -ne 99 -and $script:sites[0].archived) 'Archived website collision prevented preservation.'

    # Batch collisions use unique source-ID records, with no source exclusions.
    @($server,$conflict) | Export-Csv -LiteralPath $csv -NoTypeInformation
    . $job @run -PlanOnly
    Assert-Certificate (@($CertificateMigrationResults | Where-Object Status -eq Ready).Count -eq 2 -and @($CertificateMigrationResults.Website | Sort-Object -Unique).Count -eq 2) 'Competing source certificates did not get unique preview addresses.'
    . $job @run
    Assert-Certificate (@($CertificateMigrationResults | Where-Object Status -eq Imported).Count -eq 2) 'Competing source certificates were not imported.'
    $review=$CertificateMigrationResults[0].PSObject.Copy(); $review.ArchiveStatus='Failed'
    $actions = @(Get-HuduCertificateManualActions @($review))
    Assert-Certificate ($actions.Count -eq 1 -and $actions[0].ManualActionKey -like 'CertificateImport:*') 'Archival failures were not exposed as manual actions.'
    Assert-Certificate (($actions | ConvertTo-Json -Depth 10) -notmatch 'BEGIN (CERTIFICATE|PRIVATE KEY)') 'Manual actions contain PEM material.'

    # A fresh disabled-monitoring import must disable SSL as well as network checks.
    $server | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:sites=@()
    . $job @run -DisableWebsiteMonitoring:$true
    Assert-Certificate ($script:sites[0].disable_ssl -eq 'true' -and $script:sites[0].paused -eq 'true') 'Global monitoring preference was ignored.'

    # Unreadable certificate, arbitrary key encoding, and absent optional fields
    # must still be preserved even when every website request fails.
    $opaque=[pscustomobject]@{id=90;organization='Source';certificate='UNPARSED-CERTIFICATE-ORIGINAL';private_key='OPAQUE-PRIVATE-KEY-ORIGINAL'}
    $opaque | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:failAllWebsites=$true
    . $job @run
    Assert-Certificate ($CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and $CertificateMigrationResults[0].KeyStatus -eq 'Imported' -and $CertificateMigrationResults[0].WebsiteStatus -eq 'Failed') 'Website failure lost original material.'
    Assert-Certificate (($script:keys | Where-Object name -like 'ITGlue SSL 90*certificate').value -ceq $opaque.certificate) 'Unparsed certificate archive changed.'
    Assert-Certificate (($script:keys | Where-Object name -like 'ITGlue SSL 90*private key').value -ceq $opaque.private_key) 'Opaque private key was filtered or changed.'
    $actions=@(Get-HuduCertificateManualActions $CertificateMigrationResults)
    Assert-Certificate ($actions.Count -eq 1) 'Failed website creation was not reported despite successful archival.'
    $script:failAllWebsites=$false;$script:failWebsite=$true
    . $job @run
    Assert-Certificate ($CertificateMigrationResults[0].SSLStatus -eq 'Disabled' -and $CertificateMigrationResults[0].KeyLinked -and $CertificateMigrationResults[0].ArchiveLinked) 'Archived originals could not be linked after a website retry.'
    $writesBefore=$script:writes
    . $job @run
    Assert-Certificate ($script:writes -eq $writesBefore) 'Archival-only retry duplicated records or links.'
    Assert-Certificate ($script:sites[-1].notes -like '*Exported host was missing*' -and $script:sites[-1].notes -like '*SSL tracking and automatic refresh disabled*') 'Missing properties/disabled checks were not documented in notes.'
    $existingArchiveID=$CertificateMigrationResults[0].CertificatePasswordID
    $passwordCountBefore=$script:keys.Count
    $script:failWebsite=$false
    . $job @run
    Assert-Certificate ($CertificateMigrationResults[0].SSLStatus -eq 'Imported' -and $CertificateMigrationResults[0].ArchiveStatus -eq 'NotNeeded' -and $script:keys.Count -eq $passwordCountBefore -and @($script:keys | Where-Object id -eq $existingArchiveID).Count -eq 1) 'Native recovery duplicated or deleted the previously saved fallback archive.'

    # A failed public archive save cannot prevent private-key or SSL import.
    $independent=New-CertificateFixture -ID 91 -WithKey
    $independent | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:failArchive=$true; $script:failWebsite=$true
    . $job @run
    Assert-Certificate ($CertificateMigrationResults[0].ArchiveStatus -eq 'Failed' -and $CertificateMigrationResults[0].KeyStatus -eq 'Imported' -and $CertificateMigrationResults[0].WebsiteStatus -eq 'Imported') 'Fallback archive failure prevented independent key/website migration.'
    $script:failArchive=$false
    . $job @run
    Assert-Certificate ($CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and $CertificateMigrationResults[0].ArchiveLinked) 'Failed archive did not recover on retry.'
    $script:failWebsite=$false

    # A key-only row needs no certificate/host/name columns to be retained.
    [pscustomobject]@{id=92;organization='Source';private_key='KEY-ONLY-ORIGINAL'} | Export-Csv -LiteralPath $csv -NoTypeInformation
    . $job @run
    Assert-Certificate ($CertificateMigrationResults[0].KeyStatus -eq 'Imported' -and $CertificateMigrationResults[0].SSLStatus -eq 'Disabled' -and $CertificateMigrationResults[0].HuduID -gt 0) 'Key-only export row was excluded.'

    # Chains/CSRs are retained in the archive, without affecting native SSL input.
    $bundle=$server.PSObject.Copy();$bundle.intermediate_chain='ORIGINAL-CHAIN';$bundle.certificate_signing_request='ORIGINAL-CSR'
    $material=Get-ITGlueCertificateMaterial $bundle
    Assert-Certificate ($material.Archive.Contains('ORIGINAL-CHAIN') -and $material.Archive.Contains('ORIGINAL-CSR') -and $material.Certificate -ceq $server.certificate) 'Chain/CSR archival changed the native certificate.'

    $server | Export-Csv -LiteralPath $csv -NoTypeInformation
    # A module that silently omits 2.51 fields is not allowed to import.
    function New-HuduWebsite { [CmdletBinding()]param($Name) }
    $readsBefore=$script:reads; $writesBefore=$script:writes; $failed=$false
    try { . $job @run } catch {$failed=$true}
    Assert-Certificate ($failed -and $script:reads -eq $readsBefore -and $script:writes -eq $writesBefore) 'Outdated HuduAPI was allowed to run.'

    # Exercise the real orchestration boundary and its failure/manual-action path.
    $mainSource=Get-Content -LiteralPath "$repoRoot/ITGlue-Hudu-Migration.ps1" -Raw
    $start=$mainSource.IndexOf('############################### Certificates ###############################')
    $end=$mainSource.IndexOf('############################### Configurations ###############################', $start)
    $phase=[scriptblock]::Create($mainSource.Substring($start,$end-$start).Replace('$PSScriptRoot','$repoRoot'))
    $jobs=[Collections.Generic.List[string]]::new()
    function Start-MigrationJob { param($Name,$Enabled) $jobs.Add("Start:$Name/$Enabled") }
    function Complete-MigrationJob { param($Name,$CompletedAt) $jobs.Add("Complete:$Name") }
    $ImportDomains=$true; $CurrentVersion=[version]'2.50.99'
    . $phase 6>$null
    Assert-Certificate ($script:reads -eq $readsBefore -and $script:writes -eq $writesBefore -and -not $certificateImportEnabled) 'Main version gate allowed the certificate phase.'
    Assert-Certificate ($jobs.Count -eq 2 -and $jobs[1] -eq 'Complete:Certificates and Private Keys') 'Main certificate job timer was not completed.'
    $CurrentVersion=[version]'2.51.0';$ITGlueExportPath=$temp;$MigrationLogs=$temp;$CompaniesToMigrate=$mapping;$MatchedCompanies=$mapping;$DisableWebsiteMonitoring=$false;$CertificatesAsAssets=$false
    $source | Export-Csv -LiteralPath (Join-Path $temp 'organizations.csv') -NoTypeInformation
    . $phase 3>$null 6>$null
    Assert-Certificate ($certificateImportEnabled -and $CertificateMigrationResults[0].Status -eq 'Failed') 'Main did not expose a certificate phase failure for manual review.'
    $ManualActions=[Collections.ArrayList]@(@{ManualActionKey='CertificateImport:1';Type='Old'},@{ManualActionKey='CertificateImport:9999';Type='Old outside scope'},@{ManualActionKey='Unrelated';Type='Unrelated'})
    $start=$mainSource.IndexOf('if ($certificateImportEnabled -and (Get-Command Get-HuduCertificateManualActions')
    $end=$mainSource.IndexOf('# Keep phase ordering and job tracking here;', $start)
    . ([scriptblock]::Create($mainSource.Substring($start,$end-$start)))
    Assert-Certificate ($ManualActions.Count -eq 2 -and @($ManualActions | Where-Object Type -eq 'SSL Certificate').Count -eq 1) 'Wrap-up did not replace stale certificate actions or preserve unrelated actions.'

    # Wrap-up must never turn imported certificate sites into network monitors.
    $monitorCalls=[Collections.Generic.List[int]]::new()
    function Set-HuduWebsite {
        param($Id,$EnableDMARC,$EnableDKIM,$EnableSPF,$DisableDNS,$DisableSSL,$DisableWhois,$Paused)
        $monitorCalls.Add([int]$Id); @{name='fixture'}
    }
    $MatchedWebsites=@(@{HuduObject=@{id=100}},@{HuduObject=@{id=101}})
    $CertificateMigrationResults=@(@{HuduID=100})
    $start=$mainSource.IndexOf('$certificateWebsiteIDs = ')
    $end=$mainSource.IndexOf('$null = Start-MigrationJob -Name "Wrap-Up - Asset Content Retry"', $start)
    . ([scriptblock]::Create($mainSource.Substring($start,$end-$start))) 6>$null
    Assert-Certificate ($monitorCalls.Count -eq 1 -and $monitorCalls[0] -eq 101) 'Wrap-up re-enabled network checks for a certificate record.'

    # Shared schema names plus confidential certificate/key/chain/CSR fields.
    $assetRoot=Join-Path $temp 'asset-mode'; $null=[IO.Directory]::CreateDirectory($assetRoot)
    . "$repoRoot/Public/LayoutFields.ps1"
    . "$repoRoot/Public/PreFlightTests.ps1"
    . "$repoRoot/Private/Initialize-MigrationSettings.ps1"
    Assert-Certificate ((Initialize-MigrationSettings @{}).CertificatesAsAssets -eq $true) 'Certificate asset setting did not default to true.'
    Assert-Certificate ((Initialize-MigrationSettings ([pscustomobject]@{CertificatesAsAssets=$false})).CertificatesAsAssets -eq $false) 'Saved false certificate asset setting was lost.'
    $script:certificateLayouts=@();$script:certificateAssets=@();$script:assetWrites=0;$script:assetReads=0
    $script:assetWriteFailure=$false;$script:assetReadFailure=$false
    $script:assetFailFullOnly=$false;$script:assetFailRefresh=$false;$script:assetCommitThenError='';$script:assetAttempts=0
    function Get-HuduAssetLayouts {
        [CmdletBinding()]param($LayoutId)
        $script:assetReads++
        if (Test-SilentReadFailure Layouts) { return }
        if ($LayoutId) { return $script:certificateLayouts | Where-Object id -eq $LayoutId }
        $script:certificateLayouts
    }
    function New-HuduAssetLayout {
        [CmdletBinding()]param($Name,$Icon,$Color,$IconColor,$Fields,$IncludePasswords)
        Assert-Certificate $script:requestOptions.SkipPostRetry 'Layout POST retries were enabled.'
        $script:assetWrites++
        $fieldID=0
        foreach ($field in $Fields) { $fieldID++; $field.id=$fieldID }
        $layout=[pscustomobject]@{id=700;name=$Name;fields=$Fields;include_passwords=$IncludePasswords}
        $script:certificateLayouts += $layout
        @{asset_layout=$layout}
    }
    function Set-HuduAssetLayout {
        [CmdletBinding()]param($Id,$Fields,$IncludePasswords)
        $script:assetWrites++
        $layout=$script:certificateLayouts | Where-Object id -eq $Id
        $fieldID=[int](($layout.fields | Measure-Object id -Maximum).Maximum)
        foreach ($field in $Fields) { if (-not $field.ContainsKey('id')) { $fieldID++; $field.id=$fieldID } }
        # Model the API's ID-preserving renames on existing asset responses.
        foreach ($old in $layout.fields) {
            $renamed=@($Fields | Where-Object { $_.id -eq $old.id -and $_.label -cne $old.label })
            if ($renamed.Count) {
                foreach ($asset in $script:certificateAssets) {
                    foreach ($map in $asset.fields) {
                        if ($map.Contains($old.label)) { $map[$renamed[0].label]=$map[$old.label]; $map.Remove($old.label) }
                    }
                }
            }
        }
        $layout.fields=$Fields
        $layout | Add-Member -NotePropertyName include_passwords -NotePropertyValue $IncludePasswords -Force
        @{asset_layout=$layout}
    }
    function Set-HuduAsset {
        [CmdletBinding()]param($Id,$CompanyId,$ExistingAsset,$Fields)
        $script:assetWrites++
        $asset=$script:certificateAssets | Where-Object id -eq $Id
        $asset.fields=$Fields
        @{asset=$asset}
    }
    function Get-HuduAssets {
        [CmdletBinding()]param($CompanyId,$AssetLayoutId,[switch]$Archived)
        $script:assetReads++
        if (Test-SilentReadFailure Assets) { return }
        if ($script:assetReadFailure) { Write-Error 'A simulated asset page failed.' -ErrorAction Continue }
        @{assets=@($script:certificateAssets | Where-Object { $_.company_id -eq $CompanyId -and $_.asset_layout_id -eq $AssetLayoutId -and $_.archived -eq $Archived.IsPresent })}
    }
    function New-HuduAsset {
        [CmdletBinding()]param($CompanyId,$AssetLayoutId,$Name,$Fields)
        Assert-Certificate $script:requestOptions.SkipPostRetry 'Asset POST retries were enabled.'
        $script:assetAttempts++
        if ($script:assetWriteFailure) { throw "Rejected asset payload: $($Fields | ConvertTo-Json -Depth 5)" }
        $isFull=$Fields[0].Contains('Subject')
        if ($script:assetFailFullOnly -and $isFull) {
            if ($script:assetFailRefresh) { $script:assetReadFailure=$true }
            throw 'Simulated rejection of the full asset payload.'
        }
        $script:assetWrites++
        if ($script:assetCommitThenError -eq 'Partial') {
            $Fields=@(@{'ITGlue ID'=$Fields[0]['ITGlue ID'];'Source Fingerprint'=$Fields[0]['Source Fingerprint']})
        }
        $asset=[pscustomobject]@{id=($script:certificateAssets.Count+800);company_id=$CompanyId;asset_layout_id=$AssetLayoutId;name=$Name;fields=$Fields;archived=$false}
        $script:certificateAssets += $asset
        if (($script:assetCommitThenError -in @('Full','Partial') -and $isFull) -or ($script:assetCommitThenError -eq 'Minimal' -and -not $isFull)) {
            $script:assetCommitThenError=''
            throw 'Simulated 500 after the asset was committed.'
        }
        @{asset=$asset}
    }
    $bundle=$server.PSObject.Copy();$bundle.intermediate_chain='ORIGINAL-CHAIN';$bundle.certificate_signing_request='ORIGINAL-CSR'
    @($bundle,$outside) | Export-Csv -LiteralPath $csv -NoTypeInformation
    $assetRun=@{CsvPath=$csv;MigrationLogsPath=$assetRoot;CompanyMappings=$mapping;SourceOrganizations=$source;HuduVersion=[version]'2.51.0'}
    . $job @assetRun -PlanOnly
    Assert-Certificate ($CertificateMigrationResults.Count -eq 1 -and $CertificateMigrationResults[0].Mode -eq 'Asset' -and $script:assetReads -eq 0 -and $script:assetWrites -eq 0) 'Default asset preview lost scope or touched Hudu.'
    $websiteWrites=$script:writes
    . $job @assetRun
    $assetResult=$CertificateMigrationResults[0]
    Assert-Certificate ($assetResult.AssetStatus -eq 'Imported' -and $assetResult.KeyStatus -eq 'Imported' -and $assetResult.AssetID -gt 0 -and $assetResult.HuduID -eq 0) 'Asset mode did not migrate the scoped certificate/key.'
    Assert-Certificate ($script:certificateLayouts.Count -eq 1 -and $script:certificateAssets.Count -eq 1 -and $script:writes -eq $websiteWrites) 'Asset mode created website/password duplicates or processed outside scope.'
    Assert-Certificate $script:certificateLayouts[0].include_passwords 'Certificate layout did not enable the asset password section.'
    foreach ($label in @('Certificate','Private Key','Intermediate Chain','Certificate Signing Request')) {
        Assert-Certificate (@($script:certificateLayouts[0].fields | Where-Object { $_.label -eq $label -and $_.field_type -eq 'Password' }).Count -eq 1) "Missing confidential layout field: $label."
    }
    $shared=[ordered]@{'Certificate Info'='RichText';'Enable HTTPS Check'='CheckBox';'Common Name'='Text';'Cert Issued'='Date';'Cert Expires'='Date';'Issuer'='Text';'Organization'='Text';'Country'='Text';'Subject Alternative Name'='Text';'Certificate'='Password';'Serial'='Text';'Signature Algorithm'='Text';'Enhanced Key Usage List'='Text';'Notes'='RichText'}
    foreach ($label in $shared.Keys) {
        Assert-Certificate (@($script:certificateLayouts[0].fields | Where-Object { $_.label -ceq $label -and $_.field_type -ceq $shared[$label] }).Count -eq 1) "Shared schema mismatch: $label."
    }
    $listLabels=@('Public Key Algorithm','Issuer','Cert Issued','Signature Algorithm','Private Key','Certificate')
    foreach ($label in $listLabels) {
        Assert-Certificate (($script:certificateLayouts[0].fields | Where-Object label -eq $label).show_in_list -eq $true) "Certificate field is hidden from the list: $label."
    }
    $httpsField=$script:certificateLayouts[0].fields | Where-Object label -eq 'Enable HTTPS Check'
    Assert-Certificate ($httpsField.position -eq ($script:certificateLayouts[0].fields | Measure-Object position -Maximum).Maximum -and
        $httpsField.hint -ceq 'this field is for use with https://github.com/JohnDuprey/HuduCertificateBot') 'HTTPS field position or hint is incorrect on a new layout.'
    Assert-Certificate (@($script:certificateLayouts[0].fields | Where-Object { $_.label -eq 'Cert Expires' -and $_.field_type -eq 'Date' -and $_.expiration }).Count -eq 1) 'Expiration date field was not added to expirations.'
    $asset=$script:certificateAssets[0]
    Assert-Certificate ((Get-HuduCertificateAssetField $asset 'Enable HTTPS Check') -is [bool] -and (Get-HuduCertificateAssetField $asset 'Enable HTTPS Check') -eq $false) 'HTTPS checkbox was not an unchecked boolean.'
    Assert-Certificate ((Get-HuduCertificateAssetField $asset 'Organization') -eq 'Certificate Organization' -and (Get-HuduCertificateAssetField $asset 'Country') -eq 'US' -and
        (Get-HuduCertificateAssetField $asset 'Enhanced Key Usage List') -and (Get-HuduCertificateAssetField $asset 'Certificate Info') -like '<dl>*' -and (Get-HuduCertificateAssetField $asset 'Notes') -like '<p>*') 'New compatible asset fields were not populated.'
    Assert-Certificate ((Get-HuduCertificateAssetField $asset 'Certificate') -ceq $server.certificate -and (Get-HuduCertificateAssetField $asset 'Private Key') -ceq $server.private_key) 'Confidential asset fields changed certificate/key bytes.'
    Assert-Certificate ((Get-HuduCertificateAssetField $asset 'Intermediate Chain') -ceq 'ORIGINAL-CHAIN' -and (Get-HuduCertificateAssetField $asset 'Certificate Signing Request') -ceq 'ORIGINAL-CSR') 'Asset mode lost chain/CSR.'
    Assert-Certificate ((Get-HuduCertificateAssetField $asset 'Cert Expires') -eq ([datetimeoffset]::Parse($assetResult.NotAfter)).UtcDateTime.ToString('yyyy-MM-dd') -and
        (Get-HuduCertificateAssetField $asset 'Cert Issued') -eq ([datetimeoffset]::Parse($assetResult.NotBefore)).UtcDateTime.ToString('yyyy-MM-dd')) 'Asset validity dates are incorrect.'
    Assert-Certificate (-not [string]::IsNullOrWhiteSpace((Get-HuduCertificateAssetField $asset 'Serial')) -and (Get-HuduCertificateAssetField $asset 'Certificate Type')) 'Certificate metadata was not parsed.'
    Assert-Certificate (@(Get-HuduCertificateManualActions $CertificateMigrationResults).Count -eq 0) 'Successful asset migration incorrectly requires website/password links.'
    $assetWritesBefore=$script:assetWrites
    . $job @assetRun
    Assert-Certificate ($script:assetWrites -eq $assetWritesBefore) 'Asset-mode resume repeated layout or asset creation.'

    # Upgrade a layout from our previous release without replacing field IDs or
    # changing confidential fields. Backfill only missing public metadata.
    $legacyNames=@{'Cert Issued'='Issued At';'Cert Expires'='Expires At';'Subject Alternative Name'='Subject Alternative Names';'Serial'='Serial Number'}
    $addedLabels=@('Certificate Info','Organization','Country','Enhanced Key Usage List')
    $legacyFields=@(foreach ($field in $script:certificateLayouts[0].fields) {
        if ($field.label -in $addedLabels) { continue }
        $copy=@{}+$field
        if ($copy.label -in $listLabels) { $copy.show_in_list=$false }
        if ($copy.label -eq 'Enable HTTPS Check') { $copy.position=1; $copy.hint='old hint' }
        if ($legacyNames.ContainsKey($copy.label)) { $copy.label=$legacyNames[$copy.label] }
        if ($copy.label -eq 'Certificate') { $copy.field_type='Password' }
        $copy
    }) + @(@{id=1000;label='Operator Tag';field_type='Text';position=1000})
    $legacyCertificateID=($legacyFields | Where-Object label -eq 'Certificate').id
    $legacyExpiryID=($legacyFields | Where-Object label -eq 'Expires At').id
    $script:certificateLayouts[0].fields=$legacyFields
    foreach ($label in $addedLabels) { $asset.fields[0].Remove($label) }
    foreach ($label in $legacyNames.Keys) { $asset.fields[0][$legacyNames[$label]]=$asset.fields[0][$label]; $asset.fields[0].Remove($label) }
    $asset.fields[0]['Notes']='<p>User notes</p>'; $asset.fields[0]['Enable HTTPS Check']=$true; $asset.fields[0]['Operator Tag']='keep me'
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].AssetStatus -eq 'Imported' -and $script:certificateAssets.Count -eq 1) 'Legacy schema upgrade duplicated or rejected an existing asset.'
    foreach ($label in $listLabels) {
        Assert-Certificate (($script:certificateLayouts[0].fields | Where-Object label -eq $label).show_in_list -eq $true) "Existing field was not made visible: $label."
    }
    $httpsField=$script:certificateLayouts[0].fields | Where-Object label -eq 'Enable HTTPS Check'
    Assert-Certificate ($httpsField.position -eq ($script:certificateLayouts[0].fields | Measure-Object position -Maximum).Maximum -and
        $httpsField.hint -ceq 'this field is for use with https://github.com/JohnDuprey/HuduCertificateBot') 'Existing HTTPS field did not move after custom fields or receive its hint.'
    $legacyField=$script:certificateLayouts[0].fields | Where-Object label -eq 'Certificate'
    Assert-Certificate ($legacyField.id -eq $legacyCertificateID -and $legacyField.field_type -eq 'Password' -and
        ($script:certificateLayouts[0].fields | Where-Object label -eq 'Cert Expires').id -eq $legacyExpiryID) 'Legacy schema upgrade replaced confidential/date field IDs or types.'
    Assert-Certificate ((Get-HuduCertificateAssetField $asset 'Certificate') -ceq $server.certificate -and
        (Get-HuduCertificateAssetField $asset 'Private Key') -ceq $server.private_key) 'Legacy upgrade lost certificate/key material.'
    Assert-Certificate ((Get-HuduCertificateAssetField $asset 'Organization') -eq 'Certificate Organization' -and (Get-HuduCertificateAssetField $asset 'Notes') -eq '<p>User notes</p>' -and
        (Get-HuduCertificateAssetField $asset 'Enable HTTPS Check') -eq $true -and (Get-HuduCertificateAssetField $asset 'Operator Tag') -eq 'keep me') 'Metadata backfill changed existing user fields or tracking preferences.'
    $assetWritesBefore=$script:assetWrites
    . $job @assetRun
    Assert-Certificate ($script:assetWrites -eq $assetWritesBefore) 'Legacy schema resume repeated updates.'
    $htmlPlan=Get-ITGlueCertificatePlan $bundle
    $htmlPlan.CommonName='<script>unsafe</script>'; $htmlPlan.Reason='A & B <note>'
    $htmlFields=Get-HuduCertificateAssetFields -Plan $htmlPlan -Material (Get-ITGlueCertificateMaterial $bundle)
    Assert-Certificate ($htmlFields['Certificate Info'] -notlike '*<script>*' -and $htmlFields['Certificate Info'] -like '*&lt;script&gt;*' -and $htmlFields['Notes'] -like '*A &amp; B &lt;note&gt;*') 'Rich text metadata was not HTML escaped.'
    $snapshot=Get-Content -LiteralPath (Join-Path $assetRoot 'Certificates.json') -Raw
    Assert-Certificate ($snapshot -notmatch 'BEGIN (CERTIFICATE|PRIVATE KEY)' -and -not $snapshot.Contains('ORIGINAL-CHAIN')) 'Asset checkpoint exposed confidential fields.'
    $conflict | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:assetWriteFailure=$true
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].AssetStatus -eq 'Failed' -and $CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and (Get-Content -LiteralPath (Join-Path $assetRoot 'Certificates.json') -Raw) -notmatch 'BEGIN CERTIFICATE') 'Asset failure was not reported safely or lost fallback material.'
    $script:assetWriteFailure=$false;$script:assetReadFailure=$true
    . $job @assetRun 2>$null
    Assert-Certificate ($script:assetWrites -eq $assetWritesBefore -and $CertificateMigrationResults[0].Status -eq 'Failed') 'Partial asset lookup allowed writes.'
    $script:assetReadFailure=$false
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].AssetStatus -eq 'Imported' -and $script:certificateAssets.Count -eq 2) 'Asset failure did not recover.'
    $unparsed=[pscustomobject]@{id=93;organization='Source';certificate='OPAQUE-ASSET-CERT';private_key='OPAQUE-ASSET-KEY';valid_from='2025-01-02T13:30:00Z';valid_until='2027-01-02T13:30:00Z';subject_organizational_unit='Export OU'}
    $unparsed | Export-Csv -LiteralPath $csv -NoTypeInformation
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].AssetStatus -eq 'Imported' -and (Get-HuduCertificateAssetField $script:certificateAssets[-1] 'Certificate') -ceq $unparsed.certificate -and
        (Get-HuduCertificateAssetField $script:certificateAssets[-1] 'Private Key') -ceq $unparsed.private_key) 'Asset mode excluded unparsed certificate/key material.'
    Assert-Certificate ((Get-HuduCertificateAssetField $script:certificateAssets[-1] 'Cert Expires') -eq '2027-01-02' -and
        (Get-HuduCertificateAssetField $script:certificateAssets[-1] 'Cert Issued') -eq '2025-01-02' -and (Get-HuduCertificateAssetField $script:certificateAssets[-1] 'Organizational Unit') -eq 'Export OU') 'Exported metadata/date fallback failed.'
    [pscustomobject]@{id=94;organization='Source';private_key='KEY-ONLY-ASSET'} | Export-Csv -LiteralPath $csv -NoTypeInformation
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].AssetStatus -eq 'Imported' -and -not $CertificateMigrationResults[0].HasCertificateMaterial -and
        $CertificateMigrationResults[0].KeyStatus -eq 'Imported') 'Asset mode excluded a key-only record or miscounted it as a certificate.'
    $secretField=$script:certificateLayouts[0].fields | Where-Object label -eq 'Private Key'
    $secretField.field_type='Text';$assetWritesBefore=$script:assetWrites;$blocked=$false
    try { . $job @assetRun } catch {$blocked=$true}
    Assert-Certificate ($blocked -and $script:assetWrites -eq $assetWritesBefore) 'Changed confidential field type allowed secret writes.'
    Assert-Certificate (-not $script:requestOptions.SkipPostRetry) 'Failed asset layout verification leaked the temporary request policy.'
    $secretField.field_type='Password'

    # Exercise the real certificate collision check, including planned layouts.
    $collisionSource=Get-Content "$repoRoot/Public/Jobs/Check-LayoutCollisions.ps1" -Raw
    $collisionPhase=[scriptblock]::Create($collisionSource.Substring($collisionSource.IndexOf('$PreflightCertificateTargetLayouts = @()')))
    $MigrationLogs=$assetRoot;$CurrentVersion=[version]'2.51.0';$ImportDomains=$true;$CertificatesAsAssets=$true;$HuduBaseDomain='https://fixture.hudu.test'
    $CertificatesOnly=$true;$ITGlueExportPath=$temp;$MatchedCompanies=$mapping;$ImportCompanies=$false
    $PreflightFlexibleTargetLayouts=@();$PreflightConfigurationTargetLayouts=@();$PreflightOutlierTargetLayouts=@();$PreflightHuduLayouts=$null;$PreflightCollisionFound=$false
    . $collisionPhase 6>$null 3>$null
    Assert-Certificate (-not $PreflightCollisionFound -and $PreflightCertificateTargetLayouts.Count -eq 1) 'Owned certificate layout was rejected on resume.'
    $PreflightFlexibleTargetLayouts=@([pscustomobject]@{SourceType='FA';SourceName='Certificates';TargetName='Certificates';SourceId=42});$PreflightCollisionFound=$false
    . $collisionPhase 6>$null 3>$null
    Assert-Certificate $PreflightCollisionFound 'Certificate layout did not collide with a planned flexible asset layout.'
    $PreflightFlexibleTargetLayouts=@();$MigrationLogs=Join-Path $temp 'new-run';$null=[IO.Directory]::CreateDirectory($MigrationLogs);$PreflightCollisionFound=$false
    $compatibleLayout=$script:certificateLayouts[0]
    $script:certificateLayouts=@([pscustomobject]@{id=700;name='Certificates';fields=@(@{label='Unrelated';field_type='Text';position=1})})
    $PreflightHuduLayouts=$null
    . $collisionPhase 6>$null 3>$null
    Assert-Certificate $PreflightCollisionFound 'An existing unrelated Certificates layout passed preflight.'
    $blocked=$false
    try { . $job @assetRun -MigrationLogsPath $MigrationLogs } catch {$blocked=$true}
    Assert-Certificate $blocked 'Standalone asset job reused an unrelated Certificates layout.'
    # Adopt compatible shared fields, keeping Certificate confidential.
    $baseline=@($compatibleLayout.fields | Where-Object { $_.label -in $shared.Keys })
    ($baseline | Where-Object label -eq 'Certificate').field_type='ConfidentialText'
    $script:certificateLayouts=@([pscustomobject]@{id=700;name='Certificates';fields=$baseline})
    $PreflightHuduLayouts=$null;$PreflightCollisionFound=$false
    . $collisionPhase 6>$null 3>$null
    Assert-Certificate (-not $PreflightCollisionFound) 'Existing compatible solution was rejected by preflight.'
    $baselineIDs=@($baseline | ForEach-Object id)
    $adopted=Initialize-HuduCertificateAssetLayout -MigrationLogsPath $MigrationLogs
    Assert-Certificate (@($adopted.fields | Where-Object { $_.label -in $shared.Keys -and $_.id -in $baselineIDs }).Count -eq $shared.Count -and
        @($adopted.fields | Where-Object label -eq 'Private Key').Count -eq 1) 'Compatible layout adoption lost shared IDs or failed to add confidential fields.'
    foreach ($label in @('Certificate','Cert Issued','Enable HTTPS Check')) {
        $field=$adopted.fields | Where-Object label -eq $label
        $originalType=$field.field_type; $field.field_type=if ($label -eq 'Certificate') {'Text'} else {'Number'};$PreflightHuduLayouts=$null;$PreflightCollisionFound=$false
        . $collisionPhase 6>$null 3>$null
        Assert-Certificate $PreflightCollisionFound "Incompatible '$label' type passed preflight."
        $blocked=$false;$assetWritesBefore=$script:assetWrites
        try { $null=Initialize-HuduCertificateAssetLayout -MigrationLogsPath $MigrationLogs } catch {$blocked=$true}
        Assert-Certificate ($blocked -and $script:assetWrites -eq $assetWritesBefore) "Incompatible '$label' type allowed layout writes."
        $field.field_type=$originalType
    }
    $CertificatesAsAssets=$false;$PreflightCollisionFound=$false
    . $collisionPhase 6>$null 3>$null
    Assert-Certificate (-not $PreflightCollisionFound -and $PreflightCertificateTargetLayouts.Count -eq 0) 'Website mode triggered certificate asset layout collision checks.'

    # No certificate work means no reserved layout and no layout API calls.
    $CertificatesAsAssets=$true
    $preflightRow=@(Import-Csv -LiteralPath $csv)[0]
    foreach ($noWork in @('MissingCsv','OutOfScope','NoMaterial','InvalidID','DuplicateID','UnmappedCompany')) {
        $ITGlueExportPath=$temp;$MatchedCompanies=$mapping
        switch ($noWork) {
            MissingCsv { $ITGlueExportPath=Join-Path $temp 'absent-export' }
            OutOfScope { $outside | Export-Csv -LiteralPath $csv -NoTypeInformation }
            NoMaterial { [pscustomobject]@{id=500;organization='Source';certificate='';private_key=''} | Export-Csv -LiteralPath $csv -NoTypeInformation }
            InvalidID { [pscustomobject]@{id='invalid';organization='Source';certificate='CERT'} | Export-Csv -LiteralPath $csv -NoTypeInformation }
            DuplicateID { @($preflightRow,$preflightRow) | Export-Csv -LiteralPath $csv -NoTypeInformation }
            UnmappedCompany { $MatchedCompanies=@([pscustomobject]@{CompanyName='Source';HuduID=''}) }
        }
        $PreflightHuduLayouts=$null;$PreflightCollisionFound=$false;$readsBefore=$script:assetReads
        . $collisionPhase 6>$null 3>$null
        Assert-Certificate (-not $PreflightCollisionFound -and $PreflightCertificateTargetLayouts.Count -eq 0 -and $script:assetReads -eq $readsBefore) "No-work case reserved or checked the certificate layout: $noWork."
        $preflightRow | Export-Csv -LiteralPath $csv -NoTypeInformation
    }
    $MatchedCompanies=@([pscustomobject]@{CompanyName='Source';HuduID=''})
    Assert-Certificate (Test-HuduCertificateWorkPlanned -CsvPath $csv -CompanyMappings $MatchedCompanies -IncludeUnmappedCompanies $true) 'Planned company imports were excluded from certificate preflight.'
    $MatchedCompanies=$mapping

    # The first collision pass has no scope/export dependency. The deferred
    # certificate pass reuses the planned targets after scope is available.
    & {
        $ImportFlexibleAssetLayouts=$false;$ImportConfigurations=$false;$ImportLocations=$false;$ImportContacts=$false;$ResumeFound=$false
        $PreflightFlexibleTargetLayouts=@();$PreflightConfigurationTargetLayouts=@();$PreflightOutlierTargetLayouts=@();$PreflightCollisionFound=$false
        $readsBefore=$script:assetReads
        . "$repoRoot/Public/Jobs/Check-LayoutCollisions.ps1"
        Assert-Certificate ($PreflightCertificateTargetLayouts.Count -eq 0 -and $script:assetReads -eq $readsBefore) 'Initial layout pass reserved certificate work before company scope was selected.'
        . "$repoRoot/Public/Jobs/Check-LayoutCollisions.ps1" -CertificatesOnly
        Assert-Certificate ($PreflightCertificateTargetLayouts.Count -eq 1 -and -not $PreflightCollisionFound) 'Deferred collision pass failed to reserve planned certificate work.'
    }

    # Oversized inline fields fall back without truncating either original.
    $large=[pscustomobject]@{id=95;organization='Source';name='large-san-test.invalid';certificate=('LARGE-CERTIFICATE-'+('C'*40000));private_key=('LARGE-PRIVATE-KEY-'+('K'*2000));subject_alternative_name=('SAN'*11000);valid_from='2025-01-02T13:30:00Z';valid_until='2027-01-02T13:30:00Z'}
    $large | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:assetFailFullOnly=$true;$attempts=$script:assetAttempts;$assetCount=$script:certificateAssets.Count
    . $job @assetRun
    $fallback=$CertificateMigrationResults[0];$fallbackAsset=$script:certificateAssets[-1]
    Assert-Certificate ($fallback.AssetStatus -eq 'Imported' -and $fallback.AssetStorage -eq 'RelatedPasswords' -and $fallback.ArchiveStatus -eq 'Imported' -and $fallback.KeyStatus -eq 'Imported') "Rejected inline asset did not preserve material through fallback: asset=$($fallback.AssetStatus), storage=$($fallback.AssetStorage), archive=$($fallback.ArchiveStatus), key=$($fallback.KeyStatus), reason=$($fallback.Reason)."
    Assert-Certificate ($script:assetAttempts -eq $attempts+2 -and $script:certificateAssets.Count -eq $assetCount+1) 'Fallback did not use exactly one full and one reduced create attempt.'
    Assert-Certificate (-not (Get-HuduCertificateAssetField $fallbackAsset 'Certificate') -and (Get-HuduCertificateAssetField $fallbackAsset 'Cert Expires') -eq '2027-01-02') 'Reduced asset retained oversized inline material or lost expiration tracking.'
    Assert-Certificate (($script:keys | Where-Object id -eq $fallback.CertificatePasswordID).value -ceq $large.certificate -and ($script:keys | Where-Object id -eq $fallback.KeyID).value -ceq $large.private_key) 'Fallback truncated or altered certificate/key material.'
    Assert-Certificate ($fallback.ArchiveLinked -and $fallback.KeyLinked -and @($script:keys | Where-Object { $_.id -in @($fallback.CertificatePasswordID,$fallback.KeyID) -and $_.passwordable_type -eq 'Asset' -and $_.passwordable_id -eq $fallback.AssetID }).Count -eq 2) 'Fallback passwords were not attached directly to the asset.'
    Assert-Certificate ($fallback.AssetFieldLengths['Certificate'] -eq $large.certificate.Length -and $fallback.AssetFieldLengths['Subject Alternative Name'] -eq $large.subject_alternative_name.Length) 'Safe field-length diagnostics were not saved.'
    $snapshot=Get-Content -LiteralPath (Join-Path $assetRoot 'Certificates.json') -Raw
    Assert-Certificate (-not $snapshot.Contains($large.certificate) -and -not $snapshot.Contains($large.private_key)) 'Fallback checkpoint exposed original material.'
    $writesBefore=$script:writes;$assetWritesBefore=$script:assetWrites;$attempts=$script:assetAttempts
    . $job @assetRun
    Assert-Certificate ($script:writes -eq $writesBefore -and $script:assetWrites -eq $assetWritesBefore -and $script:assetAttempts -eq $attempts) 'Successful fallback resume duplicated assets, passwords, links, or retried the rejected full payload.'
    Assert-Certificate ($CertificateMigrationResults[0].AssetFieldLengths.Certificate -eq $large.certificate.Length) 'Fallback resume lost its safe length diagnostics.'
    $script:assetReadFailure=$true
    . $job @assetRun 2>$null
    $script:assetReadFailure=$false
    . $job @assetRun
    Assert-Certificate ($script:writes -eq $writesBefore -and $script:assetWrites -eq $assetWritesBefore -and $CertificateMigrationResults[0].KeyLinked) 'Failed initial inventory lookup lost fallback link checkpoints and duplicated relations.'

    # A failed backup remains actionable and is retried without recreating assets.
    $large.id=96;$large | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:failKey=$true
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].AssetStatus -eq 'Imported' -and $CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and $CertificateMigrationResults[0].KeyStatus -eq 'Failed' -and @(Get-HuduCertificateManualActions $CertificateMigrationResults).Count -eq 1) 'Fallback key failure was not reported independently.'
    $assetWritesBefore=$script:assetWrites;$script:failKey=$false
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].KeyLinked -and $script:assetWrites -eq $assetWritesBefore) 'Fallback key retry recreated its asset.'
    $large.id=97;$large | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:omitAttachmentOnCreate=$true;$script:attachmentWriteFailure=$true
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and -not $CertificateMigrationResults[0].ArchiveLinked -and @(Get-HuduCertificateManualActions $CertificateMigrationResults).Count -eq 1) 'Fallback attachment failure was not reported.'
    $assetWritesBefore=$script:assetWrites;$passwordCount=$script:keys.Count;$script:attachmentWriteFailure=$false;$script:omitAttachmentOnCreate=$false
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].KeyLinked -and $CertificateMigrationResults[0].ArchiveLinked -and $script:assetWrites -eq $assetWritesBefore -and $script:keys.Count -eq $passwordCount) 'Fallback relation retry duplicated material.'

    # Both full and reduced POSTs can commit before returning a server error.
    $large.id=98;$large | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:assetFailFullOnly=$false;$script:assetCommitThenError='Full';$assetCount=$script:certificateAssets.Count;$passwordCount=$script:keys.Count;$attempts=$script:assetAttempts
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].AssetStorage -eq 'InlineWithArchive' -and $script:certificateAssets.Count -eq $assetCount+1 -and $script:keys.Count -eq $passwordCount+1 -and $script:assetAttempts -eq $attempts+1) 'Post-commit 500 duplicated the capped asset or lost its full original archive.'
    Assert-Certificate (-not (Get-HuduCertificateAssetField $script:certificateAssets[-1] 'Certificate') -and
        (Get-HuduCertificateAssetField $script:certificateAssets[-1] 'Subject Alternative Name').Length -eq 1024 -and
        (Get-HuduCertificateAssetField $script:certificateAssets[-1] 'Private Key') -ceq $large.private_key) 'Submitted certificate/SAN caps changed key material or exceeded requested limits.'
    Assert-Certificate (($script:keys | Where-Object id -eq $CertificateMigrationResults[0].CertificatePasswordID).value -ceq $large.certificate -and
        $CertificateMigrationResults[0].ArchiveLinked -and @(Get-HuduCertificateManualActions $CertificateMigrationResults).Count -eq 0) 'Capped inline certificate did not retain and link its full original.'
    $writesBefore=$script:writes;$attempts=$script:assetAttempts
    . $job @assetRun
    Assert-Certificate ($script:writes -eq $writesBefore -and $script:assetAttempts -eq $attempts) 'Capped inline asset was not recognized on resume.'
    $large.id=99;$large | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:assetFailFullOnly=$true;$script:assetCommitThenError='Minimal';$assetCount=$script:certificateAssets.Count;$attempts=$script:assetAttempts
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].AssetStorage -eq 'RelatedPasswords' -and $CertificateMigrationResults[0].KeyLinked -and $script:certificateAssets.Count -eq $assetCount+1 -and $script:assetAttempts -eq $attempts+2) 'Reduced asset post-commit 500 caused a duplicate or lost material.'
    $large.id=100;$large | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:assetFailFullOnly=$false;$script:assetCommitThenError='Partial';$assetCount=$script:certificateAssets.Count;$attempts=$script:assetAttempts
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].AssetStorage -eq 'RelatedPasswords' -and $CertificateMigrationResults[0].KeyLinked -and $script:certificateAssets.Count -eq $assetCount+1 -and $script:assetAttempts -eq $attempts+1) 'Partially committed asset was duplicated or skipped fallback preservation.'

    # An unreadable post-error inventory permits vault backup but no second POST.
    $large.id=101;$large | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:assetFailFullOnly=$true;$script:assetFailRefresh=$true;$attempts=$script:assetAttempts
    . $job @assetRun 2>$null
    Assert-Certificate ($script:assetAttempts -eq $attempts+1 -and $CertificateMigrationResults[0].AssetStatus -eq 'Failed' -and $CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and $CertificateMigrationResults[0].KeyStatus -eq 'Imported') 'Unverified post-error inventory allowed another asset create or lost vault backups.'
    $script:assetReadFailure=$false;$script:assetFailRefresh=$false;$passwordCount=$script:keys.Count
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].KeyLinked -and $script:keys.Count -eq $passwordCount) 'Inventory recovery duplicated previously saved backups.'

    # Website relations remain supported; asset fallback uses direct password
    # attachments, including updates whose successful response has no body.
    function Get-HuduRelations {
        [CmdletBinding()]param($FromableType,$FromableId,$ToableType,$ToableId)
        @{relations=@($script:relations | Where-Object { $_.fromType -eq $FromableType -and $_.from -eq $FromableId -and $_.to -eq $ToableId } | ForEach-Object {
            @{id=$_.id;fromable_type=$FromableType;fromable_id=$_.from;toable_type=$ToableType;toable_id=$_.to}
        })}
    }
    $large.id=102;$large | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:omitAttachmentOnCreate=$true;$script:attachmentResponse='Empty'
    . $job @assetRun
    $script:omitAttachmentOnCreate=$false;$script:attachmentResponse='Normal'
    Assert-Certificate ($CertificateMigrationResults[0].KeyLinked -and $CertificateMigrationResults[0].ArchiveLinked) 'Empty successful password attachment response was treated as a failure.'
    $checkpoint=Join-Path $assetRoot 'Certificates.json'
    $saved=@(Get-Content -LiteralPath $checkpoint -Raw | ConvertFrom-Json -Depth 10)
    foreach ($savedRow in $saved | Where-Object ITGID -eq 102) { $savedRow.KeyLinked=$false;$savedRow.ArchiveLinked=$false;$savedRow.KeyLinkedAssetID=0;$savedRow.ArchiveLinkedAssetID=0 }
    $saved | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $checkpoint
    $writesBefore=$script:writes
    . $job @assetRun
    Assert-Certificate ($script:writes -eq $writesBefore -and $CertificateMigrationResults[0].KeyLinked) 'Previously attached passwords were duplicated after a checkpoint lost link flags.'

    # A key rotation on an existing asset must not inherit the old key's link.
    $oldKeyID=$CertificateMigrationResults[0].KeyID;$assetCount=$script:certificateAssets.Count
    $large.private_key='ROTATED-ASSET-KEY';$large | Export-Csv -LiteralPath $csv -NoTypeInformation
    . $job @assetRun
    $newKeyID=$CertificateMigrationResults[0].KeyID;$assetID=$CertificateMigrationResults[0].AssetID
    Assert-Certificate ($newKeyID -ne $oldKeyID -and $script:certificateAssets.Count -eq $assetCount -and $CertificateMigrationResults[0].KeyLinked -and
        ($script:keys | Where-Object id -eq $newKeyID).value -ceq $large.private_key -and ($script:keys | Where-Object id -eq $newKeyID).passwordable_id -eq $assetID) 'Asset key rotation lost the new key or inherited an unrelated attachment checkpoint.'

    # Oversized keys are omitted entirely and saved intact as asset passwords.
    $oversizedKey=$server.PSObject.Copy();$oversizedKey.id='120';$oversizedKey.private_key='OVERSIZED-KEY-'+('K'*10000)
    $oversizedKey | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:assetFailFullOnly=$false;$passwordCount=$script:keys.Count
    . $job @assetRun
    $keyOnlyResult=$CertificateMigrationResults[0];$keyOnlyAsset=$script:certificateAssets[-1]
    $attachedKey=$script:keys | Where-Object id -eq $keyOnlyResult.KeyID
    Assert-Certificate ($keyOnlyResult.AssetStorage -eq 'InlineWithKey' -and $keyOnlyResult.ArchiveStatus -eq 'NotNeeded' -and $script:keys.Count -eq $passwordCount+1 -and
        -not $keyOnlyAsset.fields[0].Contains('Private Key') -and $attachedKey.value -ceq $oversizedKey.private_key -and $attachedKey.passwordable_id -eq $keyOnlyAsset.id -and
        (Get-HuduCertificateAssetField $keyOnlyAsset 'Certificate') -ceq $server.certificate -and @(Get-HuduCertificateManualActions $CertificateMigrationResults).Count -eq 0) 'Oversized key was submitted inline, truncated, or required a redundant certificate archive.'
    Assert-Certificate ($keyOnlyResult.AssetCappedFields['Private Key'] -eq 0 -and $keyOnlyResult.AssetFieldLengths['Private Key'] -eq $oversizedKey.private_key.Length) 'Omitted key length diagnostics are incorrect.'

    # A changed chain creates another source asset. Its password must not take
    # ownership of the matching key that is already attached to the first one.
    $firstKeyID=$attachedKey.id;$firstAssetID=$keyOnlyAsset.id
    $oversizedKey | Add-Member -NotePropertyName intermediate_chain -NotePropertyValue 'ADDITIONAL-CHAIN' -Force
    $oversizedKey | Export-Csv -LiteralPath $csv -NoTypeInformation
    . $job @assetRun
    $secondKey=$script:keys | Where-Object id -eq $CertificateMigrationResults[0].KeyID
    Assert-Certificate ($secondKey.id -ne $firstKeyID -and $secondKey.value -ceq $oversizedKey.private_key -and $secondKey.passwordable_id -eq $CertificateMigrationResults[0].AssetID -and
        ($script:keys | Where-Object id -eq $firstKeyID).passwordable_id -eq $firstAssetID) 'A matching password was detached from its existing asset.'

    # Remove legacy incomplete previews only after both original passwords are
    # attached. Failed attachment must not resubmit or clear those previews.
    $allOversized=$large.PSObject.Copy();$allOversized.id='121';$allOversized.private_key='LONG-KEY-'+('K'*10000)
    $allOversized | Add-Member -NotePropertyName intermediate_chain -NotePropertyValue ('CHAIN'+('C'*19000)) -Force
    $allOversized | Add-Member -NotePropertyName certificate_signing_request -NotePropertyValue ('CSR'+('R'*10000)) -Force
    $allOversized | Export-Csv -LiteralPath $csv -NoTypeInformation
    . $job @assetRun
    $oldPreviewAsset=$script:certificateAssets[-1];$omittedResult=$CertificateMigrationResults[0]
    $cryptoLabels=@('Certificate','Private Key','Intermediate Chain','Certificate Signing Request')
    Assert-Certificate (@($cryptoLabels | Where-Object { $oldPreviewAsset.fields[0].Contains($_) }).Count -eq 0 -and $omittedResult.ArchiveLinked -and $omittedResult.KeyLinked) 'Oversized cryptographic material was submitted as incomplete asset fields.'
    $oldPreviewAsset.fields[0]['Certificate']=$allOversized.certificate.Substring(0,8192)
    $oldPreviewAsset.fields[0]['Private Key']=$allOversized.private_key.Substring(0,8192)
    $oldPreviewAsset.fields[0]['Intermediate Chain']=$allOversized.intermediate_chain.Substring(0,16000)
    $oldPreviewAsset.fields[0]['Certificate Signing Request']=$allOversized.certificate_signing_request.Substring(0,8192)
    foreach ($password in $script:keys | Where-Object { $_.id -in @($omittedResult.KeyID,$omittedResult.CertificatePasswordID) }) { $password.passwordable_type='';$password.passwordable_id=0 }
    $script:attachmentWriteFailure=$true;$assetWritesBefore=$script:assetWrites;$passwordCount=$script:keys.Count
    . $job @assetRun
    Assert-Certificate ($script:assetWrites -eq $assetWritesBefore -and $script:keys.Count -eq $passwordCount -and $CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and
        -not $CertificateMigrationResults[0].ArchiveLinked -and -not $CertificateMigrationResults[0].KeyLinked -and @(Get-HuduCertificateManualActions $CertificateMigrationResults).Count -eq 1 -and
        (Get-HuduCertificateAssetField $oldPreviewAsset 'Private Key').Length -eq 8192) 'Failed attachment resubmitted or removed a legacy preview before preservation was confirmed.'
    $script:attachmentWriteFailure=$false;$script:attachmentResponse='ErrorAfterCommit'
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].ArchiveLinked -and $CertificateMigrationResults[0].KeyLinked -and $script:keys.Count -eq $passwordCount -and
        @($cryptoLabels | Where-Object { Get-HuduCertificateAssetField $oldPreviewAsset $_ }).Count -eq 0 -and
        ($script:keys | Where-Object id -eq $CertificateMigrationResults[0].KeyID).value -ceq $allOversized.private_key -and
        ($script:keys | Where-Object id -eq $CertificateMigrationResults[0].CertificatePasswordID).value -ceq (Get-ITGlueCertificateMaterial $allOversized).Archive) 'Legacy previews were not replaced by complete, directly attached originals.'
    $script:attachmentResponse='Normal';$writesBefore=$script:writes;$assetWritesBefore=$script:assetWrites
    . $job @assetRun
    Assert-Certificate ($script:writes -eq $writesBefore -and $script:assetWrites -eq $assetWritesBefore) 'Legacy-preview cleanup or attachment was repeated on resume.'

    # Exercise actual module response shapes on lookup, create, and attachment
    # updates: raw records, singular/plural wrappers, and wrapped one-item arrays.
    $wrapperRow=$allOversized.PSObject.Copy();$wrapperID=130
    foreach ($shape in @('Wrapped','Raw','Nested')) {
        $script:passwordResponseShape=$shape;$wrapperRow.id=[string]$wrapperID;$wrapperID++
        $wrapperRow | Export-Csv -LiteralPath $csv -NoTypeInformation
        $passwordCount=$script:keys.Count
        . $job @assetRun
        $result=$CertificateMigrationResults[0];$savedIDs=@($result.CertificatePasswordID,$result.KeyID)
        Assert-Certificate ($result.ArchiveStatus -eq 'Imported' -and $result.KeyStatus -eq 'Imported' -and $result.ArchiveLinked -and $result.KeyLinked -and
            $script:keys.Count -eq $passwordCount+2) "Password create response was mishandled: $shape."
        foreach ($password in $script:keys | Where-Object id -in $savedIDs) { $password.passwordable_type='';$password.passwordable_id=0 }
        . $job @assetRun
        Assert-Certificate ($CertificateMigrationResults[0].ArchiveLinked -and $CertificateMigrationResults[0].KeyLinked -and $script:keys.Count -eq $passwordCount+2 -and
            $CertificateMigrationResults[0].CertificatePasswordID -eq $savedIDs[0] -and $CertificateMigrationResults[0].KeyID -eq $savedIDs[1]) "Wrapped lookup/update did not reuse and attach the saved passwords: $shape."
        $writesBefore=$script:writes
        . $job @assetRun
        Assert-Certificate ($script:writes -eq $writesBefore) "Wrapped password resume repeated writes: $shape."
    }
    # Already committed creates with empty/lost responses are reconciled by name
    # and verified value, without another POST or a false save failure.
    foreach ($response in @('Empty','ErrorAfterCommit')) {
        $script:passwordCreateResponse=$response;$wrapperRow.id=[string]$wrapperID;$wrapperID++
        $wrapperRow | Export-Csv -LiteralPath $csv -NoTypeInformation
        $passwordCount=$script:keys.Count
        . $job @assetRun
        Assert-Certificate ($CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and $CertificateMigrationResults[0].ArchiveLinked -and
            $CertificateMigrationResults[0].KeyStatus -eq 'Imported' -and $CertificateMigrationResults[0].KeyLinked -and $script:keys.Count -eq $passwordCount+2 -and
            @(Get-HuduCertificateManualActions $CertificateMigrationResults).Count -eq 0) "Committed password create was not reconciled: $response."
    }
    $script:passwordCreateResponse='Normal'
    foreach ($response in @('Empty','WrongCompany','Multiple','MissingValue')) {
        $script:passwordDetailMode=$response;$writesBefore=$script:writes
        . $job @assetRun
        Assert-Certificate ($CertificateMigrationResults[0].ArchiveStatus -eq 'Failed' -and $CertificateMigrationResults[0].KeyStatus -eq 'Failed' -and $script:writes -eq $writesBefore) "Unverified password details allowed writes or were claimed as imported: $response."
    }
    $script:passwordDetailMode='Normal'
    . $job @assetRun
    Assert-Certificate ($CertificateMigrationResults[0].ArchiveLinked -and $CertificateMigrationResults[0].KeyLinked) 'Valid wrapped password details did not recover after an incomplete response.'
    $script:passwordResponseShape='Wrapped'

    # Reconcile website POSTs that commit before the response fails, including
    # a partial native save and an unreadable refresh that prohibits writes.
    Set-Item Function:New-HuduWebsite $websiteCreateMock
    Set-Item Function:Set-HuduWebsite $websiteUpdateMock
    $websiteRecoveryRoot=Join-Path $temp 'website-recovery'
    $websiteRun=@{}+$run;$websiteRun.MigrationLogsPath=$websiteRecoveryRoot
    $recovery=$server.PSObject.Copy()
    foreach ($case in @('Full','Partial','Unreadable')) {
        $recovery.id=[string](110+@('Full','Partial','Unreadable').IndexOf($case))
        $recovery | Export-Csv -LiteralPath $csv -NoTypeInformation
        $script:websiteCommitThenError=if ($case -eq 'Partial') {'Partial'} else {'Full'}
        $script:websiteFailRefresh=$case -eq 'Unreadable';$siteCount=$script:sites.Count;$attempts=$script:websiteAttempts
        . $job @websiteRun 2>$null
        Assert-Certificate ($script:sites.Count -eq $siteCount+1 -and $script:websiteAttempts -eq $attempts+1) "Ambiguous website POST duplicated the certificate: $case."
        if ($case -eq 'Unreadable') {
            Assert-Certificate ($CertificateMigrationResults[0].WebsiteStatus -eq 'Failed' -and $CertificateMigrationResults[0].ArchiveStatus -eq 'Imported' -and $CertificateMigrationResults[0].KeyStatus -eq 'Imported') 'Unreadable post-error website inventory prevented vault backup or claimed success.'
            $script:partialRead=$false;$script:websiteFailRefresh=$false
            . $job @websiteRun
            Assert-Certificate ($script:sites.Count -eq $siteCount+1 -and $CertificateMigrationResults[0].SSLStatus -eq 'Imported') 'Website inventory recovery created another website.'
        } else {
            Assert-Certificate ($CertificateMigrationResults[0].WebsiteStatus -eq 'Imported' -and $CertificateMigrationResults[0].KeyLinked -and
                $CertificateMigrationResults[0].SSLStatus -eq $(if ($case -eq 'Partial') {'Disabled'} else {'Imported'})) "Committed website was not reconciled: $case."
        }
    }
    # Both empty responses and errors after a committed relation are verified.
    $recovery.id='113';$recovery | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:relationNoResponse=$true;$script:requestOptions.SkipPostRetry=$true
    . $job @websiteRun
    Assert-Certificate ($CertificateMigrationResults[0].KeyLinked -and $script:requestOptions.SkipPostRetry -and $script:requestOptions.ErrorMode -eq 'Throw') 'Empty website relation response failed verification or changed the caller policy.'
    $checkpoint=Join-Path $websiteRecoveryRoot 'Certificates.json'
    $saved=@(Get-Content -LiteralPath $checkpoint -Raw | ConvertFrom-Json -Depth 10)
    foreach ($savedRow in $saved | Where-Object ITGID -eq 113) { $savedRow.KeyLinked=$false;$savedRow.KeyLinkedWebsiteID=0 }
    $saved | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $checkpoint
    $writesBefore=$script:writes
    . $job @websiteRun
    Assert-Certificate ($script:writes -eq $writesBefore -and $CertificateMigrationResults[0].KeyLinked) 'Website relation retry duplicated an already committed link.'
    $recovery.id='114';$recovery | Export-Csv -LiteralPath $csv -NoTypeInformation
    $script:relationCommitThenError=$true;$script:requestOptions.SkipPostRetry=$false
    . $job @websiteRun
    Assert-Certificate ($CertificateMigrationResults[0].KeyLinked -and -not $script:requestOptions.SkipPostRetry) 'Committed website relation error was not reconciled.'

    # Direct retries can inherit Silent/SkipRetry from wrap-up. Reads must
    # become observable for this job, then restore all three caller options.
    $policyRow=$server.PSObject.Copy();$policyID=160
    foreach ($policy in @(
        @{SkipPostRetry=$false;SkipRetry=$true;ErrorMode='Throw'}
        @{SkipPostRetry=$true;SkipRetry=$false;ErrorMode='Silent'}
        @{SkipPostRetry=$true;SkipRetry=$true;ErrorMode='Silent'}
        @{SkipPostRetry=$false;SkipRetry=$false;ErrorMode='Continue'}
    )) {
        foreach ($name in $policy.Keys) { $script:requestOptions.$name=$policy[$name] }
        $policyBefore=$script:requestOptions | ConvertTo-Json -Compress
        $policyRow.id=[string]$policyID;$policyID++
        $policyRow | Export-Csv -LiteralPath $csv -NoTypeInformation
        foreach ($assetMode in @($false,$true)) {
            $policyRun=if ($assetMode) {$assetRun} else {$websiteRun}
            $script:readFailureTargets=if ($assetMode) {@('Assets')} else {@('Websites','Passwords')}
            $writesBefore=$script:writes;$assetWritesBefore=$script:assetWrites
            . $job @policyRun
            Assert-Certificate ($CertificateMigrationResults[0].Status -eq 'Failed' -and $script:writes -eq $writesBefore -and $script:assetWrites -eq $assetWritesBefore) 'A failed read appeared empty and allowed creates under an inherited silent policy.'
            Assert-Certificate (($script:requestOptions | ConvertTo-Json -Compress) -ceq $policyBefore) 'A handled read failure did not restore the caller request policy.'
            $script:readFailureTargets=@()
            . $job @policyRun
            Assert-Certificate ($CertificateMigrationResults[0].Status -eq 'Imported' -and ($script:requestOptions | ConvertTo-Json -Compress) -ceq $policyBefore) 'A successful certificate import failed to restore the caller request policy.'
        }
    }
    $script:requestOptions.SkipRetry=$true;$script:requestOptions.ErrorMode='Silent';$script:requestOptions.SkipPostRetry=$true
    $policyBefore=$script:requestOptions | ConvertTo-Json -Compress
    $script:readFailureTargets=@('Layouts');$blocked=$false;$assetWritesBefore=$script:assetWrites
    try { . $job @assetRun } catch {$blocked=$true}
    Assert-Certificate ($blocked -and $script:assetWrites -eq $assetWritesBefore -and ($script:requestOptions | ConvertTo-Json -Compress) -ceq $policyBefore) 'A fatal layout read failure leaked the temporary policy or allowed layout creates.'
    $script:readFailureTargets=@()
} finally {
    $resolvedTemp = [IO.Path]::GetFullPath($temp)
    if ($resolvedTemp.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedTemp) -like 'CertificateTests-*') { Remove-Item -LiteralPath $resolvedTemp -Recurse -Force }
}
Write-Host "Passed $checks certificate checks."
