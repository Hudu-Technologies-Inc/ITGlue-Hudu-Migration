if (-not (Get-Command Get-HuduCompanyProperty -ErrorAction Ignore)) { . "$PSScriptRoot/CompanyMatching.ps1" }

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

function Get-HuduCertificateWebsiteKey {
    param([string]$Value)
    $address = ConvertTo-HuduCertificateAddress $Value
    if ($address) { return $address.Url }
    return ''
}

function Get-ITGlueCertificatePlan {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Row)
    # This result is safe to serialize: no certificate, CSR, key, or source notes.
    $plan = [pscustomobject]@{
        ITGID=[string](Get-HuduCompanyProperty $Row 'id'); Name=[string](Get-HuduCompanyProperty $Row 'name')
        Organization=[string](Get-HuduCompanyProperty $Row 'organization'); CompanyID=0
        Status='Review'; Reason=''; Website=''; TrackingMode='website'; DisableNetworkChecks=$true; Internal=$false; Wildcard=$false
        Fingerprint=''; NotAfter=''; Algorithm=''; HuduID=0; KeyID=0; KeyLinked=$false
        HasPrivateKey=(-not [string]::IsNullOrWhiteSpace((Get-HuduCompanyProperty $Row 'private_key')))
        KeyStatus='None'; HasCSR=(-not [string]::IsNullOrWhiteSpace((Get-HuduCompanyProperty $Row 'certificate_signing_request')))
    }
    if ($plan.HasPrivateKey) { $plan.KeyStatus = 'Pending' }
    $certificate = $null
    try {
        $pem = [string](Get-HuduCompanyProperty $Row 'certificate')
        if ($pem -match '-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----') {
            $plan.Reason = 'Certificate field contains a private key; separate it before importing.'; return $plan
        }
        try { $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($pem) }
        catch { $plan.Reason = 'Certificate PEM could not be parsed by this PowerShell/.NET runtime; check its encoding and algorithm.'; return $plan }
        $plan.Fingerprint = $certificate.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256)
        $plan.NotAfter = $certificate.NotAfter.ToUniversalTime().ToString('o')
        $plan.Algorithm = $certificate.PublicKey.Oid.Value
        $dnsNames = @(); $ipNames = @(); $hasEKU = $false
        foreach ($extension in $certificate.Extensions) {
            switch ($extension.Oid.Value) {
                '2.5.29.19' {
                    $constraints = [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($extension, $extension.Critical)
                    if ($constraints.CertificateAuthority) { $plan.Reason = 'CA certificate; website SSL tracking requires an end-entity server certificate.'; return $plan }
                }
                '2.5.29.37' {
                    $hasEKU = $true
                    $eku = [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($extension, $extension.Critical)
                    if (@($eku.EnhancedKeyUsages.Value | Where-Object { $_ -in @('1.3.6.1.5.5.7.3.1', '2.5.29.37.0') }).Count -eq 0) {
                        $plan.Reason = 'Certificate purpose excludes TLS server authentication (for example client, code signing, or S/MIME).'; return $plan
                    }
                }
                '2.5.29.17' {
                    $san = [Security.Cryptography.X509Certificates.X509SubjectAlternativeNameExtension]::new($extension.RawData, $extension.Critical)
                    $dnsNames = @($san.EnumerateDnsNames())
                    $ipNames = @($san.EnumerateIPAddresses() | ForEach-Object ToString)
                }
            }
        }
        $sourceHost = [string](Get-HuduCompanyProperty $Row 'host')
        $address = $null
        if (-not [string]::IsNullOrWhiteSpace($sourceHost)) {
            $address = ConvertTo-HuduCertificateAddress $sourceHost
            if (-not $address -or -not $certificate.MatchesHostname($address.Host, $true, $true)) {
                $plan.Reason = 'Exported host is invalid or is not covered by the certificate; choose a covered host manually.'; return $plan
            }
        } else {
            # A SAN list alone cannot tell us which service the user intended.
            $commonName = $certificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
            $candidate = ConvertTo-HuduCertificateAddress $commonName
            if ($candidate -and $certificate.MatchesHostname($candidate.Host, $true, $true)) { $address = $candidate }
            if (-not $address) {
                $names = @(@($dnsNames) + @($ipNames) | Sort-Object -Unique)
                if ($names.Count -eq 1) { $address = ConvertTo-HuduCertificateAddress $names[0] }
            }
            if (-not $address) { $plan.Reason = 'No unambiguous covered hostname or IP address; populate the export host column.'; return $plan }
        }
        $plan.Website = $address.Url
        $plan.Internal = $address.Internal
        $plan.Wildcard = $address.Wildcard
        # No DNS/network probes: a public-looking FQDN can still be private.
        # Imported certificates default to SSL-only tracking. Existing site
        # monitoring is preserved when attaching a certificate.
        $plan.DisableNetworkChecks = $true
        $plan.Status = 'Ready'
        $plan.Reason = 'Manual SSL certificate; new records have network checks disabled.'
        if ($address.Internal) { $plan.Reason += ' Internal/reserved hostname or IP address.' }
        if ($address.Wildcard) { $plan.Reason += ' Wildcard represented by the covered placeholder wildcard hostname.' }
        if (-not $hasEKU) { $plan.Reason += ' No EKU restriction; accepted as a server certificate.' }
        if ($certificate.NotAfter -lt (Get-Date)) { $plan.Reason += ' Certificate is expired; retained for expiration tracking.' }
        if ($certificate.NotBefore -gt (Get-Date)) { $plan.Reason += ' Certificate is not yet valid; retained for expiration tracking.' }
        if ($plan.HasCSR) { $plan.Reason += ' CSR is not imported; retain the source export.' }
        return $plan
    } catch {
        # API/crypto exceptions can include request data. Only emit fixed text.
        $plan.Status = 'Review'; $plan.Reason = 'Certificate metadata could not be interpreted; manual review is required.'
        return $plan
    } finally { if ($null -ne $certificate) { $certificate.Dispose() } }
}

function Resolve-ITGlueCertificateCompany {
    param($Row, [object[]]$CompanyMappings, [object[]]$SourceOrganizations)
    $name = Get-HuduCompanyNameKey ([string](Get-HuduCompanyProperty $Row 'organization'))
    if (-not $name) { return $null }
    # CSV identifies organizations by name. Check the full organizations export,
    # including companies outside scope, before trusting that name.
    $sourceMatches = @($SourceOrganizations | Where-Object {
        (Get-HuduCompanyNameKey ([string](Get-HuduCompanyProperty $_ 'name'))) -eq $name
    })
    if ($sourceMatches.Count -ne 1) { return $null }
    $sourceID = [string](Get-HuduCompanyProperty $sourceMatches[0] 'id')
    $matches = @($CompanyMappings | Where-Object {
        [string](Get-HuduCompanyProperty $_ 'ITGID') -eq $sourceID -and
        [string](Get-HuduCompanyProperty $_ 'HuduID') -match '^[1-9]\d*$'
    })
    if ($matches.Count -eq 1) { return $matches[0] }
    return $null
}

function Save-HuduCertificateResults {
    param([object[]]$Results, [string]$Path)
    # Replace a complete checkpoint, rather than leaving truncated JSON on crash.
    $temporaryPath = "$Path.tmp"
    ConvertTo-Json -InputObject @($Results) -Depth 10 | Set-Content -LiteralPath $temporaryPath -Encoding utf8 -ErrorAction Stop
    Move-Item -LiteralPath $temporaryPath -Destination $Path -Force -ErrorAction Stop
}

function Get-HuduCertificateManualActions {
    param([object[]]$Results)
    foreach ($result in $Results) {
        $needsReview = $result.Status -in @('Review', 'Failed') -or $result.KeyStatus -eq 'Failed' -or
            ($result.KeyStatus -eq 'Imported' -and -not (Get-HuduCompanyProperty $result 'KeyLinked')) -or
            (Get-HuduCompanyProperty $result 'HasCSR')
        if (-not $needsReview) { continue }
        [pscustomobject]@{
            ManualActionKey="CertificateImport:$($result.ITGID)"; Document_Name=$result.Name
            Company_Name=$result.Organization; Type='SSL Certificate'; HuduID=$result.HuduID
            Field_Name='Certificate / private key'; Notes=$result.Reason
            Action='Review Certificates.json and the original export; correct or exclude this record and rerun Sync-Certificates.ps1.'
            Data="IT Glue certificate ID: $($result.ITGID); Hudu private key password ID: $($result.KeyID)"
        }
    }
}
