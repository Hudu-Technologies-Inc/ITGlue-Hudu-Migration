[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CsvPath,
    [Parameter(Mandatory)][string]$MigrationLogsPath,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$CompanyMappings,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$SourceOrganizations,
    [version]$HuduVersion,
    [bool]$ImportDomains = $true,
    [bool]$DisableWebsiteMonitoring = $false,
    [bool]$CertificatesAsAssets = $true,
    [switch]$PlanOnly
)

if (-not (Get-Command Get-HuduCompanyProperty -ErrorAction Ignore)) { . "$PSScriptRoot/../CompanyMatching.ps1" }

function ConvertTo-HuduCertificateAddress {
    param([string]$Value)
    $value = $Value.Trim()
    if (-not $value -or $value -match '\s|[\\@?#]' -or $value -match '^(?!https?://)[a-z]+://') { return $null }
    $wildcard = $value -match '^(https?://)?\*\.'
    if ($wildcard -and $value -notmatch '^(https?://)?\*\.[a-z0-9]') { return $null }
    if ($wildcard) { $value = $value -replace '\*\.', 'wildcard.' }
    $literalIP = $null
    if ([net.ipaddress]::TryParse($value, [ref]$literalIP) -and $literalIP.AddressFamily -eq [net.sockets.addressfamily]::InterNetworkV6) { $value = "[$value]" }
    if ($value -notmatch '^https?://') { $value = "https://$value" }
    $uri = $null
    if (-not [uri]::TryCreate($value, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -notin @('http', 'https') -or $uri.UserInfo -or $uri.AbsolutePath -ne '/') { return $null }
    $dnsHost = $uri.DnsSafeHost.TrimEnd('.').ToLowerInvariant()
    $ip = $null
    $isIP = [net.ipaddress]::TryParse($dnsHost.Trim('[', ']'), [ref]$ip)
    if (-not $isIP -and ($dnsHost.Length -gt 253 -or @($dnsHost.Split('.') | Where-Object {
        $_.Length -gt 63 -or $_ -notmatch '^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$'
    }).Count)) { return $null }
    $internal = $isIP -or $dnsHost -notmatch '\.' -or $dnsHost -match '\.(local|localhost|internal|invalid|test|example|lan|corp|home|intranet|onion)$'
    $builder = [UriBuilder]::new($uri)
    $builder.Scheme = 'https'
    $builder.Host = $dnsHost
    if ($uri.IsDefaultPort) { $builder.Port = -1 }
    [pscustomobject]@{ Url=$builder.Uri.AbsoluteUri.TrimEnd('/'); Host=$dnsHost.Trim('[', ']'); Internal=$internal; Wildcard=$wildcard }
}

function Get-ITGlueCertificateMaterial {
    param($Row)
    $certificate = [string](Get-HuduCompanyProperty $Row 'certificate')
    $privateKey = [string](Get-HuduCompanyProperty $Row 'private_key')
    # Separate accidentally combined PEMs so keys never enter website notes or
    # the SSL API. Keep unrecognized/encrypted key text in the password vault.
    $keyPattern = '(?s)-----BEGIN ((?:[A-Z0-9]+ )*PRIVATE KEY)-----.*?-----END \1-----'
    $embedded = @([regex]::Matches($certificate, $keyPattern) | ForEach-Object Value)
    $certificate = [regex]::Replace($certificate, $keyPattern, '')
    $incompleteKey = [regex]::Match($certificate, '(?s)-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----.*\z')
    if ($incompleteKey.Success) {
        $embedded += $incompleteKey.Value
        $certificate = $certificate.Substring(0, $incompleteKey.Index)
    }
    foreach ($key in $embedded) {
        if (-not $privateKey) { $privateKey = $key }
        elseif (-not $privateKey.Contains($key)) { $privateKey += "`n`n$key" }
    }
    $archive = $certificate
    foreach ($field in @('intermediate_chain', 'certificate_signing_request')) {
        $value = [string](Get-HuduCompanyProperty $Row $field)
        if (-not [string]::IsNullOrWhiteSpace($value)) { $archive += "`n`nITGlue ${field}:`n$value" }
    }
    [pscustomobject]@{Certificate=$certificate; PrivateKey=$privateKey; Archive=$archive; Chain=[string](Get-HuduCompanyProperty $Row 'intermediate_chain'); CSR=[string](Get-HuduCompanyProperty $Row 'certificate_signing_request')}
}

function Get-ITGlueCertificatePlan {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Row, $Material = (Get-ITGlueCertificateMaterial $Row))
    $id = [string](Get-HuduCompanyProperty $Row 'id')
    $plan = [pscustomobject]@{
        ITGID=$id; Name=[string](Get-HuduCompanyProperty $Row 'name')
        Organization=[string](Get-HuduCompanyProperty $Row 'organization'); CompanyID=0
        Status='Ready'; Reason='Native SSL import will be attempted; rejected certificate material will be archived.'
        Website=''; FallbackWebsite="https://$id.authenticationkey.invalid"; WebsiteSource=''
        TrackingMode='website'; DisableNetworkChecks=$true; Internal=$false; Wildcard=$false
        Fingerprint=''; ArchiveFingerprint=''; NotBefore=''; NotAfter=''; Algorithm=''; HuduID=0
        Mode='Website'; AssetID=0; AssetStatus='None'; HasCertificateMaterial=(-not [string]::IsNullOrWhiteSpace($material.Archive))
        CommonName=''; Subject=''; OU=''; Issuer=''; SerialNumber=''; CertificateType=''; SignatureAlgorithm=''; SAN=''
        CertificatePasswordID=0; ArchiveStatus='None'; ArchiveLinked=$false; ArchiveLinkedWebsiteID=0; SSLStatus='Pending'; WebsiteStatus='Pending'
        KeyID=0; KeyLinked=$false; KeyLinkedWebsiteID=0; HasPrivateKey=(-not [string]::IsNullOrWhiteSpace($material.PrivateKey)); KeyStatus='None'
        HasCSR=(-not [string]::IsNullOrWhiteSpace((Get-HuduCompanyProperty $Row 'certificate_signing_request')))
    }
    if (-not $plan.Name) { $plan.Name = "Certificate $id" }
    if ($plan.HasPrivateKey) { $plan.KeyStatus = 'Pending' }
    if (-not [string]::IsNullOrWhiteSpace($material.Archive)) { $plan.ArchiveStatus = 'Pending' }
    if (-not $material.Archive -and -not $plan.HasPrivateKey) {
        $plan.Status='Review'; $plan.Reason='No certificate, chain, CSR, or key material was supplied.'
    }
    $plan.ArchiveFingerprint = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($material.Archive)))
    $plan.Fingerprint = $plan.ArchiveFingerprint
    $certificate = $null
    $commonName = ''; $names = @()
    try {
        # Metadata is optional. No purpose, CA, validity, or hostname checks
        # determine eligibility; Hudu decides what its SSL importer accepts.
        $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($material.Certificate)
        $plan.Fingerprint = $certificate.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256)
        $plan.NotAfter = $certificate.NotAfter.ToUniversalTime().ToString('o')
        $plan.NotBefore = $certificate.NotBefore.ToUniversalTime().ToString('o')
        $plan.Subject = $certificate.Subject
        $plan.Issuer = $certificate.Issuer
        $plan.SerialNumber = $certificate.SerialNumber
        $plan.SignatureAlgorithm = $certificate.SignatureAlgorithm.FriendlyName
        $plan.OU = @($certificate.SubjectName.Decode([Security.Cryptography.X509Certificates.X500DistinguishedNameFlags]::UseNewLines) -split '\r?\n' | Where-Object { $_ -match '^OU\s*=' } | ForEach-Object { ($_ -replace '^OU\s*=\s*','').Trim('"') }) -join '; '
        $commonName = $certificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
        $plan.CommonName = $commonName
        $purposes = @(); $isCA = $false
        foreach ($extension in $certificate.Extensions) {
            if ($extension.Oid.Value -eq '2.5.29.19') {
                $isCA = ([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($extension,$extension.Critical)).CertificateAuthority
            }
            if ($extension.Oid.Value -eq '2.5.29.37') {
                $purposes = @(([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($extension,$extension.Critical)).EnhancedKeyUsages | ForEach-Object { $_.FriendlyName ?? $_.Value })
            }
            if ($extension.Oid.Value -eq '2.5.29.17') {
                $san = [Security.Cryptography.X509Certificates.X509SubjectAlternativeNameExtension]::new($extension.RawData, $extension.Critical)
                $names = @($san.EnumerateDnsNames()) + @($san.EnumerateIPAddresses() | ForEach-Object ToString)
            }
        }
        $plan.SAN = $names -join '; '
        $plan.CertificateType = if ($isCA) { 'Certificate Authority' } elseif ($purposes.Count) { $purposes -join '; ' } else { 'Unrestricted' }
        $plan.Algorithm = $certificate.PublicKey.Oid.Value
        if ($certificate.NotAfter -lt (Get-Date)) { $plan.Reason += ' Certificate is expired.' }
        if ($certificate.NotBefore -gt (Get-Date)) { $plan.Reason += ' Certificate is not yet valid.' }
    } catch { $plan.Reason += ' Local X.509 metadata was unavailable; import will still be attempted.' }
    finally { if ($certificate) { $certificate.Dispose() } }
    foreach ($fallback in @(@('OU','subject_organizational_unit'),@('SAN','subject_alternative_name'),@('SignatureAlgorithm','signature_algorithm'),@('Issuer','issued_by'))) {
        if (-not $plan.($fallback[0])) { $plan.($fallback[0])=[string](Get-HuduCompanyProperty $Row $fallback[1]) }
    }
    foreach ($fallback in @(@('NotBefore','valid_from'),@('NotAfter','valid_until'))) {
        if ($plan.($fallback[0])) { continue }
        $date = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse([string](Get-HuduCompanyProperty $Row $fallback[1]),[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AllowWhiteSpaces,[ref]$date)) { $plan.($fallback[0])=$date.UtcDateTime.ToString('o') }
    }

    $sourceHost = [string](Get-HuduCompanyProperty $Row 'host')
    $candidates = @(
        @{Source='ExportHost';Value=$sourceHost}
        @{Source='Subject';Value=$commonName}
        foreach ($name in $names) { @{Source='SAN';Value=$name} }
        @{Source='Name';Value=$plan.Name}
        @{Source='SourceID';Value=$plan.FallbackWebsite}
    )
    foreach ($candidate in $candidates) {
        $address = ConvertTo-HuduCertificateAddress $candidate.Value
        if (-not $address) { continue }
        $plan.Website=$address.Url; $plan.WebsiteSource=$candidate.Source
        $plan.Internal=$address.Internal; $plan.Wildcard=$address.Wildcard
        break
    }
    if (-not $sourceHost) { $plan.Reason += ' Exported host was missing; the address was derived from other metadata or the source ID.' }
    if ($plan.WebsiteSource -eq 'SourceID') { $plan.Reason += ' Source-ID address is an archival placeholder, not a live service.' }
    $plan.Reason += ' New records have uptime, DNS, WHOIS, and email checks disabled; manual SSL is enabled only when Hudu accepts the certificate.'
    return $plan
}

function Save-HuduCertificateResults {
    param([object[]]$Results, [string]$Path)
    # Replace a complete checkpoint, rather than leaving truncated JSON on crash.
    $temporaryPath = "$Path.tmp"
    ConvertTo-Json -InputObject @($Results) -Depth 10 | Set-Content -LiteralPath $temporaryPath -Encoding utf8 -ErrorAction Stop
    Move-Item -LiteralPath $temporaryPath -Destination $Path -Force -ErrorAction Stop
}

function Save-HuduCertificatePassword {
    [CmdletBinding()]
    param([int]$CompanyID, [string]$Name, [string]$Value, [string]$Marker, [string]$Identity)
    # Reuse owned passwords; a changed source certificate or a name collision
    # gets a deterministic suffix rather than overwriting an existing secret.
    foreach ($candidateName in @($Name, "$Name [$($Identity.Substring(0,12))]")) {
        $readErrors = @()
        $passwords = @(Get-HuduPasswords -CompanyId $CompanyID -Name $candidateName -ErrorAction Stop -ErrorVariable readErrors | ForEach-Object {
            (Get-HuduCompanyProperty $_ 'asset_passwords') ?? (Get-HuduCompanyProperty $_ 'asset_password') ?? $_
        } | Where-Object {
            (Get-HuduCompanyProperty $_ 'name') -ceq $candidateName -and [string](Get-HuduCompanyProperty $_ 'company_id') -eq [string]$CompanyID
        })
        if ($readErrors.Count) { throw 'Password lookup failed.' }
        if ($passwords.Count) {
            $owned = @($passwords | Where-Object { ([string](Get-HuduCompanyProperty $_ 'description')).Contains($Marker) })
            if ($owned.Count -eq 1) { return $owned[0] }
            continue
        }
        $writeErrors = @()
        $password = New-HuduPassword -CompanyId $CompanyID -Name $candidateName -Password $Value -Description $Marker -InPortal $false -ErrorAction Stop -ErrorVariable writeErrors
        $password = (Get-HuduCompanyProperty $password 'asset_password') ?? $password
        if ($writeErrors.Count -or -not (Get-HuduCompanyProperty $password 'id')) { throw 'No password returned.' }
        return $password
    }
    throw 'Destination password names conflict.'
}

function Get-HuduCertificateManualActions {
    param([object[]]$Results)
    foreach ($result in $Results) {
        $needsReview = $result.Status -in @('Review','Failed') -or $result.KeyStatus -eq 'Failed' -or
            (Get-HuduCompanyProperty $result 'ArchiveStatus') -eq 'Failed' -or
            (Get-HuduCompanyProperty $result 'WebsiteStatus') -eq 'Failed' -or
            ((Get-HuduCompanyProperty $result 'Mode') -ne 'Asset' -and $result.HuduID -gt 0 -and (
                ($result.KeyStatus -eq 'Imported' -and -not (Get-HuduCompanyProperty $result 'KeyLinked')) -or
                ((Get-HuduCompanyProperty $result 'ArchiveStatus') -eq 'Imported' -and -not (Get-HuduCompanyProperty $result 'ArchiveLinked'))
            ))
        if (-not $needsReview) { continue }
        [pscustomobject]@{
            ManualActionKey="CertificateImport:$($result.ITGID)"; Document_Name=$result.Name
            Company_Name=$result.Organization; Type='SSL Certificate'; HuduID=$(if ((Get-HuduCompanyProperty $result 'Mode') -eq 'Asset') { $result.AssetID } else { $result.HuduID })
            Field_Name='Certificate / private key'; Notes=$result.Reason
            Action='Review Certificates.json and retry the certificate job.'
            Data="IT Glue certificate ID: $($result.ITGID); certificate password ID: $(Get-HuduCompanyProperty $result 'CertificatePasswordID'); key password ID: $($result.KeyID)"
        }
    }
}

function Initialize-HuduCertificateAssetLayout {
    param([string]$MigrationLogsPath)
    $path = Join-Path $MigrationLogsPath 'CertificateAssetLayout.json'
    $saved = if (Test-Path -LiteralPath $path) { @(Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)[0] } else { $null }
    $errors = @()
    $layouts = @(Get-HuduAssetLayouts -ErrorAction Stop -ErrorVariable errors | ForEach-Object {
        (Get-HuduCompanyProperty $_ 'asset_layouts') ?? (Get-HuduCompanyProperty $_ 'asset_layout') ?? $_
    } | Where-Object { ([string](Get-HuduCompanyProperty $_ 'name')).Trim() -ieq 'Certificates' })
    if ($errors.Count -or $layouts.Count -gt 1) { throw 'Could not verify a unique Certificates layout.' }
    if ($layouts.Count) {
        $layout = $layouts[0]
        if (-not $saved -or $saved.Name -ne 'Certificates' -or [string]$saved.ID -ne [string]$layout.id) { throw 'Certificates asset layout collision: the existing layout is not owned by this migration.' }
    } elseif ($saved) {
        throw 'The saved Certificates layout is missing or renamed; restore it before retrying.'
    } else {
        $errors = @()
        $layout = New-HuduAssetLayout -Name 'Certificates' -Icon 'fas fa-certificate' -Color '#6136ff' -IconColor '#ffffff' `
            -Fields @(New-MigrationLayoutFields -LayoutType Certificates) -ErrorAction Stop -ErrorVariable errors
        $layout = (Get-HuduCompanyProperty $layout 'asset_layout') ?? $layout
        if ($errors.Count -or -not (Get-HuduCompanyProperty $layout 'id')) { throw 'Hudu returned no certificate asset layout.' }
        Save-HuduCertificateResults -Results @([pscustomobject]@{ID=$layout.id;Name='Certificates'}) -Path $path
    }
    # Verify field types before sending any secret to an existing layout.
    $layoutID=$layout.id
    $errors = @()
    $layout = Get-HuduAssetLayouts -LayoutId $layout.id -ErrorAction Stop -ErrorVariable errors
    $layout = (Get-HuduCompanyProperty $layout 'asset_layout') ?? $layout
    $fields = @((Get-HuduCompanyProperty $layout 'fields') ?? (Get-HuduCompanyProperty $layout 'asset_layout_fields'))
    if ($errors.Count -or -not $layout -or [string](Get-HuduCompanyProperty $layout 'id') -ne [string]$layoutID -or
        ([string](Get-HuduCompanyProperty $layout 'name')).Trim() -ine 'Certificates') { throw 'Could not verify certificate layout fields.' }
    foreach ($expected in @(New-MigrationLayoutFields -LayoutType Certificates)) {
        $actual = @($fields | Where-Object { (Get-HuduCompanyProperty $_ 'label') -ceq $expected.label })
        if ($actual.Count -ne 1 -or (Get-HuduCompanyProperty $actual[0] 'field_type') -ne $expected.field_type -or
            ($expected.label -eq 'Expires At' -and (Get-HuduCompanyProperty $actual[0] 'expiration') -notin @($true,'true'))) {
            throw 'Certificates layout schema changed; restore its confidential fields and expiration date before retrying.'
        }
    }
    return $layout
}

function Get-HuduCertificateAssetField {
    param($Asset, [string]$Label)
    foreach ($field in @((Get-HuduCompanyProperty $Asset 'fields') ?? (Get-HuduCompanyProperty $Asset 'custom_fields'))) {
        if ((Get-HuduCompanyProperty $field 'label') -ceq $Label) { return Get-HuduCompanyProperty $field 'value' }
        $value = Get-HuduCompanyProperty $field $Label
        if ($null -ne $value) { return $value }
    }
    return $null
}

function Sync-HuduCertificateAssets {
    param([object[]]$Work, $Layout, [object[]]$State, [string]$Checkpoint)
    $byCompany = @{}
    foreach ($item in $Work) {
        $plan=$item.Plan; $material=$item.Material
        try {
            $companyID=[int]$plan.CompanyID
            if (-not $byCompany.ContainsKey($companyID)) {
                $errors=@()
                $assets=@(foreach ($archived in @($false,$true)) {
                    Get-HuduAssets -CompanyId $companyID -AssetLayoutId $Layout.id -Archived:$archived -ErrorAction Stop -ErrorVariable +errors | ForEach-Object {
                        (Get-HuduCompanyProperty $_ 'assets') ?? (Get-HuduCompanyProperty $_ 'asset') ?? $_
                    }
                })
                if ($errors.Count) { throw 'Incomplete certificate asset collection.' }
                $byCompany[$companyID]=@($assets | Where-Object {
                    [string](Get-HuduCompanyProperty $_ 'company_id') -eq [string]$companyID -and [string](Get-HuduCompanyProperty $_ 'asset_layout_id') -eq [string]$Layout.id
                } | Sort-Object id -Unique)
            }
            $matches=@($byCompany[$companyID] | Where-Object {
                [string](Get-HuduCertificateAssetField $_ 'ITGlue ID') -ceq $plan.ITGID -and
                [string](Get-HuduCertificateAssetField $_ 'Source Fingerprint') -ceq $plan.ArchiveFingerprint
            })
            if ($matches.Count -gt 1) { throw 'Multiple assets match this source certificate.' }
            $asset=if ($matches.Count) { $matches[0] } else { $null }
            if ($asset -and ((Get-HuduCompanyProperty $asset 'archived') -in @($true,'true') -or (Get-HuduCompanyProperty $asset 'archived_at'))) { throw 'The matching asset is archived.' }
            if (-not $asset) {
                $name="$($plan.Name) [ITGlue $($plan.ITGID)]"
                if (@($byCompany[$companyID] | Where-Object name -eq $name).Count) { $name += " [$($plan.ArchiveFingerprint.Substring(0,12))]" }
                if (@($byCompany[$companyID] | Where-Object name -eq $name).Count) { throw 'Certificate asset name conflict.' }
                $fields=[ordered]@{
                    'Certificate'=$material.Certificate; 'Private Key'=$material.PrivateKey; 'Intermediate Chain'=$material.Chain; 'Certificate Signing Request'=$material.CSR
                    'Host'=$plan.Website; 'Common Name'=$plan.CommonName; 'Subject'=$plan.Subject; 'Organizational Unit'=$plan.OU; 'Issuer'=$plan.Issuer
                    'Serial Number'=$plan.SerialNumber; 'Certificate Type'=$plan.CertificateType; 'Public Key Algorithm'=$plan.Algorithm
                    'Signature Algorithm'=$plan.SignatureAlgorithm; 'Subject Alternative Names'=$plan.SAN; 'Certificate SHA256'=$plan.Fingerprint
                    'ITGlue ID'=$plan.ITGID; 'Source Fingerprint'=$plan.ArchiveFingerprint
                }
                if ($plan.NotBefore) { $fields['Issued At']=([datetimeoffset]::Parse($plan.NotBefore)).UtcDateTime.ToString('yyyy-MM-dd') }
                if ($plan.NotAfter) { $fields['Expires At']=([datetimeoffset]::Parse($plan.NotAfter)).UtcDateTime.ToString('yyyy-MM-dd') }
                $errors=@()
                $asset=New-HuduAsset -CompanyId $companyID -AssetLayoutId $Layout.id -Name $name -Fields @($fields) -ErrorAction Stop -ErrorVariable errors
                $asset=(Get-HuduCompanyProperty $asset 'asset') ?? $asset
                if ($errors.Count -or -not (Get-HuduCompanyProperty $asset 'id') -or [string](Get-HuduCompanyProperty $asset 'company_id') -ne [string]$companyID -or
                    [string](Get-HuduCompanyProperty $asset 'asset_layout_id') -ne [string]$Layout.id) { throw 'Hudu returned no verified certificate asset.' }
                $byCompany[$companyID] += $asset
            }
            $plan.AssetID=[int]$asset.id; $plan.AssetStatus='Imported'; $plan.Status='Imported'
            if ($plan.HasPrivateKey) { $plan.KeyStatus='Imported' }
        } catch {
            $plan.AssetStatus='Failed'; $plan.Status='Failed'
            if ($plan.HasPrivateKey) { $plan.KeyStatus='Failed' }
            $plan.Reason += ' Asset could not be saved or verified; check layout ownership, API access, and destination conflicts, then retry.'
        }
        Save-HuduCertificateResults -Results $State -Path $Checkpoint
    }
}
$CertificateMigrationResults = @()
if (-not $ImportDomains) { Write-Host 'Certificate import skipped: ImportDomains is disabled.'; return }
if (-not $HuduVersion -or $HuduVersion -lt [version]'2.51.0') {
    Write-Host 'Certificate import requires Hudu 2.51.0 or later; skipped.'; return
}
if (-not (Test-Path -LiteralPath $CsvPath -PathType Leaf)) {
    Write-Warning 'No ssl-certificates.csv found in the export; certificate import skipped.'; return
}
if ($CompanyMappings.Count -eq 0) { return }
$null = [IO.Directory]::CreateDirectory($MigrationLogsPath)
$certificateCheckpoint = Join-Path $MigrationLogsPath 'Certificates.json'
$certificateReport = if ($PlanOnly) { Join-Path $MigrationLogsPath 'CertificatePlan.json' } else { $certificateCheckpoint }
$certificateSaved = @()
if (-not $PlanOnly -and (Test-Path -LiteralPath $certificateCheckpoint -PathType Leaf)) {
    # A broken checkpoint must not silently cause duplicate writes.
    $certificateSaved = @(Get-Content -LiteralPath $certificateCheckpoint -Raw -ErrorAction Stop | ConvertFrom-Json -Depth 10 -ErrorAction Stop)
}
$certificateRows = @(Import-Csv -LiteralPath $CsvPath -Encoding utf8 -ErrorAction Stop)
if ($certificateRows.Count -and @('id','organization' | Where-Object {
    $_ -notin $certificateRows[0].PSObject.Properties.Name
}).Count) { throw 'ssl-certificates.csv is missing required identity columns (id, organization).' }

$certificateWork = @()
foreach ($certificateRow in $certificateRows) {
    $certificateOrgKey = Get-HuduCompanyNameKey $certificateRow.organization
    $certificateOrgMatches = @($SourceOrganizations | Where-Object {
        (Get-HuduCompanyNameKey ([string](Get-HuduCompanyProperty $_ 'name'))) -eq $certificateOrgKey
    })
    $certificateCompanies = @(if ($certificateOrgKey -and $certificateOrgMatches.Count -eq 1) {
        $CompanyMappings | Where-Object {
            [string](Get-HuduCompanyProperty $_ 'ITGID') -eq [string]$certificateOrgMatches[0].id -and
            [string](Get-HuduCompanyProperty $_ 'HuduID') -match '^[1-9]\d*$'
        }
    })
    if ($certificateCompanies.Count -ne 1) {
        # Known companies outside scope are ignored; ambiguous ownership is reported.
        if ($certificateOrgMatches.Count -eq 1 -and [string]$certificateOrgMatches[0].id -notin @($CompanyMappings | ForEach-Object { [string]$_.ITGID })) { continue }
        $CertificateMigrationResults += [pscustomobject]@{ITGID=$certificateRow.id;Name=(Get-HuduCompanyProperty $certificateRow 'name');Organization=$certificateRow.organization;CompanyID=0;Status='Review';Reason='Organization name is unknown, ambiguous, or has no unique destination company mapping.';HuduID=0;KeyID=0;KeyStatus='Pending'}
        continue
    }
    $certificateMaterial = Get-ITGlueCertificateMaterial $certificateRow
    $certificatePlan = Get-ITGlueCertificatePlan -Row $certificateRow -Material $certificateMaterial
    if ($CertificatesAsAssets) {
        $certificatePlan.Mode='Asset'; $certificatePlan.AssetStatus='Pending'
        $certificatePlan.ArchiveStatus='NotNeeded'; $certificatePlan.SSLStatus='NotUsed'; $certificatePlan.WebsiteStatus='NotUsed'
        $certificatePlan.Reason='Certificate and key will be stored in confidential asset fields; parsed metadata is optional.'
    }
    $certificatePlan.CompanyID = [int]$certificateCompanies[0].HuduID
    if ($certificatePlan.ITGID -notmatch '^[1-9]\d*$' -or @($certificateRows | Where-Object id -eq $certificatePlan.ITGID).Count -ne 1) {
        $certificatePlan.Status = 'Review'; $certificatePlan.Reason = 'Certificate ID is missing, invalid, or duplicated in the export.'
    }
    $CertificateMigrationResults += $certificatePlan
    if ($certificatePlan.Status -eq 'Ready') { $certificateWork += @{Material=$certificateMaterial; Plan=$certificatePlan} }
}
# Keep competing certificates by assigning each source ID its own address.
foreach ($certificateGroup in @($certificateWork | Where-Object { -not $CertificatesAsAssets } | Group-Object { "$($_.Plan.CompanyID)|$($_.Plan.Website)" } | Where-Object Count -gt 1)) {
    foreach ($certificateItem in $certificateGroup.Group) {
        $certificateItem.Plan.Website = $certificateItem.Plan.FallbackWebsite
        $certificateItem.Plan.WebsiteSource = 'SourceID'
        $certificateItem.Plan.Internal = $true
        $certificateItem.Plan.Reason += ' Shared source address; using a unique source-ID placeholder.'
    }
}
if ($PlanOnly) {
    Save-HuduCertificateResults -Results $CertificateMigrationResults -Path $certificateReport
    Write-Host "Certificate plan: $($certificateWork.Count) ready; $(@($CertificateMigrationResults | Where-Object Status -eq Review).Count) need review. No Hudu requests made."
    return
}
if ($CertificatesAsAssets) {
    $certificateState=@($certificateSaved | Where-Object { [string]$_.ITGID -notin @($CertificateMigrationResults.ITGID) }) + @($CertificateMigrationResults)
    Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint
    if ($certificateWork.Count) {
        . "$PSScriptRoot/../LayoutFields.ps1"
        $certificateLayout=Initialize-HuduCertificateAssetLayout -MigrationLogsPath $MigrationLogsPath
        Sync-HuduCertificateAssets -Work $certificateWork -Layout $certificateLayout -State $certificateState -Checkpoint $certificateCheckpoint
    }
    Write-Host "Certificate assets: $(@($CertificateMigrationResults | Where-Object AssetStatus -eq Imported).Count) imported; $(@(Get-HuduCertificateManualActions -Results $CertificateMigrationResults).Count) need review." -ForegroundColor Cyan
    return
}
foreach ($certificateCommandName in @('New-HuduWebsite', 'Set-HuduWebsite')) {
    $certificateCommand = Get-Command $certificateCommandName -ErrorAction Stop
    foreach ($certificateParameter in @('ManualSSL','SSLCertificate','DisableUptime')) {
        if (-not $certificateCommand.Parameters.ContainsKey($certificateParameter)) { throw 'Loaded HuduAPI lacks manual SSL support. Update HuduAPI before importing certificates.' }
    }
}
if (-not (Get-Command New-HuduWebsite).Parameters.ContainsKey('TrackingMode')) { throw 'Loaded HuduAPI lacks TrackingMode support.' }
$certificateWebsitesReadable = $true
$certificateWebsites = @()
try {
    $certificateReadErrors = @()
    $certificateWebsites = @(Get-HuduWebsites -ErrorAction Stop -ErrorVariable certificateReadErrors | ForEach-Object {
        (Get-HuduCompanyProperty $_ 'websites') ?? (Get-HuduCompanyProperty $_ 'website') ?? $_
    })
    if ($certificateReadErrors.Count) { throw 'Incomplete website collection.' }
} catch {
    # No website writes against an unverified collection, but vault archival
    # can proceed independently with its own scoped existence checks.
    $certificateWebsitesReadable = $false
}
$certificateState = @($certificateSaved | Where-Object { [string]$_.ITGID -notin @($CertificateMigrationResults.ITGID) }) + @($CertificateMigrationResults)
Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint

foreach ($certificateItem in $certificateWork) {
    $certificatePlan=$certificateItem.Plan; $certificateMaterial=$certificateItem.Material
    $certificateMarker="[ITGlue SSL $($certificatePlan.ITGID); SHA256 $($certificatePlan.Fingerprint)]"
    $certificatePrevious=@($certificateSaved | Where-Object {
        $_.ITGID -eq $certificatePlan.ITGID -and $_.CompanyID -eq $certificatePlan.CompanyID -and
        (Get-HuduCompanyProperty $_ 'Fingerprint') -eq $certificatePlan.Fingerprint
    })
    # One descriptor drives independent archival, checkpoints, and later linking.
    $certificatePasswords = @(
        @{Suffix='certificate';Value=$certificateMaterial.Archive;Status='ArchiveStatus';ID='CertificatePasswordID';Flag='ArchiveLinked';Website='ArchiveLinkedWebsiteID'
          Marker="[ITGlue SSL archive $($certificatePlan.ITGID); SHA256 $($certificatePlan.ArchiveFingerprint)]";Identity=$certificatePlan.ArchiveFingerprint;Error=' Original certificate archive could not be saved; retry the job.'}
        @{Suffix='private key';Value=$certificateMaterial.PrivateKey;Status='KeyStatus';ID='KeyID';Flag='KeyLinked';Website='KeyLinkedWebsiteID'
          Marker=$certificateMarker;Identity=$certificatePlan.Fingerprint;Error=' Private key could not be saved; retry the job.'}
    )
    $certificateSavePassword = {
        param($certificatePassword)
        if ($certificatePlan.($certificatePassword.Status) -ne 'Pending') { return }
        try {
            $certificateSavedPassword=Save-HuduCertificatePassword -CompanyID $certificatePlan.CompanyID `
                -Name "ITGlue SSL $($certificatePlan.ITGID) - $($certificatePlan.Name) - $($certificatePassword.Suffix)" `
                -Value $certificatePassword.Value -Marker $certificatePassword.Marker -Identity $certificatePassword.Identity
            $certificatePlan.($certificatePassword.ID)=[int]$certificateSavedPassword.id
            $certificatePlan.($certificatePassword.Status)='Imported'
        } catch {
            $certificatePlan.($certificatePassword.Status)='Failed'
            $certificatePlan.Reason += $certificatePassword.Error
        }
        Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint
    }
    & $certificateSavePassword $certificatePasswords[1]

    $certificatePlan.SSLStatus='Unavailable'
    $certificateSite=$null
    $certificateOwnedSites=@($certificateWebsites | Where-Object {
        [string](Get-HuduCompanyProperty $_ 'company_id') -eq [string]$certificatePlan.CompanyID -and
        ([string](Get-HuduCompanyProperty $_ 'notes')).Contains($certificateMarker) -and
        (Get-HuduCompanyProperty $_ 'archived') -notin @($true,'true') -and
        (Get-HuduCompanyProperty $_ 'tracking_mode') -ne 'domain'
    } | Sort-Object @{Expression={if ((Get-HuduCompanyProperty $_ 'manual_ssl') -in @($true,'true')) {0} else {1}}},id)
    $certificateAddresses=@($(if ($certificateOwnedSites.Count) { [string]$certificateOwnedSites[0].name }), $certificatePlan.Website, $certificatePlan.FallbackWebsite,
        "https://$($certificatePlan.ITGID)-$($certificatePlan.Fingerprint.Substring(0,12)).authenticationkey.invalid") | Where-Object {$_} | Select-Object -Unique
    $certificateModes=@($false)
    if (-not [string]::IsNullOrWhiteSpace($certificateMaterial.Certificate)) { $certificateModes=@($true,$false) }
    foreach ($certificateNativeSSL in $certificateModes) {
        if (-not $certificateNativeSSL) { & $certificateSavePassword $certificatePasswords[0] }
        if (-not $certificateWebsitesReadable) { continue }
        foreach ($certificateAddress in $certificateAddresses) {
            $certificateAddressKey=[string](Get-HuduCompanyProperty (ConvertTo-HuduCertificateAddress $certificateAddress) 'Url')
            $certificateCandidateSites=@($certificateWebsites | Where-Object {
                [string](Get-HuduCompanyProperty $_ 'company_id') -eq [string]$certificatePlan.CompanyID -and
                [string](Get-HuduCompanyProperty (ConvertTo-HuduCertificateAddress (Get-HuduCompanyProperty $_ 'name')) 'Url') -eq $certificateAddressKey
            })
            if ($certificateCandidateSites.Count -gt 1) { continue }
            $certificateCandidateSite=if ($certificateCandidateSites.Count) {$certificateCandidateSites[0]} else {$null}
            $certificateOwned=$certificateCandidateSite -and ([string](Get-HuduCompanyProperty $certificateCandidateSite 'notes')).Contains($certificateMarker)
            if ($certificateCandidateSite -and (
                (Get-HuduCompanyProperty $certificateCandidateSite 'archived') -in @($true,'true') -or
                (Get-HuduCompanyProperty $certificateCandidateSite 'tracking_mode') -eq 'domain' -or
                (-not $certificateOwned -and (
                    -not $certificateNativeSSL -or (Get-HuduCompanyProperty $certificateCandidateSite 'manual_ssl') -in @($true,'true') -or
                    ([string](Get-HuduCompanyProperty $certificateCandidateSite 'notes')) -match '\[ITGlue SSL \d+; SHA256 '
                ))
            )) { continue }

            $certificateNetworkDisabled=-not $certificateCandidateSite -or -not $certificateNativeSSL -or $certificatePlan.Internal -or $certificatePlan.Wildcard -or
                $certificateAddress -like '*.authenticationkey.invalid' -or $DisableWebsiteMonitoring
            $certificateTitle=[Net.WebUtility]::HtmlEncode($certificatePlan.Name)
            $certificateNotes="<p>ITGlue certificate $($certificatePlan.ITGID): $certificateTitle</p><p>$certificateMarker</p>"
            if ($certificateNativeSSL) { $certificateNotes += '<p>Certificate stored in the website manual SSL record.</p>' }
            elseif ($certificatePlan.CertificatePasswordID) { $certificateNotes += "<p>Certificate archive password ID: $($certificatePlan.CertificatePasswordID).</p>" }
            if ($certificatePlan.KeyID) { $certificateNotes += "<p>Private key password ID: $($certificatePlan.KeyID).</p>" }
            $certificateNotes += "<p>$([Net.WebUtility]::HtmlEncode($certificatePlan.Reason))</p>"
            if ($certificateNetworkDisabled) { $certificateNotes += '<p>Uptime, DNS, WHOIS, and email checks disabled: this is a certificate/archive record, not a verified public service.</p>' }
            else { $certificateNotes += '<p>Existing website network-monitoring settings retained.</p>' }
            if ($certificateAddress -like '*.authenticationkey.invalid') { $certificateNotes += '<p>Source-ID placeholder used because a usable unique service address was unavailable. The original signed subject was preserved.</p>' }
            if (-not $certificateNativeSSL) { $certificateNotes += '<p>Native SSL import unavailable or no certificate supplied. SSL tracking and automatic refresh disabled; originals retained in company passwords.</p>' }
            elseif ($DisableWebsiteMonitoring) { $certificateNotes += '<p>SSL tracking and automatic refresh disabled by the migration monitoring setting.</p>' }

            $certificateCurrentNotes=[string](Get-HuduCompanyProperty $certificateCandidateSite 'notes')
            $certificateAlreadyConfigured=$certificateOwned -and $certificateCurrentNotes.Contains($certificateNotes) -and
                ((Get-HuduCompanyProperty $certificateCandidateSite 'manual_ssl') -in @($true,'true')) -eq $certificateNativeSSL
            try {
                if (-not $certificateAlreadyConfigured) {
                    $certificateFields=@{Notes=$(if ($certificateCurrentNotes) {"$certificateCurrentNotes`n$certificateNotes"} else {$certificateNotes})}
                    if ($certificateNetworkDisabled) { $certificateFields += @{DisableUptime=$true;DisableDNS='true';DisableWhois='true';EnableDMARC='false';EnableDKIM='false';EnableSPF='false'} }
                    $certificateFields['DisableSSL']=(-not $certificateNativeSSL -or $DisableWebsiteMonitoring).ToString().ToLowerInvariant()
                    if (-not $certificateNativeSSL -or $DisableWebsiteMonitoring -or -not $certificateCandidateSite) {
                        $certificateFields['Paused']=(-not $certificateNativeSSL -or $DisableWebsiteMonitoring).ToString().ToLowerInvariant()
                    }
                    $certificateFields['ManualSSL']=$certificateNativeSSL
                    if ($certificateNativeSSL) { $certificateFields['SSLCertificate']=$certificateMaterial.Certificate }
                    $certificateWriteErrors=@()
                    if ($certificateCandidateSite) {
                        $certificateCreated=Set-HuduWebsite -Id $certificateCandidateSite.id @certificateFields -ErrorAction Stop -ErrorVariable certificateWriteErrors
                    } else {
                        $certificateCreated=New-HuduWebsite -CompanyId $certificatePlan.CompanyID -Name $certificateAddress -TrackingMode website @certificateFields -ErrorAction Stop -ErrorVariable certificateWriteErrors
                    }
                    $certificateCreated=(Get-HuduCompanyProperty $certificateCreated 'website') ?? $certificateCreated
                    if ($certificateWriteErrors.Count -or -not (Get-HuduCompanyProperty $certificateCreated 'id')) { throw 'No website returned.' }
                    if ($certificateCandidateSite) { $certificateWebsites=@($certificateWebsites | Where-Object id -ne $certificateCandidateSite.id) }
                    $certificateWebsites+= $certificateCreated
                    $certificateCandidateSite=$certificateCreated
                }
                $certificateSite=$certificateCandidateSite
                $certificatePlan.Website=[string]$certificateCandidateSite.name
                if ($certificateAddress -like '*.authenticationkey.invalid') {
                    $certificatePlan.WebsiteSource='SourceID'
                    $certificatePlan.Internal=$true
                }
                $certificatePlan.HuduID=[int]$certificateCandidateSite.id
                $certificatePlan.WebsiteStatus='Imported'
                $certificatePlan.SSLStatus=if ($certificateNativeSSL) {'Imported'} else {'Disabled'}
                break
            } catch {
                # Try the next unique source-ID address, then a website
                # with SSL disabled. Never include API bodies in reports.
            }
        }
        if ($certificateSite) { break }
    }
    if ($certificatePlan.SSLStatus -eq 'Imported') { $certificatePlan.ArchiveStatus='NotNeeded' }
    if (-not $certificateSite) {
        $certificatePlan.WebsiteStatus='Failed'
        $certificatePlan.Reason += ' Website could not be created or verified; saved passwords remain available.'
    }
    Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint

    # Link each successfully saved original independently, including when SSL
    # was rejected and the website is only an archival record.
    foreach ($certificatePassword in $certificatePasswords) {
        $certificatePasswordID=$certificatePlan.($certificatePassword.ID)
        # Retain the last successful link even if this run could not read the
        # website inventory. A later retry must not recreate those relations.
        foreach ($certificatePriorLink in $certificatePrevious) {
            if ((Get-HuduCompanyProperty $certificatePriorLink $certificatePassword.ID) -ne $certificatePasswordID) { continue }
            $certificateLinkedID=Get-HuduCompanyProperty $certificatePriorLink $certificatePassword.Website
            if (-not $certificateLinkedID -and (Get-HuduCompanyProperty $certificatePriorLink $certificatePassword.Flag)) { $certificateLinkedID=$certificatePriorLink.HuduID }
            if ($certificateLinkedID) { $certificatePlan.($certificatePassword.Website)=[int]$certificateLinkedID }
        }
        if (-not $certificatePlan.HuduID -or -not $certificatePasswordID) { continue }
        $certificateLinkedBefore=$certificatePlan.($certificatePassword.Website) -eq $certificatePlan.HuduID
        $certificatePlan.($certificatePassword.Flag)=$certificateLinkedBefore
        if ($certificateLinkedBefore) { continue }
        try {
            $certificateWriteErrors=@()
            $certificateRelation=New-HuduRelation -FromableType Website -FromableID $certificatePlan.HuduID -ToableType AssetPassword -ToableID $certificatePasswordID `
                -Description 'Imported ITGlue certificate material' -ErrorAction Stop -ErrorVariable certificateWriteErrors
            if ($certificateWriteErrors.Count -or -not $certificateRelation) { throw 'No relation returned.' }
            $certificatePlan.($certificatePassword.Flag)=$true
            $certificatePlan.($certificatePassword.Website)=$certificatePlan.HuduID
        } catch { $certificatePlan.Reason += ' A saved password could not be linked to the website; retry the job.' }
        Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint
    }
    $certificatePlan.Status=if ($certificatePlan.ArchiveStatus -eq 'Imported' -or $certificatePlan.KeyStatus -eq 'Imported' -or $certificatePlan.SSLStatus -eq 'Imported') {'Imported'} else {'Failed'}
    Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint
}
Write-Host "Certificates: $(@($CertificateMigrationResults | Where-Object ArchiveStatus -eq Imported).Count) originals archived; $(@($CertificateMigrationResults | Where-Object SSLStatus -eq Imported).Count) native SSL records; $(@(Get-HuduCertificateManualActions -Results $CertificateMigrationResults).Count) need review. See Certificates.json." -ForegroundColor Cyan
