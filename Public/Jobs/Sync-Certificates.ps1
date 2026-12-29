[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CsvPath,
    [Parameter(Mandatory)][string]$MigrationLogsPath,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$CompanyMappings,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$SourceOrganizations,
    [version]$HuduVersion,
    [bool]$ImportDomains = $true,
    [bool]$DisableWebsiteMonitoring = $false,
    [switch]$PlanOnly
)

. "$PSScriptRoot/../Certificates.ps1"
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
if ($certificateRows.Count -and @('id','organization','name','host','certificate','private_key' | Where-Object {
    $_ -notin $certificateRows[0].PSObject.Properties.Name
}).Count) { throw 'ssl-certificates.csv is missing required columns (id, organization, name, host, certificate, private_key).' }

$certificateWork = @()
foreach ($certificateRow in $certificateRows) {
    $certificateCompany = Resolve-ITGlueCertificateCompany -Row $certificateRow -CompanyMappings $CompanyMappings -SourceOrganizations $SourceOrganizations
    if (-not $certificateCompany) {
        # Ignore known out-of-scope companies, but report ambiguous or unknown
        # organizations without parsing their certificate/key material.
        $certificateOrgKey = Get-HuduCompanyNameKey $certificateRow.organization
        $certificateOrgMatches = @($SourceOrganizations | Where-Object { (Get-HuduCompanyNameKey $_.name) -eq $certificateOrgKey })
        if ($certificateOrgMatches.Count -eq 1 -and [string]$certificateOrgMatches[0].id -notin @($CompanyMappings | ForEach-Object { [string]$_.ITGID })) { continue }
        $CertificateMigrationResults += [pscustomobject]@{ITGID=$certificateRow.id;Name=$certificateRow.name;Organization=$certificateRow.organization;CompanyID=0;Status='Review';Reason='Organization name is unknown, ambiguous, or has no unique destination company mapping.';HuduID=0;KeyID=0;KeyStatus='Pending'}
        continue
    }
    $certificatePlan = Get-ITGlueCertificatePlan -Row $certificateRow
    $certificatePlan.CompanyID = [int]$certificateCompany.HuduID
    if ($certificatePlan.ITGID -notmatch '^[1-9]\d*$' -or @($certificateRows | Where-Object id -eq $certificatePlan.ITGID).Count -ne 1) {
        $certificatePlan.Status = 'Review'; $certificatePlan.Reason = 'Certificate ID is missing, invalid, or duplicated in the export.'
    }
    $CertificateMigrationResults += $certificatePlan
    if ($certificatePlan.Status -eq 'Ready') { $certificateWork += @{Row=$certificateRow; Plan=$certificatePlan} }
}
# One Hudu website holds one manual certificate. Never pick an arbitrary
# certificate (possibly an older/expired one) from a colliding source group.
foreach ($certificateGroup in @($certificateWork | Group-Object { "$($_.Plan.CompanyID)|$($_.Plan.Website)" } | Where-Object Count -gt 1)) {
    foreach ($certificateItem in $certificateGroup.Group) {
        $certificateItem.Plan.Status = 'Review'
        $certificateItem.Plan.Reason = 'Multiple source certificates share this company and URL; choose which certificate to import and exclude the other rows.'
    }
}
$certificateWork = @($certificateWork | Where-Object { $_.Plan.Status -eq 'Ready' })
if ($PlanOnly) {
    Save-HuduCertificateResults -Results $CertificateMigrationResults -Path $certificateReport
    Write-Host "Certificate plan: $($certificateWork.Count) ready; $(@($CertificateMigrationResults | Where-Object Status -eq Review).Count) need review. No Hudu requests made."
    return
}

# Confirm the loaded HuduAPI supports the new fields, not only the server.
foreach ($commandName in @('New-HuduWebsite', 'Set-HuduWebsite')) {
    $certificateCommand = Get-Command $commandName -ErrorAction Stop
    foreach ($parameter in @('ManualSSL','SSLCertificate','DisableUptime')) {
        if (-not $certificateCommand.Parameters.ContainsKey($parameter)) { throw 'Loaded HuduAPI lacks manual SSL support. Update HuduAPI before importing certificates.' }
    }
}
if (-not (Get-Command New-HuduWebsite).Parameters.ContainsKey('TrackingMode')) { throw 'Loaded HuduAPI lacks TrackingMode support.' }
$certificateReadErrors = @()
$certificateWebsites = @(Get-HuduWebsites -ErrorAction Stop -ErrorVariable certificateReadErrors | ForEach-Object {
    (Get-HuduCompanyProperty $_ 'websites') ?? (Get-HuduCompanyProperty $_ 'website') ?? $_
})
if ($certificateReadErrors.Count) { throw 'Could not read the complete Hudu website collection; certificate import stopped before writes.' }
# Retain checkpoints for other scopes. Current rows replace only their own entry.
$certificateState = @($certificateSaved | Where-Object { [string]$_.ITGID -notin @($CertificateMigrationResults.ITGID) }) + @($CertificateMigrationResults)
Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint

foreach ($certificateItem in $certificateWork) {
    $certificateRow = $certificateItem.Row; $certificatePlan = $certificateItem.Plan
    $certificateStage = 'Website'
    $certificateMarker = "[ITGlue SSL $($certificatePlan.ITGID); SHA256 $($certificatePlan.Fingerprint)]"
    try {
        $certificateSites = @($certificateWebsites | Where-Object {
            [string](Get-HuduCompanyProperty $_ 'company_id') -eq [string]$certificatePlan.CompanyID -and
            (Get-HuduCertificateWebsiteKey ([string](Get-HuduCompanyProperty $_ 'name'))) -eq $certificatePlan.Website
        })
        if ($certificateSites.Count -gt 1) { $certificatePlan.Status='Review'; $certificatePlan.Reason='Several destination websites match; no certificate was changed.'; continue }
        $certificateSite = if ($certificateSites.Count) { $certificateSites[0] } else { $null }
        if ($certificateSite) {
            if ((Get-HuduCompanyProperty $certificateSite 'archived') -in @($true, 'true') -or
                (Get-HuduCompanyProperty $certificateSite 'tracking_mode') -eq 'domain') {
                $certificatePlan.Status='Review'; $certificatePlan.Reason='Matching destination is archived or tracks a domain; manual SSL requires an active website.'; continue
            }
            $certificateNotes = [string](Get-HuduCompanyProperty $certificateSite 'notes')
            if (-not $certificateNotes.Contains($certificateMarker)) {
                if ((Get-HuduCompanyProperty $certificateSite 'manual_ssl') -in @($true, 'true') -or $certificateNotes -match '\[ITGlue SSL \d+; SHA256 ') {
                    $certificatePlan.Status='Review'; $certificatePlan.Reason='Website already has a manual/imported certificate; it was preserved. Review multiple certificates for this URL.'; continue
                }
                $certificateMonitoring = @{}
                if ($certificatePlan.Internal -or $certificatePlan.Wildcard -or $DisableWebsiteMonitoring) {
                    $certificateMonitoring = @{DisableUptime=$true;DisableDNS='true';DisableWhois='true';EnableDMARC='false';EnableDKIM='false';EnableSPF='false'}
                }
                if ($DisableWebsiteMonitoring) { $certificateMonitoring['Paused'] = 'true' }
                $certificateWriteErrors = @()
                $certificateUpdated = Set-HuduWebsite -Id $certificateSite.id -ManualSSL $true -SSLCertificate $certificateRow.certificate `
                    -DisableSSL $DisableWebsiteMonitoring.ToString().ToLowerInvariant() -Notes "$certificateNotes`n$certificateMarker" `
                    @certificateMonitoring `
                    -ErrorAction Stop -ErrorVariable certificateWriteErrors
                $certificateUpdated = (Get-HuduCompanyProperty $certificateUpdated 'website') ?? $certificateUpdated
                if ($certificateWriteErrors.Count -or -not (Get-HuduCompanyProperty $certificateUpdated 'id')) { throw 'No website returned.' }
                $certificateWebsites = @($certificateWebsites | Where-Object id -ne $certificateSite.id) + @($certificateUpdated)
                $certificateSite = $certificateUpdated
            }
        } else {
            $certificateWriteErrors = @()
            $certificateSite = New-HuduWebsite -CompanyId $certificatePlan.CompanyID -Name $certificatePlan.Website -TrackingMode website `
                -ManualSSL $true -SSLCertificate $certificateRow.certificate -DisableUptime $true -DisableDNS 'true' -DisableWhois 'true' `
                -EnableDMARC 'false' -EnableDKIM 'false' -EnableSPF 'false' -Paused $DisableWebsiteMonitoring.ToString().ToLowerInvariant() `
                -DisableSSL $DisableWebsiteMonitoring.ToString().ToLowerInvariant() -Notes $certificateMarker `
                -ErrorAction Stop -ErrorVariable certificateWriteErrors
            $certificateSite = (Get-HuduCompanyProperty $certificateSite 'website') ?? $certificateSite
            if ($certificateWriteErrors.Count -or -not (Get-HuduCompanyProperty $certificateSite 'id')) { throw 'No website returned.' }
            $certificateWebsites += $certificateSite
        }
        $certificatePlan.HuduID = [int]$certificateSite.id
        $certificatePlan.Status = 'Imported'
        Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint

        if ($certificatePlan.HasPrivateKey) {
            $certificateStage = 'PrivateKey'
            # Preserve the complete key verbatim, including encrypted PEM. This
            # validates its container only; it does not prove a key/cert match.
            if ($certificateRow.private_key -notmatch '(?s)\A\s*-----BEGIN ((?:[A-Z0-9]+ )*PRIVATE KEY)-----.*?-----END \1-----\s*\z') {
                throw 'Private key field is not a supported PEM container.'
            }
            $certificateKeyName = "ITGlue SSL $($certificatePlan.ITGID) - $($certificatePlan.Name) - private key"
            $certificateReadErrors = @()
            $certificateKeys = @(Get-HuduPasswords -CompanyId $certificatePlan.CompanyID -Name $certificateKeyName -ErrorAction Stop -ErrorVariable certificateReadErrors | ForEach-Object {
                (Get-HuduCompanyProperty $_ 'asset_passwords') ?? (Get-HuduCompanyProperty $_ 'asset_password') ?? $_
            } | Where-Object { (Get-HuduCompanyProperty $_ 'name') -ceq $certificateKeyName -and [string](Get-HuduCompanyProperty $_ 'company_id') -eq [string]$certificatePlan.CompanyID })
            if ($certificateReadErrors.Count) { throw 'Password lookup failed.' }
            if ($certificateKeys.Count -gt 1 -or ($certificateKeys.Count -eq 1 -and -not ([string](Get-HuduCompanyProperty $certificateKeys[0] 'description')).Contains($certificateMarker))) {
                throw 'Conflicting destination password.'
            }
            $certificateKey = if ($certificateKeys.Count) { $certificateKeys[0] } else { $null }
            if (-not $certificateKey) {
                $certificateWriteErrors = @()
                $certificateKey = New-HuduPassword -CompanyId $certificatePlan.CompanyID -Name $certificateKeyName -Password $certificateRow.private_key `
                    -Description "Private key for imported certificate. $certificateMarker" -InPortal $false `
                    -ErrorAction Stop -ErrorVariable certificateWriteErrors
                $certificateKey = (Get-HuduCompanyProperty $certificateKey 'asset_password') ?? $certificateKey
                if ($certificateWriteErrors.Count -or -not (Get-HuduCompanyProperty $certificateKey 'id')) { throw 'No password returned.' }
            }
            $certificatePlan.KeyID = [int]$certificateKey.id
            $certificatePlan.KeyStatus = 'Imported'
            $certificatePrevious = @($certificateSaved | Where-Object {
                $_.ITGID -eq $certificatePlan.ITGID -and $_.CompanyID -eq $certificatePlan.CompanyID -and $_.HuduID -eq $certificatePlan.HuduID -and $_.KeyID -eq $certificatePlan.KeyID
            })
            $certificatePlan.KeyLinked = @($certificatePrevious | Where-Object KeyLinked -eq $true).Count -gt 0
            Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint
            if (-not $certificatePlan.KeyLinked) {
                $certificateStage = 'Relation'
                $certificateWriteErrors = @()
                $certificateRelation = New-HuduRelation -FromableType Website -FromableID $certificatePlan.HuduID -ToableType AssetPassword -ToableID $certificatePlan.KeyID `
                    -Description 'Imported IT Glue certificate private key' -ErrorAction Stop -ErrorVariable certificateWriteErrors
                if ($certificateWriteErrors.Count -or -not $certificateRelation) { throw 'No relation returned.' }
                $certificatePlan.KeyLinked = $true
            }
        }
    } catch {
        if ($certificateStage -eq 'Website') { $certificatePlan.Status='Failed'; $certificatePlan.Reason='Hudu could not import this certificate. Review server support, URL conflicts, or API access; retry this job after correction.' }
        elseif ($certificateStage -eq 'PrivateKey') { $certificatePlan.KeyStatus='Failed'; $certificatePlan.Reason += ' Private key could not be saved or conflicts with an existing password; retry after review.' }
        else { $certificatePlan.Reason += ' Private key was saved but its website relation failed; retry this job.' }
        Write-Warning "Certificate $($certificatePlan.ITGID): $($certificatePlan.Reason)"
    } finally {
        Save-HuduCertificateResults -Results $certificateState -Path $certificateCheckpoint
    }
}
Write-Host "Certificates: $(@($CertificateMigrationResults | Where-Object Status -eq Imported).Count) imported; $(@(Get-HuduCertificateManualActions -Results $CertificateMigrationResults).Count) need review. See Certificates.json." -ForegroundColor Cyan
