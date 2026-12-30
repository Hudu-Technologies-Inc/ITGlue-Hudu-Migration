param([switch]$CertificatesOnly)

if ($true -eq $ImportFlexibleAssetLayouts -and -not ($ResumeFound -eq $true -and (Test-Path "$MigrationLogs\AssetLayouts.json")) -and -not (Get-Variable CertificatesOnly -ValueOnly -ErrorAction Ignore)) {
    Write-Host "Pre-flight: checking IT Glue flexible asset layout names against existing Hudu asset layouts." -ForegroundColor Green
    $previousMigrationName = $MigrationName
    $MigrationName = "Flexible Asset Layouts"
    try {
        $PreflightFlexLayoutSelect = { (Get-ITGlueFlexibleAssetTypes -page_size 1000 -page_number $i -include related_items).data }
        $PreflightFlexLayouts = Import-ITGlueItems -ItemSelect $PreflightFlexLayoutSelect
    } finally {
        $MigrationName = $previousMigrationName
    }

    $PreflightFlexibleTargetLayouts = foreach ($ITGLayout in @($PreflightFlexLayouts | Where-Object { $_ })) {
        if ([string]::IsNullOrWhiteSpace($ITGLayout.attributes.name)) { continue }
        [pscustomobject]@{
            SourceType = "Flexible Asset Layout"
            SourceName = $ITGLayout.attributes.name
            TargetName = "$($FlexibleLayoutPrefix)$($ITGLayout.attributes.name)"
            SourceId   = $ITGLayout.id
        }
    }

    $PreflightHuduLayouts = Get-HuduAssetLayouts
    $layoutCollisionCheck = Test-HuduFlexibleAssetLayoutNameCollision `
        -ITGlueFlexibleAssetLayouts $PreflightFlexLayouts `
        -HuduAssetLayouts $PreflightHuduLayouts `
        -FlexibleLayoutPrefix $FlexibleLayoutPrefix `
        -HuduBaseUrl $HuduBaseDomain `
        -Detailed

    if (-not $layoutCollisionCheck.Success) {
        $PreflightCollisionFound = $true
        Write-Host "The following IT Glue flexible asset layout target names already exist in Hudu:" -ForegroundColor Red
        Write-Host ($layoutCollisionCheck.Collisions |
            Sort-Object TargetName |
            Select-Object SourceName, TargetName, SourceId, HuduLayoutId, HuduManagementUrl |
            Format-Table -AutoSize -Wrap |
            Out-String -Width 4096)
        Write-Host "Resolve these by renaming the existing Hudu asset layout(s), changing the FA prefix, or disabling flexible asset layout import before retrying." -ForegroundColor Red
    } else {
        Write-Host "Pre-flight layout collision check passed." -ForegroundColor Green
    }
}

if ($true -eq $ImportConfigurations -and -not ($ResumeFound -eq $true -and (Test-Path "$MigrationLogs\Configurations.json")) -and -not (Get-Variable CertificatesOnly -ValueOnly -ErrorAction Ignore)) {
    Write-Host "Pre-flight: checking configuration asset layout names against existing Hudu asset layouts." -ForegroundColor Green

    $ConfigurationPrefix = $settings.ConPromptPrefix ?? $ConfigurationPrefix ?? ""
    $SplitConfigurations = [bool]($settings.SplitConfigurations ?? $false)
    $ConfigurationTypeProperty = if ([bool]($settings.SplitConfigurationsByKind ?? $true)) { 'configuration-type-kind' } else { 'configuration-type-name' }
    $ConfigurationOption = if ($SplitConfigurations) { 2 } else { 1 }

    $previousMigrationName = $MigrationName
    $MigrationName = "Configurations"
    try {
        $PreflightConfigurationsSelect = { Get-ITGlueAccessData -Response (Get-ITGlueConfigurations -page_size 1000 -page_number $i -include 'related_items,user_resource_accesses,group_resource_accesses') }
        $PreflightITGConfigurations = Import-ITGlueItems -ItemSelect $PreflightConfigurationsSelect
    } finally {
        $MigrationName = $previousMigrationName
    }

    $PreflightConfigurationTargetLayouts = if (-not $SplitConfigurations -and @($PreflightITGConfigurations).Count -gt 0) {
        [pscustomobject]@{
            SourceType = "Configurations"
            SourceName = "Configurations"
            TargetName = "$($ConfigurationPrefix)Configurations"
            SourceId   = $null
        }
    } else {
        $ITGConfigGroups = Get-ITGlueConfigurationGroups -Configurations $PreflightITGConfigurations -ConfigurationTypeProperty $ConfigurationTypeProperty

        foreach ($ConfigGroup in $ITGConfigGroups) {
            $ConfigType = $ConfigGroup.Name
            [pscustomobject]@{
                SourceType = "Configuration Type"
                SourceName = $ConfigType
                TargetName = "$($ConfigurationPrefix)$($ConfigType)"
                SourceId   = $null
            }
        }
    }

    $PreflightHuduLayouts = $PreflightHuduLayouts ?? $(Get-HuduAssetLayouts)
    $configurationCollisionCheck = Test-HuduAssetLayoutTargetNameCollision `
        -TargetLayouts $PreflightConfigurationTargetLayouts `
        -HuduAssetLayouts $PreflightHuduLayouts `
        -HuduBaseUrl $HuduBaseDomain `
        -Detailed

    if (-not $configurationCollisionCheck.Success) {
        $PreflightCollisionFound = $true
        Write-Host "The following configuration asset layout target names already exist in Hudu:" -ForegroundColor Red
        Write-Host ($configurationCollisionCheck.Collisions |
            Sort-Object TargetName |
            Select-Object SourceType, SourceName, TargetName, HuduLayoutId, HuduManagementUrl |
            Format-Table -AutoSize -Wrap |
            Out-String -Width 4096)
        Write-Host "Resolve these by renaming the existing Hudu asset layout(s), changing the configuration prefix, or disabling configuration import before retrying." -ForegroundColor Red
    } else {
        Write-Host "Pre-flight configuration layout collision check passed." -ForegroundColor Green
    }
}

$PreflightOutlierTargetLayouts = @(
    if ($true -eq $ImportLocations -and -not ($ResumeFound -eq $true -and (Test-Path "$MigrationLogs\Locations.json"))) {
        [pscustomobject]@{
            SourceType = "Locations/Places"
            SourceName = $LocImportAssetLayoutName
            TargetName = $LocImportAssetLayoutName
            SourceId   = $null
        }
    }

    if ($true -eq $ImportContacts -and -not ($ResumeFound -eq $true -and (Test-Path "$MigrationLogs\Contacts.json"))) {
        [pscustomobject]@{
            SourceType = "Contacts/People"
            SourceName = $ConImportAssetLayoutName
            TargetName = $ConImportAssetLayoutName
            SourceId   = $null
        }
    }
) | Where-Object { -not [string]::IsNullOrWhiteSpace($_.TargetName) }

if (@($PreflightOutlierTargetLayouts).Count -gt 0 -and -not $CertificatesOnly) {
    Write-Host "Pre-flight: checking location and contact asset layout names against existing Hudu asset layouts." -ForegroundColor Green

    $PreflightHuduLayouts = $PreflightHuduLayouts ?? $(Get-HuduAssetLayouts)
    $outlierCollisionCheck = Test-HuduAssetLayoutTargetNameCollision `
        -TargetLayouts $PreflightOutlierTargetLayouts `
        -HuduAssetLayouts $PreflightHuduLayouts `
        -HuduBaseUrl $HuduBaseDomain `
        -Detailed

    if (-not $outlierCollisionCheck.Success) {
        $PreflightCollisionFound = $true
        Write-Host "The following location or contact asset layout target names already exist in Hudu:" -ForegroundColor Red
        Write-Host ($outlierCollisionCheck.Collisions |
            Sort-Object TargetName |
            Select-Object SourceType, SourceName, TargetName, HuduLayoutId, HuduManagementUrl |
            Format-Table -AutoSize -Wrap |
            Out-String -Width 4096)
        Write-Host "Resolve these by renaming the existing Hudu asset layout(s), changing the location/contact layout names, or disabling the corresponding import before retrying." -ForegroundColor Red
    } else {
        Write-Host "Pre-flight location and contact layout collision check passed." -ForegroundColor Green
    }
}

$PreflightCertificateTargetLayouts = @()
$certificatePreflightMode = Get-Variable CertificatesAsAssets -ValueOnly -ErrorAction Ignore
$certificatePreflightVersion = Get-Variable CurrentVersion -ValueOnly -ErrorAction Ignore
if ((Get-Variable CertificatesOnly -ValueOnly -ErrorAction Ignore) -and (Get-Variable ImportDomains -ValueOnly -ErrorAction Ignore) -eq $true -and $certificatePreflightMode -ne $false -and
    $certificatePreflightVersion -and [version]$certificatePreflightVersion -ge [version]'2.51.0') {
    try {
        $certificateWorkPlanned=Test-HuduCertificateWorkPlanned -CsvPath (Join-Path $ITGlueExportPath 'ssl-certificates.csv') -CompanyMappings @($MatchedCompanies) -IncludeUnmappedCompanies:($ImportCompanies -eq $true)
        if ($certificateWorkPlanned) {
        $PreflightCertificateTargetLayouts = @([pscustomobject]@{SourceType='Certificates';SourceName='Certificates';TargetName='Certificates';SourceId=$null})
        if (-not (Get-Command Get-HuduCertificateLayoutUpdate -ErrorAction Ignore)) { . "$PSScriptRoot/../LayoutFields.ps1" }
        $certificateLayoutPath = Join-Path $MigrationLogs 'CertificateAssetLayout.json'
        $certificateSavedLayout = if (Test-Path -LiteralPath $certificateLayoutPath) { @(Get-Content -LiteralPath $certificateLayoutPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)[0] } else { $null }
        if ($certificateSavedLayout -and $certificateSavedLayout.Name -ne 'Certificates') { throw 'The saved Certificates layout mapping has a different name.' }
        $PreflightHuduLayouts = $PreflightHuduLayouts ?? $(Get-HuduAssetLayouts -ErrorAction Stop)
        if ($certificateSavedLayout -and @($PreflightHuduLayouts | Where-Object { [string]$_.id -eq [string]$certificateSavedLayout.ID -and $_.name.Trim() -ieq 'Certificates' }).Count -ne 1) {
            throw 'The saved Certificates layout is missing or renamed.'
        }
        $certificateExistingLayouts = @($PreflightHuduLayouts | Where-Object { $_.name.Trim() -ieq 'Certificates' })
        if ($certificateExistingLayouts.Count -gt 1) { throw 'Multiple Certificates layouts exist.' }
        foreach ($certificateExistingLayout in $certificateExistingLayouts) {
            $certificateOwned = $certificateSavedLayout -and $certificateSavedLayout.Name -eq 'Certificates' -and [string]$certificateExistingLayout.id -eq [string]$certificateSavedLayout.ID
            $null = Get-HuduCertificateLayoutUpdate -Layout $certificateExistingLayout -Owned $certificateOwned
        }
        $certificateOtherLayouts = @($PreflightHuduLayouts | Where-Object { $_.name.Trim() -ine 'Certificates' })
        $certificateCollisionCheck = Test-HuduAssetLayoutTargetNameCollision -TargetLayouts $PreflightCertificateTargetLayouts `
            -HuduAssetLayouts $certificateOtherLayouts -HuduBaseUrl $HuduBaseDomain -Detailed
        if (-not $certificateCollisionCheck.Success) {
            $PreflightCollisionFound = $true
            Write-Host 'Certificates layout collision: rename the existing layout or set CertificatesAsAssets to false.' -ForegroundColor Red
        }
        }
    } catch {
        $PreflightCollisionFound = $true
        Write-Warning "Certificate layout compatibility could not be verified: $($_.Exception.Message)"
    }
}

$plannedLayoutTargets = @($PreflightFlexibleTargetLayouts) + @($PreflightConfigurationTargetLayouts) + @($PreflightOutlierTargetLayouts) + @($PreflightCertificateTargetLayouts)
$plannedTargetCollisions = $plannedLayoutTargets |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_.TargetName) } |
    Group-Object { $_.TargetName.Trim().ToLowerInvariant() } |
    Where-Object { $_.Count -gt 1 }

if ($plannedTargetCollisions) {
    $PreflightCollisionFound = $true
    Write-Host "The following planned asset layout target names would collide during this migration:" -ForegroundColor Red
    foreach ($collision in $plannedTargetCollisions) {
        Write-Host ($collision.Group |
            Select-Object SourceType, SourceName, TargetName, SourceId |
            Format-Table -AutoSize -Wrap |
            Out-String -Width 4096)
    }
    Write-Host "Resolve these by changing the FA prefix, configuration prefix, location/contact layout names, or source layout/type names before retrying." -ForegroundColor Red
}

