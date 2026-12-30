[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CsvPath,
    [Parameter(Mandatory)][string]$MigrationLogsPath,
    [Parameter(Mandatory)][Alias('MatchedCompanies')][AllowEmptyCollection()][object[]]$CompanyMappings,
    [object[]]$SourceOrganizations = @(), # retained for older job calls; scope comes from CompanyMappings
    [version]$HuduVersion,
    [bool]$ImportDomains = $true,
    [bool]$DisableWebsiteMonitoring = $false,
    [bool]$CertificatesAsAssets = $true,
    [switch]$PlanOnly
)

if (-not (Get-Command Get-HuduCertificateCompanyMatches -ListImported -ErrorAction Ignore)) { . "$PSScriptRoot/../CompanyMatching.ps1" }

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
        Mode='Website'; AssetID=0; AssetStatus='None'; AssetStorage='Inline'; HasCertificateMaterial=(-not [string]::IsNullOrWhiteSpace($material.Archive))
        ArchiveLinkedAssetID=0; KeyLinkedAssetID=0; AssetFieldLengths=@{}; AssetCappedFields=@{}
        CommonName=''; Subject=''; OU=''; SubjectOrganization=''; Country=''; Issuer=''; SerialNumber=''; CertificateType=''; SignatureAlgorithm=''; SAN=''; EKU=''
        CertificatePasswordID=0; ArchiveStatus='None'; ArchiveLinked=$false; ArchiveLinkedWebsiteID=0; SSLStatus='Pending'; WebsiteStatus='Pending'
        KeyID=0; KeyLinked=$false; KeyLinkedWebsiteID=0; HasPrivateKey=(-not [string]::IsNullOrWhiteSpace($material.PrivateKey)); KeyStatus='None'
        HasCSR=(-not [string]::IsNullOrWhiteSpace((Get-HuduCompanyProperty $Row 'certificate_signing_request')))
    }
    if (-not $plan.Name) { $plan.Name = "Certificate $id" }
    if ($plan.HasPrivateKey) { $plan.KeyStatus = 'Pending' }
    if (-not [string]::IsNullOrWhiteSpace($material.Archive)) { $plan.ArchiveStatus = 'Pending' }
    if ([string]::IsNullOrWhiteSpace($material.Archive) -and -not $plan.HasPrivateKey) {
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
        $subjectLines = $certificate.SubjectName.Decode([Security.Cryptography.X509Certificates.X500DistinguishedNameFlags]::UseNewLines) -split '\r?\n'
        foreach ($attribute in @(@('OU','OU'),@('SubjectOrganization','O'),@('Country','C'))) {
            $prefix = '^' + $attribute[1] + '\s*=\s*'
            $plan.($attribute[0]) = @($subjectLines | Where-Object { $_ -match $prefix } | ForEach-Object { ($_ -replace $prefix,'').Trim('"') }) -join '; '
        }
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
        $plan.EKU = $purposes -join '; '
        $plan.CertificateType = if ($isCA) { 'Certificate Authority' } elseif ($purposes.Count) { $purposes -join '; ' } else { 'Unrestricted' }
        $plan.Algorithm = $certificate.PublicKey.Oid.Value
        if ($certificate.NotAfter -lt (Get-Date)) { $plan.Reason += ' Certificate is expired.' }
        if ($certificate.NotBefore -gt (Get-Date)) { $plan.Reason += ' Certificate is not yet valid.' }
    } catch { $plan.Reason += ' Local X.509 metadata was unavailable; import will still be attempted.' }
    finally { if ($certificate) { $certificate.Dispose() } }
    foreach ($fallback in @(@('OU','subject_organizational_unit'),@('SubjectOrganization','subject_organization'),@('Country','subject_country'),@('EKU','enhanced_key_usage_list'),@('SAN','subject_alternative_name'),@('SignatureAlgorithm','signature_algorithm'),@('Issuer','issued_by'))) {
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

function ConvertFrom-HuduCertificatePasswordResponse {
    param([AllowNull()]$Response)
    foreach ($item in @($Response)) {
        if ($null -eq $item) { continue }
        $isWrapper=$false
        foreach ($name in @('asset_passwords','asset_password')) {
            $hasProperty=if ($item -is [Collections.IDictionary]) { $item.Contains($name) } else { $null -ne $item.PSObject.Properties[$name] }
            if ($hasProperty) {
                ConvertFrom-HuduCertificatePasswordResponse -Response (Get-HuduCompanyProperty $item $name)
                $isWrapper=$true
                break
            }
        }
        if (-not $isWrapper) { $item }
    }
}

function Get-HuduCertificatePasswordRecord {
    param([int]$ID, [int]$CompanyID)
    $errors=@()
    $response=Get-HuduPasswords -Id $ID -ErrorAction Stop -ErrorVariable errors
    $passwords=@(ConvertFrom-HuduCertificatePasswordResponse -Response $response)
    if ($errors.Count -or $passwords.Count -ne 1 -or
        [string](Get-HuduCompanyProperty $passwords[0] 'id') -ne [string]$ID -or
        [string](Get-HuduCompanyProperty $passwords[0] 'company_id') -ne [string]$CompanyID) { throw 'Password detail lookup returned no unique scoped record.' }
    return $passwords[0]
}

function Save-HuduCertificatePassword {
    [CmdletBinding()]
    param([int]$CompanyID, [string]$Name, [string]$Value, [string]$Marker, [string]$Identity, [int]$AssetID=0)
    # Check the actual value as well as ownership. A key can change without
    # changing the certificate fingerprint used by older ownership markers.
    $valueHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Value)))
    $candidateNames=@($Name, "$Name [$($Identity.Substring(0,12))]", "$Name [$($Identity.Substring(0,12))-$($valueHash.Substring(0,12))]")
    if ($AssetID) { $candidateNames += "$Name [$($valueHash.Substring(0,12))-asset-$AssetID]" }
    $lookup={
        param([string]$Candidate)
        $errors=@()
        $response=Get-HuduPasswords -CompanyId $CompanyID -Name $Candidate -ErrorAction Stop -ErrorVariable errors
        if ($errors.Count) { throw 'Password name lookup failed.' }
        $records=@(ConvertFrom-HuduCertificatePasswordResponse -Response $response)
        if (@($records | Where-Object { [string](Get-HuduCompanyProperty $_ 'id') -notmatch '^[1-9]\d*$' -or
            $null -eq (Get-HuduCompanyProperty $_ 'company_id') }).Count) { throw 'Password name lookup returned an unrecognized response.' }
        $records | Where-Object {
            (Get-HuduCompanyProperty $_ 'name') -ceq $Candidate -and [string](Get-HuduCompanyProperty $_ 'company_id') -eq [string]$CompanyID
        }
    }
    $reuse={
        param([object[]]$Passwords)
        $owned=@($Passwords | Where-Object { ([string](Get-HuduCompanyProperty $_ 'description')).Contains($Marker) })
        if ($owned.Count -ne 1) { return }
        $password=$owned[0]
        $savedValue=(Get-HuduCompanyProperty $password 'password') ?? (Get-HuduCompanyProperty $password 'value')
        if ($null -eq $savedValue -or $AssetID) {
            $password=Get-HuduCertificatePasswordRecord -ID $password.id -CompanyID $CompanyID
            $savedValue=(Get-HuduCompanyProperty $password 'password') ?? (Get-HuduCompanyProperty $password 'value')
        }
        if ($null -eq $savedValue) { throw 'Password value could not be verified.' }
        if ([string]$savedValue -cne $Value) { return }
        $parentID=Get-HuduCompanyProperty $password 'passwordable_id'
        $parentType=Get-HuduCompanyProperty $password 'passwordable_type'
        # An owned password attached to another asset stays there.
        if ($AssetID -and ($parentID -or $parentType) -and ($parentType -ine 'Asset' -or [string]$parentID -ne [string]$AssetID)) { return }
        return $password
    }
    foreach ($candidateName in $candidateNames) {
        $passwords=@(& $lookup $candidateName)
        if ($passwords.Count) {
            $password=& $reuse $passwords
            if ($password) { return $password }
            continue
        }
        try {
            $errors=@()
            $parentFields=if ($AssetID) { @{PasswordableType='Asset';PasswordableId=$AssetID} } else { @{} }
            $response=New-HuduPassword -CompanyId $CompanyID -Name $candidateName -Password $Value -Description $Marker -InPortal $false @parentFields -ErrorAction Stop -ErrorVariable errors
            $created=@(ConvertFrom-HuduCertificatePasswordResponse -Response $response)
            if ($errors.Count -or $created.Count -ne 1 -or [string](Get-HuduCompanyProperty $created[0] 'id') -notmatch '^[1-9]\d*$' -or
                [string](Get-HuduCompanyProperty $created[0] 'company_id') -ne [string]$CompanyID) { throw 'No unique scoped password returned.' }
            return $created[0]
        } catch {
            # The create may have committed before its response failed or was
            # empty. Re-read the same name; never issue a blind second POST.
            $password=& $reuse @(& $lookup $candidateName)
            if ($password) { return $password }
            throw 'Password create could not be verified by response or lookup.'
        }
    }
    throw 'Destination password names conflict.'
}

function Get-HuduCertificateManualActions {
    param([object[]]$Results)
    foreach ($result in $Results) {
        $isAsset=(Get-HuduCompanyProperty $result 'Mode') -eq 'Asset'
        $targetID=if ($isAsset) { $result.AssetID } else { $result.HuduID }
        $storage=Get-HuduCompanyProperty $result 'AssetStorage'
        $needsLinks=-not $isAsset -or $storage -in @('RelatedPasswords','InlineWithArchive','InlineWithKey')
        $needsReview = $result.Status -in @('Review','Failed') -or $result.KeyStatus -eq 'Failed' -or
            (Get-HuduCompanyProperty $result 'AssetStatus') -eq 'Failed' -or
            (Get-HuduCompanyProperty $result 'ArchiveStatus') -eq 'Failed' -or
            (Get-HuduCompanyProperty $result 'WebsiteStatus') -eq 'Failed' -or
            ($needsLinks -and $targetID -gt 0 -and (
                (($storage -ne 'InlineWithArchive' -or $result.KeyID -gt 0) -and $result.KeyStatus -eq 'Imported' -and -not (Get-HuduCompanyProperty $result 'KeyLinked')) -or
                ((Get-HuduCompanyProperty $result 'ArchiveStatus') -eq 'Imported' -and -not (Get-HuduCompanyProperty $result 'ArchiveLinked'))
            ))
        if (-not $needsReview) { continue }
        [pscustomobject]@{
            ManualActionKey="CertificateImport:$($result.ITGID)"; Document_Name=$result.Name
            Company_Name=$result.Organization; Type='SSL Certificate'; HuduID=$targetID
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
        if ($saved -and ($saved.Name -ne 'Certificates' -or [string]$saved.ID -ne [string]$layout.id)) { throw 'The saved Certificates layout does not match the destination layout.' }
    } elseif ($saved) {
        throw 'The saved Certificates layout is missing or renamed; restore it before retrying.'
    } else {
        $errors = @()
        $layout = New-HuduAssetLayout -Name 'Certificates' -Icon 'fas fa-certificate' -Color '#6136ff' -IconColor '#ffffff' `
            -Fields @(New-MigrationLayoutFields -LayoutType Certificates) -IncludePasswords $true -ErrorAction Stop -ErrorVariable errors
        $layout = (Get-HuduCompanyProperty $layout 'asset_layout') ?? $layout
        if ($errors.Count -or -not (Get-HuduCompanyProperty $layout 'id')) { throw 'Hudu returned no certificate asset layout.' }
        Save-HuduCertificateResults -Results @([pscustomobject]@{ID=$layout.id;Name='Certificates'}) -Path $path
    }
    # Verify compatibility before changing a layout or sending any material.
    $layoutID=$layout.id
    $errors = @()
    $layout = Get-HuduAssetLayouts -LayoutId $layout.id -ErrorAction Stop -ErrorVariable errors
    $layout = (Get-HuduCompanyProperty $layout 'asset_layout') ?? $layout
    if ($errors.Count -or -not $layout -or [string](Get-HuduCompanyProperty $layout 'id') -ne [string]$layoutID -or
        ([string](Get-HuduCompanyProperty $layout 'name')).Trim() -ine 'Certificates') { throw 'Could not verify certificate layout fields.' }
    $update = Get-HuduCertificateLayoutUpdate -Layout $layout -Owned ([bool]$saved)
    if ($update.Changed -or (Get-HuduCompanyProperty $layout 'include_passwords') -notin @($true,'true')) {
        $null = Set-HuduAssetLayout -Id $layoutID -Fields $update.Fields -IncludePasswords $true -ErrorAction Stop -ErrorVariable errors
        if ($errors.Count) { throw 'Could not extend the Certificates layout.' }
        $layout = Get-HuduAssetLayouts -LayoutId $layoutID -ErrorAction Stop -ErrorVariable errors
        $layout = (Get-HuduCompanyProperty $layout 'asset_layout') ?? $layout
        if ($errors.Count -or [string](Get-HuduCompanyProperty $layout 'id') -ne [string]$layoutID -or
            ([string](Get-HuduCompanyProperty $layout 'name')).Trim() -ine 'Certificates' -or
            (Get-HuduCompanyProperty $layout 'include_passwords') -notin @($true,'true') -or
            (Get-HuduCertificateLayoutUpdate -Layout $layout -Owned $true).Changed) { throw 'Could not verify the updated Certificates layout.' }
    }
    Save-HuduCertificateResults -Results @([pscustomobject]@{ID=$layoutID;Name='Certificates'}) -Path $path
    return $layout
}

function Get-HuduCertificateAssetField {
    param($Asset, [string]$Label)
    $aliases = @{'Cert Issued'='Issued At';'Cert Expires'='Expires At';'Subject Alternative Name'='Subject Alternative Names';'Serial'='Serial Number'}
    foreach ($name in @($Label) + @($aliases[$Label] | Where-Object { $_ })) {
        foreach ($field in @((Get-HuduCompanyProperty $Asset 'fields') ?? (Get-HuduCompanyProperty $Asset 'custom_fields'))) {
            $value = if ((Get-HuduCompanyProperty $field 'label') -ceq $name) { Get-HuduCompanyProperty $field 'value' } else { Get-HuduCompanyProperty $field $name }
            if ($null -ne $value -and -not ($value -is [string] -and $value.Length -eq 0)) { return $value }
        }
    }
    return $null
}

function Get-HuduCertificateAssets {
    param([int]$CompanyID, [int]$LayoutID)
    $errors=@()
    $assets=@(foreach ($archived in @($false,$true)) {
        Get-HuduAssets -CompanyId $CompanyID -AssetLayoutId $LayoutID -Archived:$archived -ErrorAction Stop -ErrorVariable +errors | ForEach-Object {
            (Get-HuduCompanyProperty $_ 'assets') ?? (Get-HuduCompanyProperty $_ 'asset') ?? $_
        }
    })
    if ($errors.Count) { throw 'Incomplete certificate asset collection.' }
    $assets | Where-Object {
        [string](Get-HuduCompanyProperty $_ 'company_id') -eq [string]$CompanyID -and
        [string](Get-HuduCompanyProperty $_ 'asset_layout_id') -eq [string]$LayoutID
    } | Sort-Object id -Unique
}

function Find-HuduCertificateAsset {
    param([object[]]$Assets, $Plan)
    $found=@($Assets | Where-Object {
        [string](Get-HuduCertificateAssetField $_ 'ITGlue ID') -ceq $Plan.ITGID -and
        [string](Get-HuduCertificateAssetField $_ 'Source Fingerprint') -ceq $Plan.ArchiveFingerprint
    })
    if ($found.Count -gt 1) { throw 'Multiple assets match this source certificate.' }
    if ($found.Count) {
        if ((Get-HuduCompanyProperty $found[0] 'archived') -in @($true,'true') -or (Get-HuduCompanyProperty $found[0] 'archived_at')) { throw 'The matching asset is archived.' }
        return $found[0]
    }
}

function ConvertTo-HuduCertificateAssetText {
    param([string]$Label, [string]$Value)
    $limit=if ($Label -in @('Subject Alternative Name','Subject Alternative Names')) {1024} else {8192}
    if ($Value.Length -gt $limit) {
        if ($Label -in @('Certificate','Private Key','Intermediate Chain','Certificate Signing Request')) { return '' }
        if ([char]::IsHighSurrogate($Value[$limit-1])) { $limit-- }
        return $Value.Substring(0,$limit)
    }
    return $Value
}

function Test-HuduCertificateInlineMaterial {
    param($Asset, $Material)
    foreach ($pair in @(@('Certificate','Certificate'),@('Private Key','PrivateKey'),@('Intermediate Chain','Chain'),@('Certificate Signing Request','CSR'))) {
        $value=[string](Get-HuduCertificateAssetField $Asset $pair[0])
        $original=[string]$Material.($pair[1])
        if ($value -ceq $original -or $value -ceq (ConvertTo-HuduCertificateAssetText -Label $pair[0] -Value $original)) { continue }
        # Recognize legacy previews so their originals can be attached before
        # clearing the incomplete field, without creating a duplicate asset.
        if ($value.Length -in @(8192,16000) -and $original.Length -gt $value.Length -and $original.StartsWith($value,[StringComparison]::Ordinal)) { continue }
        return $false
    }
    return $true
}

function Get-HuduCertificateAssetFields {
    param($Plan, $Material)
    $fields=[ordered]@{
        'Certificate'=$Material.Certificate; 'Private Key'=$Material.PrivateKey; 'Intermediate Chain'=$Material.Chain; 'Certificate Signing Request'=$Material.CSR
        'Host'=$Plan.Website; 'Common Name'=$Plan.CommonName; 'Subject'=$Plan.Subject; 'Organizational Unit'=$Plan.OU; 'Issuer'=$Plan.Issuer
        'Organization'=$Plan.SubjectOrganization; 'Country'=$Plan.Country; 'Enhanced Key Usage List'=$Plan.EKU
        'Serial'=$Plan.SerialNumber; 'Certificate Type'=$Plan.CertificateType; 'Public Key Algorithm'=$Plan.Algorithm
        'Signature Algorithm'=$Plan.SignatureAlgorithm; 'Subject Alternative Name'=$Plan.SAN; 'Certificate SHA256'=$Plan.Fingerprint
        'ITGlue ID'=$Plan.ITGID; 'Source Fingerprint'=$Plan.ArchiveFingerprint; 'Enable HTTPS Check'=$false
        'Notes'='<p>' + [net.webutility]::HtmlEncode($Plan.Reason) + '</p>'
    }
    if ($Plan.NotBefore) { $fields['Cert Issued']=([datetimeoffset]::Parse($Plan.NotBefore)).UtcDateTime.ToString('yyyy-MM-dd') }
    if ($Plan.NotAfter) { $fields['Cert Expires']=([datetimeoffset]::Parse($Plan.NotAfter)).UtcDateTime.ToString('yyyy-MM-dd') }
    $fields['Certificate Info']='<dl>' + (@(foreach ($label in @('Common Name','Issuer','Cert Issued','Cert Expires','Certificate Type','ITGlue ID')) {
        if ($fields[$label]) { '<dt>' + $label + '</dt><dd>' + [net.webutility]::HtmlEncode([string]$fields[$label]) + '</dd>' }
    }) -join '') + '</dl>'
    if (@('Certificate','Private Key','Intermediate Chain','Certificate Signing Request' | Where-Object { ([string]$fields[$_]).Length -gt 8192 }).Count) {
        $fields['Notes'] += '<p>Oversized cryptographic fields are omitted from the asset. See its passwords for the complete originals.</p>'
    }
    return $fields
}

# Only backfill missing public fields on a positively identified inline asset.
# Retain all existing custom values, including user notes and checked flags.
function Update-HuduCertificateAssetFields {
    param($Asset, [Collections.IDictionary]$Fields, [string[]]$ClearFields=@())
    $merged=[ordered]@{}
    foreach ($field in @((Get-HuduCompanyProperty $Asset 'fields') ?? (Get-HuduCompanyProperty $Asset 'custom_fields'))) {
        $label=Get-HuduCompanyProperty $field 'label'
        if ($label) { $merged[$label]=Get-HuduCompanyProperty $field 'value' }
        elseif ($field -is [Collections.IDictionary]) { foreach ($key in $field.Keys) { $merged[$key]=$field[$key] } }
        else { foreach ($property in $field.PSObject.Properties) { $merged[$property.Name]=$property.Value } }
    }
    $changed=$false
    foreach ($label in $ClearFields) {
        if ($merged.Contains($label) -and $merged[$label]) { $merged[$label]=''; $changed=$true }
    }
    foreach ($label in $Fields.Keys) {
        if ($label -in @('Certificate','Private Key','Intermediate Chain','Certificate Signing Request')) { continue }
        $empty = -not $merged.Contains($label) -or $null -eq $merged[$label] -or ($merged[$label] -is [string] -and $merged[$label].Length -eq 0)
        if ($empty -and $null -ne $Fields[$label] -and -not ($Fields[$label] -is [string] -and $Fields[$label].Length -eq 0)) {
            $merged[$label]=$Fields[$label]; $changed=$true
        }
    }
    if (-not $changed) { return $Asset }
    $errors=@()
    $apiFields=[ordered]@{}
    foreach ($label in $merged.Keys) {
        $apiFields[($label -replace ' ', '_').ToLower()]=$merged[$label]
    }
    $updated=Set-HuduAsset -Id $Asset.id -CompanyId $Asset.company_id -ExistingAsset $Asset -Fields @($apiFields) -ErrorAction Stop -ErrorVariable errors
    $updated=(Get-HuduCompanyProperty $updated 'asset') ?? $updated
    if ($errors.Count -or [string](Get-HuduCompanyProperty $updated 'id') -ne [string]$Asset.id -or
        [string](Get-HuduCompanyProperty $updated 'company_id') -ne [string]$Asset.company_id -or
        [string](Get-HuduCompanyProperty $updated 'asset_layout_id') -ne [string]$Asset.asset_layout_id) { throw 'Could not verify certificate asset field update.' }
    return $updated
}

function New-HuduCertificateAsset {
    param([int]$CompanyID, [int]$LayoutID, [string]$Name, [Collections.IDictionary]$Fields)
    $errors=@()
    $apiFields=[ordered]@{}
    foreach ($label in $Fields.Keys) {
        $apiFields[($label -replace ' ', '_').ToLower()]=$Fields[$label]
    }
    $asset=New-HuduAsset -CompanyId $CompanyID -AssetLayoutId $LayoutID -Name $Name -Fields @($apiFields) -ErrorAction Stop -ErrorVariable errors
    $asset=(Get-HuduCompanyProperty $asset 'asset') ?? $asset
    if ($errors.Count -or -not (Get-HuduCompanyProperty $asset 'id') -or
        [string](Get-HuduCompanyProperty $asset 'company_id') -ne [string]$CompanyID -or
        [string](Get-HuduCompanyProperty $asset 'asset_layout_id') -ne [string]$LayoutID) { throw 'Hudu returned no verified certificate asset.' }
    return $asset
}

function Confirm-HuduCertificateRelation {
    param([ValidateSet('Asset','Website')][string]$FromType, [int]$FromID, [int]$PasswordID)
    $find={
        $errors=@()
        $relations=@(Get-HuduRelations -FromableType $FromType -FromableId $FromID -ToableType AssetPassword -ToableId $PasswordID -ErrorAction Stop -ErrorVariable errors | ForEach-Object {
            (Get-HuduCompanyProperty $_ 'relations') ?? (Get-HuduCompanyProperty $_ 'relation') ?? $_
        })
        if ($errors.Count) { throw 'Could not verify certificate asset relations.' }
        @($relations | Where-Object {
            (Get-HuduCompanyProperty $_ 'fromable_type') -eq $FromType -and [string](Get-HuduCompanyProperty $_ 'fromable_id') -eq [string]$FromID -and
            (Get-HuduCompanyProperty $_ 'toable_type') -eq 'AssetPassword' -and [string](Get-HuduCompanyProperty $_ 'toable_id') -eq [string]$PasswordID
        }).Count -gt 0
    }
    $canRead=[bool](Get-Command Get-HuduRelations -ListImported -ErrorAction Ignore)
    if ($canRead -and (& $find)) { return $true }
    try {
        $errors=@()
        $relation=New-HuduRelation -FromableType $FromType -FromableID $FromID -ToableType AssetPassword -ToableID $PasswordID `
            -Description 'Imported ITGlue certificate material' -ErrorAction Stop -ErrorVariable errors
        if (-not $errors.Count -and $relation) { return $true }
    } catch { }
    # Some successful writes have no response body, or fail after commit.
    if ($canRead) { return (& $find) }
    return $false
}

function Confirm-HuduCertificatePasswordAsset {
    param($Password, [int]$CompanyID, [int]$AssetID)
    $records=@(ConvertFrom-HuduCertificatePasswordResponse -Response $Password)
    if ($records.Count -ne 1) { throw 'No unique password to attach.' }
    $Password=$records[0]
    $passwordID=[int]$Password.id
    $attached={ param($Current)
        [string](Get-HuduCompanyProperty $Current 'company_id') -eq [string]$CompanyID -and
        (Get-HuduCompanyProperty $Current 'passwordable_type') -ieq 'Asset' -and
        [string](Get-HuduCompanyProperty $Current 'passwordable_id') -eq [string]$AssetID
    }
    if (& $attached $Password) { return $true }
    $current=Get-HuduCertificatePasswordRecord -ID $passwordID -CompanyID $CompanyID
    if (& $attached $current) { return $true }
    if ((Get-HuduCompanyProperty $current 'passwordable_id') -or (Get-HuduCompanyProperty $current 'passwordable_type')) { throw 'Password is already attached to another record.' }
    try {
        $errors=@()
        # Some HuduAPI versions double-wrap Get-HuduPasswords in
        # Set-HuduPassword. Send only the parent fields with exactly one wrapper.
        $body=@{asset_password=@{passwordable_type='Asset';passwordable_id=$AssetID}} | ConvertTo-Json -Depth 4
        $response=Invoke-HuduRequest -Method PUT -Resource "/api/v1/asset_passwords/$passwordID" -Body $body -ErrorAction Stop -ErrorVariable errors
        $updated=@(ConvertFrom-HuduCertificatePasswordResponse -Response $response)
        if (-not $errors.Count -and $updated.Count -eq 1 -and [string](Get-HuduCompanyProperty $updated[0] 'id') -eq [string]$passwordID -and (& $attached $updated[0])) { return $true }
    } catch { }
    # Attachment updates can succeed with no body or a lost response.
    return (& $attached (Get-HuduCertificatePasswordRecord -ID $passwordID -CompanyID $CompanyID))
}

function Get-HuduCertificateWebsites {
    $errors=@()
    $websites=@(Get-HuduWebsites -ErrorAction Stop -ErrorVariable errors | ForEach-Object {
        (Get-HuduCompanyProperty $_ 'websites') ?? (Get-HuduCompanyProperty $_ 'website') ?? $_
    })
    if ($errors.Count) { throw 'Incomplete website collection.' }
    return $websites
}

function Find-HuduCertificateWebsite {
    param([object[]]$Websites, $Plan, [string]$Marker)
    $owned=@($Websites | Where-Object {
        [string](Get-HuduCompanyProperty $_ 'company_id') -eq [string]$Plan.CompanyID -and
        ([string](Get-HuduCompanyProperty $_ 'notes')).Contains($Marker) -and
        (Get-HuduCompanyProperty $_ 'archived') -notin @($true,'true') -and
        -not (Get-HuduCompanyProperty $_ 'archived_at') -and
        (Get-HuduCompanyProperty $_ 'tracking_mode') -ne 'domain'
    })
    if ($owned.Count -gt 1) { throw 'Multiple websites match this source certificate.' }
    if ($owned.Count) { return $owned[0] }
}

function Set-HuduCertificateWebsiteResult {
    param($Plan, $Website, [bool]$NativeSSL)
    $Plan.Website=[string]$Website.name
    if ($Plan.Website -like '*.authenticationkey.invalid') { $Plan.WebsiteSource='SourceID'; $Plan.Internal=$true }
    $Plan.HuduID=[int]$Website.id
    $Plan.WebsiteStatus='Imported'
    $Plan.SSLStatus=if ($NativeSSL) {'Imported'} else {'Disabled'}
}

function Save-HuduCertificateAssetFallback {
    param($Plan, $Material, [object[]]$State, [string]$Checkpoint, [switch]$Inline, [bool]$ArchiveRequired=$true, [bool]$KeyRequired=$true)
    $Plan.AssetStorage=if (-not $Inline) {'RelatedPasswords'} elseif ($ArchiveRequired) {'InlineWithArchive'} else {'InlineWithKey'}
    $Plan.ArchiveStatus=if (-not $ArchiveRequired) {'NotNeeded'} elseif ([string]::IsNullOrWhiteSpace($Material.Archive)) {'None'} else {'Pending'}
    if ($KeyRequired) { $Plan.KeyStatus=if ($Plan.HasPrivateKey) {'Pending'} else {'None'} }
    $Plan.Reason += $(if ($Inline) {' Oversized cryptographic fields are omitted; complete originals are preserved in the asset passwords.'} else {' Inline asset submission failed or its original material could not be verified; full material is preserved in asset passwords.'})
    foreach ($part in @(
        @{Suffix='certificate';Value=$Material.Archive;Status='ArchiveStatus';ID='CertificatePasswordID';Flag='ArchiveLinked';Target='ArchiveLinkedAssetID';Identity=$Plan.ArchiveFingerprint;Marker="[ITGlue SSL archive $($Plan.ITGID); SHA256 $($Plan.ArchiveFingerprint)]"}
        @{Suffix='private key';Value=$Material.PrivateKey;Status='KeyStatus';ID='KeyID';Flag='KeyLinked';Target='KeyLinkedAssetID';Identity=$Plan.Fingerprint;Marker="[ITGlue SSL $($Plan.ITGID); SHA256 $($Plan.Fingerprint)]"}
    )) {
        if (($part.Status -eq 'KeyStatus' -and -not $KeyRequired) -or ($part.Status -eq 'ArchiveStatus' -and -not $ArchiveRequired)) { continue }
        if ($Plan.($part.Status) -ne 'Pending') { continue }
        try {
            $password=Save-HuduCertificatePassword -CompanyID $Plan.CompanyID -Name "ITGlue SSL $($Plan.ITGID) - $($Plan.Name) - $($part.Suffix)" `
                -Value $part.Value -Marker $part.Marker -Identity $part.Identity -AssetID $Plan.AssetID
            if ($Plan.($part.ID) -ne [int]$password.id) { $Plan.($part.Target)=0; $Plan.($part.Flag)=$false }
            $Plan.($part.ID)=[int]$password.id
            $Plan.($part.Status)='Imported'
        } catch {
            $Plan.($part.Status)='Failed'
            $Plan.Reason += " The $($part.Suffix) password could not be saved or verified; retry the job."
        }
        Save-HuduCertificateResults -Results $State -Path $Checkpoint
        if ($Plan.($part.Status) -ne 'Imported' -or -not $Plan.AssetID) { continue }
        $Plan.($part.Flag)=$false; $Plan.($part.Target)=0
        try {
            if (-not (Confirm-HuduCertificatePasswordAsset -Password $password -CompanyID $Plan.CompanyID -AssetID $Plan.AssetID)) { throw 'Password attachment could not be verified.' }
            $Plan.($part.Flag)=$true; $Plan.($part.Target)=$Plan.AssetID
        } catch { $Plan.Reason += ' A saved password could not be attached to the asset; retry the job.' }
        Save-HuduCertificateResults -Results $State -Path $Checkpoint
    }
}

function Sync-HuduCertificateAssets {
    param([object[]]$Work, $Layout, [object[]]$State, [string]$Checkpoint, [object[]]$Previous=@())
    $byCompany=@{}
    foreach ($item in $Work) {
        $plan=$item.Plan; $material=$item.Material; $asset=$null
        $prior=@($Previous | Where-Object {
            $_.ITGID -eq $plan.ITGID -and $_.CompanyID -eq $plan.CompanyID -and
            (Get-HuduCompanyProperty $_ 'ArchiveFingerprint') -eq $plan.ArchiveFingerprint
        })
        foreach ($saved in $prior) {
            foreach ($field in @('CertificatePasswordID','KeyID','ArchiveLinkedAssetID','KeyLinkedAssetID','AssetFieldLengths','AssetCappedFields')) {
                $value=Get-HuduCompanyProperty $saved $field
                if ($null -ne $value) { $plan.$field=$value }
            }
        }
        try {
            $companyID=[int]$plan.CompanyID
            if (-not $byCompany.ContainsKey($companyID)) { $byCompany[$companyID]=@(Get-HuduCertificateAssets -CompanyID $companyID -LayoutID $Layout.id) }
            $asset=Find-HuduCertificateAsset -Assets $byCompany[$companyID] -Plan $plan
            $fallback=$asset -and -not (Test-HuduCertificateInlineMaterial -Asset $asset -Material $material)
            $fields=Get-HuduCertificateAssetFields -Plan $plan -Material $material
            foreach ($label in @($fields.Keys)) {
                if ($fields[$label] -is [bool]) { continue }
                $fields[$label]=ConvertTo-HuduCertificateAssetText -Label $label -Value $fields[$label]
                if ($label -in @('Certificate','Private Key','Intermediate Chain','Certificate Signing Request') -and -not $fields[$label]) { $fields.Remove($label) }
            }
            if (-not $asset) {
                $name="$($plan.Name) [ITGlue $($plan.ITGID)]"
                if (@($byCompany[$companyID] | Where-Object name -eq $name).Count) { $name += " [$($plan.ArchiveFingerprint.Substring(0,12))]" }
                if (@($byCompany[$companyID] | Where-Object name -eq $name).Count) { throw 'Certificate asset name conflict.' }
                $originalFields=Get-HuduCertificateAssetFields -Plan $plan -Material $material
                $plan.AssetFieldLengths=@{}; $plan.AssetCappedFields=@{}
                foreach ($label in @($originalFields.Keys)) {
                    if ($originalFields[$label] -is [bool]) { continue }
                    $value=[string]$originalFields[$label]
                    $plan.AssetFieldLengths[$label]=$value.Length
                    $submittedLength=if ($fields.Contains($label)) { ([string]$fields[$label]).Length } else {0}
                    if ($submittedLength -lt $value.Length) { $plan.AssetCappedFields[$label]=$submittedLength }
                }
                $inventoryVerified=$true
                try {
                    $asset=New-HuduCertificateAsset -CompanyID $companyID -LayoutID $Layout.id -Name $name -Fields $fields
                    $byCompany[$companyID]+=$asset
                } catch {
                    # A 500/timeout may occur after commit. Reconcile before any
                    # second create; an unverified inventory must never allow it.
                    $fallback=$true
                    try {
                        $byCompany[$companyID]=@(Get-HuduCertificateAssets -CompanyID $companyID -LayoutID $Layout.id)
                        $asset=Find-HuduCertificateAsset -Assets $byCompany[$companyID] -Plan $plan
                        if ($asset -and (Test-HuduCertificateInlineMaterial -Asset $asset -Material $material)) { $fallback=$false }
                        if (-not $asset -and @($byCompany[$companyID] | Where-Object name -eq $name).Count) { $inventoryVerified=$false }
                    } catch { $inventoryVerified=$false; $asset=$null }
                }
                if ($fallback -and -not $asset -and $inventoryVerified) {
                    $minimal=[ordered]@{
                        'ITGlue ID'=$plan.ITGID; 'Source Fingerprint'=$plan.ArchiveFingerprint; 'Certificate SHA256'=$plan.Fingerprint
                        'Notes'='<p>See this asset''s passwords for the full certificate/key material; inline asset submission failed.</p>'
                        'Enable HTTPS Check'=$false
                    }
                    foreach ($dateField in @('Cert Issued','Cert Expires')) { if ($fields.Contains($dateField)) { $minimal[$dateField]=$fields[$dateField] } }
                    try {
                        $asset=New-HuduCertificateAsset -CompanyID $companyID -LayoutID $Layout.id -Name $name -Fields $minimal
                        $byCompany[$companyID]+=$asset
                    } catch {
                        try {
                            $byCompany[$companyID]=@(Get-HuduCertificateAssets -CompanyID $companyID -LayoutID $Layout.id)
                            $asset=Find-HuduCertificateAsset -Assets $byCompany[$companyID] -Plan $plan
                        } catch { $asset=$null }
                    }
                }
            }
            if ($asset) { $plan.AssetID=[int]$asset.id; $plan.AssetStatus='Imported' }
            else { $plan.AssetStatus='Failed'; $plan.Reason += ' A certificate asset could not be created or verified; retry the job.' }
            Save-HuduCertificateResults -Results $State -Path $Checkpoint
            if ($fallback) {
                Save-HuduCertificateAssetFallback -Plan $plan -Material $material -State $State -Checkpoint $Checkpoint
            } else {
                if ($plan.HasPrivateKey) { $plan.KeyStatus='Imported' }
                $needsArchive=@(@(@('Certificate','Certificate'),@('Intermediate Chain','Chain'),@('Certificate Signing Request','CSR')) | Where-Object {
                    [string]$material.($_[1]) -cne (ConvertTo-HuduCertificateAssetText -Label $_[0] -Value $material.($_[1])) -and
                    [string](Get-HuduCertificateAssetField $asset $_[0]) -cne [string]$material.($_[1])
                }).Count -gt 0
                $needsKeyPassword=$plan.HasPrivateKey -and [string](Get-HuduCertificateAssetField $asset 'Private Key') -cne [string]$material.PrivateKey
                if ($needsArchive -or $needsKeyPassword) {
                    Save-HuduCertificateAssetFallback -Plan $plan -Material $material -State $State -Checkpoint $Checkpoint -Inline -ArchiveRequired:$needsArchive -KeyRequired:$needsKeyPassword
                }
                # Replace legacy incomplete previews only after their originals
                # have been saved and attached. Complete fields stay intact.
                $legacyFields=@(); $clearFields=@(foreach ($pair in @(@('Certificate','Certificate'),@('Private Key','PrivateKey'),@('Intermediate Chain','Chain'),@('Certificate Signing Request','CSR'))) {
                    $value=[string](Get-HuduCertificateAssetField $asset $pair[0]); $original=[string]$material.($pair[1])
                    $backedUp=if ($pair[0] -eq 'Private Key') { $plan.KeyStatus -eq 'Imported' -and $plan.KeyLinked } else { $plan.ArchiveStatus -eq 'Imported' -and $plan.ArchiveLinked }
                    if ($value.Length -in @(8192,16000) -and $value.Length -lt $original.Length -and $original.StartsWith($value,[StringComparison]::Ordinal)) {
                        $legacyFields += $pair[0]
                        if ($backedUp) { $pair[0] }
                    }
                })
                if ($clearFields.Count -eq $legacyFields.Count) {
                    $asset=Update-HuduCertificateAssetFields -Asset $asset -Fields $fields -ClearFields $clearFields
                    $byCompany[$companyID]=@($byCompany[$companyID] | Where-Object id -ne $asset.id) + @($asset)
                }
            }
            $plan.Status=if ($asset -or $plan.ArchiveStatus -eq 'Imported' -or $plan.KeyStatus -eq 'Imported') {'Imported'} else {'Failed'}
        } catch {
            $plan.AssetStatus='Failed'; $plan.Status='Failed'
            if ($plan.HasPrivateKey -and $plan.KeyStatus -ne 'Imported') { $plan.KeyStatus='Failed' }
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

$certificateSkippedIDs=@()
$certificateWork = @()
foreach ($certificateRow in $certificateRows) {
    $certificateCompanies=@(Get-HuduCertificateCompanyMatches -Row $certificateRow -CompanyMappings $CompanyMappings)
    # The supplied matched-company list is the scope; global CSV names do not
    # establish ownership and must not generate review actions outside scope.
    if (-not $certificateCompanies.Count) { $certificateSkippedIDs += [string]$certificateRow.id; continue }
    $certificateCompany=$certificateCompanies | Where-Object { [string](Get-HuduCompanyProperty $_ 'HuduID') -match '^[1-9]\d*$' } | Select-Object -First 1
    if (-not $certificateCompany) {
        $CertificateMigrationResults += [pscustomobject]@{ITGID=$certificateRow.id;Name=(Get-HuduCompanyProperty $certificateRow 'name');Organization=$certificateRow.organization;CompanyID=0;Status='Review';Reason='The matched company has no valid Hudu company ID.';HuduID=0;KeyID=0;KeyStatus='Pending'}
        continue
    }
    $certificateMaterial = Get-ITGlueCertificateMaterial $certificateRow
    $certificatePlan = Get-ITGlueCertificatePlan -Row $certificateRow -Material $certificateMaterial
    if ($CertificatesAsAssets) {
        $certificatePlan.Mode='Asset'; $certificatePlan.AssetStatus='Pending'
        $certificatePlan.ArchiveStatus='NotNeeded'; $certificatePlan.SSLStatus='NotUsed'; $certificatePlan.WebsiteStatus='NotUsed'
        $certificatePlan.Reason='Certificate and key will be stored in confidential asset fields; parsed metadata is optional.'
    }
    $certificatePlan.CompanyID = [int]$certificateCompany.HuduID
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
# Let this job reconcile ambiguous creates before sending another POST. Reads
# must throw on failure, even when a previous migration job selected Silent.
$certificateRequestPolicy=$null
$certificateRequestPolicyChanged=$false
$certificateRequestOption=Get-Command Set-HuduRequestOption -ListImported -ErrorAction Ignore
try {
if ($certificateRequestOption) {
    foreach ($option in @('SkipPostRetry','SkipRetry','ErrorMode')) {
        if (-not $certificateRequestOption.Parameters.ContainsKey($option)) { throw "Update HuduAPI to support $option before importing certificates." }
    }
    $certificateRequestPolicy=& $certificateRequestOption
    foreach ($option in @('SkipPostRetry','SkipRetry','ErrorMode')) {
        if ($null -eq (Get-HuduCompanyProperty $certificateRequestPolicy $option)) { throw "Could not read the HuduAPI $option policy." }
    }
    $certificateRequestPolicyChanged=$true
    $null=& $certificateRequestOption -SkipPostRetry $true -SkipRetry $false -ErrorMode Throw
}
if ($CertificatesAsAssets) {
    $certificateState=@($certificateSaved | Where-Object { [string]$_.ITGID -notin @($CertificateMigrationResults.ITGID) -and -not ($_.Status -eq 'Review' -and [string]$_.ITGID -in $certificateSkippedIDs) }) + @($CertificateMigrationResults)
    Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint
    if ($certificateWork.Count) {
        . "$PSScriptRoot/../LayoutFields.ps1"
        $certificateLayout=Initialize-HuduCertificateAssetLayout -MigrationLogsPath $MigrationLogsPath
        Sync-HuduCertificateAssets -Work $certificateWork -Layout $certificateLayout -State $certificateState -Checkpoint $certificateCheckpoint -Previous $certificateSaved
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
    $certificateWebsites = @(Get-HuduCertificateWebsites)
} catch {
    # No website writes against an unverified collection, but vault archival
    # can proceed independently with its own scoped existence checks.
    $certificateWebsitesReadable = $false
}
$certificateState = @($certificateSaved | Where-Object { [string]$_.ITGID -notin @($CertificateMigrationResults.ITGID) -and -not ($_.Status -eq 'Review' -and [string]$_.ITGID -in $certificateSkippedIDs) }) + @($CertificateMigrationResults)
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
    $certificateOwnedSites=@()
    if ($certificateWebsitesReadable) {
        try { $certificateOwnedSites=@(Find-HuduCertificateWebsite -Websites $certificateWebsites -Plan $certificatePlan -Marker $certificateMarker) }
        catch { $certificateWebsitesReadable=$false }
    }
    $certificateAddresses=@($(if ($certificateOwnedSites.Count) { [string]$certificateOwnedSites[0].name }), $certificatePlan.Website, $certificatePlan.FallbackWebsite,
        "https://$($certificatePlan.ITGID)-$($certificatePlan.Fingerprint.Substring(0,12)).authenticationkey.invalid") | Where-Object {$_} | Select-Object -Unique
    $certificateModes=@($false)
    if (-not [string]::IsNullOrWhiteSpace($certificateMaterial.Certificate)) { $certificateModes=@($true,$false) }
    foreach ($certificateNativeSSL in $certificateModes) {
        if (-not $certificateNativeSSL) { & $certificateSavePassword $certificatePasswords[0] }
        if (-not $certificateWebsitesReadable) { continue }
        foreach ($certificateAddress in $certificateAddresses) {
            $certificateCandidateSite=$null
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

            $certificateDisabledChecksNote='<p>Uptime, DNS, WHOIS, and email checks disabled: this is a certificate/archive record, not a verified public service.</p>'
            $certificateNetworkDisabled=-not $certificateCandidateSite -or -not $certificateNativeSSL -or $certificatePlan.Internal -or $certificatePlan.Wildcard -or
                $certificateAddress -like '*.authenticationkey.invalid' -or $DisableWebsiteMonitoring -or
                ($certificateOwned -and ([string](Get-HuduCompanyProperty $certificateCandidateSite 'notes')).Contains($certificateDisabledChecksNote))
            $certificateTitle=[Net.WebUtility]::HtmlEncode($certificatePlan.Name)
            $certificateNotes="<p>ITGlue certificate $($certificatePlan.ITGID): $certificateTitle</p><p>$certificateMarker</p>"
            if ($certificateNativeSSL) { $certificateNotes += '<p>Certificate stored in the website manual SSL record.</p>' }
            elseif ($certificatePlan.CertificatePasswordID) { $certificateNotes += "<p>Certificate archive password ID: $($certificatePlan.CertificatePasswordID).</p>" }
            if ($certificatePlan.KeyID) { $certificateNotes += "<p>Private key password ID: $($certificatePlan.KeyID).</p>" }
            $certificateNotes += "<p>$([Net.WebUtility]::HtmlEncode($certificatePlan.Reason))</p>"
            if ($certificateNetworkDisabled) { $certificateNotes += $certificateDisabledChecksNote }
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
                    if (-not $certificateNativeSSL -or $DisableWebsiteMonitoring -or -not $certificateCandidateSite -or
                        ($certificateOwned -and (Get-HuduCompanyProperty $certificateCandidateSite 'manual_ssl') -notin @($true,'true'))) {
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
                Set-HuduCertificateWebsiteResult -Plan $certificatePlan -Website $certificateSite -NativeSSL $certificateNativeSSL
                break
            } catch {
                # A failed response can follow a committed write. Refresh before
                # trying another address; incomplete inventories prohibit writes.
                try {
                    $certificateWebsites=@(Get-HuduCertificateWebsites)
                    $certificateRecovered=Find-HuduCertificateWebsite -Websites $certificateWebsites -Plan $certificatePlan -Marker $certificateMarker
                    if ($certificateRecovered) {
                        if (((Get-HuduCompanyProperty $certificateRecovered 'manual_ssl') -in @($true,'true')) -eq $certificateNativeSSL) {
                            $certificateSite=$certificateRecovered
                            Set-HuduCertificateWebsiteResult -Plan $certificatePlan -Website $certificateSite -NativeSSL $certificateNativeSSL
                        } else {
                            # A partial native save may still need vault fallback,
                            # but any further update must use this same record.
                            $certificateAddresses=@([string]$certificateRecovered.name)
                        }
                        break
                    }
                } catch { $certificateWebsitesReadable=$false; break }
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
            if (-not (Confirm-HuduCertificateRelation -FromType Website -FromID $certificatePlan.HuduID -PasswordID $certificatePasswordID)) { throw 'Website relation could not be verified.' }
            $certificatePlan.($certificatePassword.Flag)=$true
            $certificatePlan.($certificatePassword.Website)=$certificatePlan.HuduID
        } catch { $certificatePlan.Reason += ' A saved password could not be linked to the website; retry the job.' }
        Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint
    }
    $certificatePlan.Status=if ($certificatePlan.ArchiveStatus -eq 'Imported' -or $certificatePlan.KeyStatus -eq 'Imported' -or $certificatePlan.SSLStatus -eq 'Imported') {'Imported'} else {'Failed'}
    Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint
}
Write-Host "Certificates: $(@($CertificateMigrationResults | Where-Object ArchiveStatus -eq Imported).Count) originals archived; $(@($CertificateMigrationResults | Where-Object SSLStatus -eq Imported).Count) native SSL records; $(@(Get-HuduCertificateManualActions -Results $CertificateMigrationResults).Count) need review. See Certificates.json." -ForegroundColor Cyan
} finally {
    if ($certificateRequestPolicyChanged) {
        $null=& $certificateRequestOption -SkipPostRetry ([bool]$certificateRequestPolicy.SkipPostRetry) `
            -SkipRetry ([bool]$certificateRequestPolicy.SkipRetry) -ErrorMode $certificateRequestPolicy.ErrorMode
    }
}
