#requires -Version 7.5.1
# Offline checks for configuration grouping and matching preflight layout targets.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
. "$repoRoot/Private/Initialize-MigrationSettings.ps1"
. "$repoRoot/Public/PreFlightTests.ps1"
$checks = 0
function Assert-ConfigurationSplit {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}

# Execute the real import dispatch and preflight block with API calls stubbed.
$tokens = $null; $parseErrors = $null
$initAst = [Management.Automation.Language.Parser]::ParseFile("$repoRoot/Initialize-Module.ps1", [ref]$tokens, [ref]$parseErrors)
Assert-ConfigurationSplit ($parseErrors.Count -eq 0) 'Initialization has parse errors.'
$helperImport = @($initAst.EndBlock.Statements | Where-Object { $_.Extent.Text -eq '. $PSScriptRoot\Public\Get-ITGlueConfigurationGroups.ps1' })
Assert-ConfigurationSplit ($helperImport.Count -eq 1) 'The configuration grouping helper is not loaded by initialization.'
. ([scriptblock]::Create($helperImport[0].Extent.Text.Replace('$PSScriptRoot', '$repoRoot')))
$mainAst = [Management.Automation.Language.Parser]::ParseFile("$repoRoot/ITGlue-Hudu-Migration.ps1", [ref]$tokens, [ref]$parseErrors)
Assert-ConfigurationSplit ($parseErrors.Count -eq 0) 'The main migration has parse errors.'
$start = $mainAst.Find({param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$ConfigurationPrefix'}, $true)
$dispatch = $mainAst.Find({param($node) $node -is [Management.Automation.Language.IfStatementAst] -and $node.Extent.Text.StartsWith('if ($ConfigurationOption -eq 1)')}, $true)
$importBlock = [scriptblock]::Create($mainAst.Extent.Text.Substring($start.Extent.StartOffset, $dispatch.Extent.EndOffset - $start.Extent.StartOffset))
$preflightAst = [Management.Automation.Language.Parser]::ParseFile("$repoRoot/Public/Jobs/Check-LayoutCollisions.ps1", [ref]$tokens, [ref]$parseErrors)
Assert-ConfigurationSplit ($parseErrors.Count -eq 0) 'The preflight script has parse errors.'
$preflightBlock = [scriptblock]::Create(($preflightAst.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('if ($true -eq $ImportConfigurations') }).Extent.Text)

$configurations = @(
    @{id='1';attributes=@{'configuration-type-name'='Hyper-V Host';'configuration-type-kind'='Server'}}
    @{id='2';attributes=@{'configuration-type-name'='File Server';'configuration-type-kind'='Server'}}
    @{id='3';attributes=@{'configuration-type-name'='Desktop';'configuration-type-kind'='Workstation'}}
    @{id='4';attributes=@{'configuration-type-name'='Hyper-V Host';'configuration-type-kind'='Server'}}
) | ConvertTo-Json -Depth 5 | ConvertFrom-Json
$blankKinds = @(
    @{id='5';attributes=@{'configuration-type-name'='Null Kind';'configuration-type-kind'=$null}}
    @{id='6';attributes=@{'configuration-type-name'='Empty Kind';'configuration-type-kind'=''}}
    @{id='7';attributes=@{'configuration-type-name'='Whitespace Kind';'configuration-type-kind'=" `t "}}
    @{id='8';attributes=@{'configuration-type-name'='Missing Kind'}}
    @{id='9';attributes=@{'configuration-type-name'='Named Uncategorized';'configuration-type-kind'='Uncategorized'}}
) | ConvertTo-Json -Depth 5 | ConvertFrom-Json
$blankNames = @(
    @{id='5';attributes=@{'configuration-type-kind'='Server';'configuration-type-name'=$null}}
    @{id='6';attributes=@{'configuration-type-kind'='Server';'configuration-type-name'=''}}
    @{id='7';attributes=@{'configuration-type-kind'='Server';'configuration-type-name'=" `t "}}
    @{id='8';attributes=@{'configuration-type-kind'='Server'}}
) | ConvertTo-Json -Depth 5 | ConvertFrom-Json

foreach ($case in @(
    @{Settings=@{SplitConfigurations=$true};Expected=@{'ITG-Server'='1,2,4';'ITG-Workstation'='3'}}
    @{Settings=@{SplitConfigurations=$true;SplitConfigurationsByKind=$null};Expected=@{'ITG-Server'='1,2,4';'ITG-Workstation'='3'}}
    @{Settings=@{SplitConfigurations=$true;SplitConfigurationsByKind=$true};Expected=@{'ITG-Server'='1,2,4';'ITG-Workstation'='3'}}
    @{Settings=@{SplitConfigurations=$true;SplitConfigurationsByKind=$false};Expected=@{'ITG-Hyper-V Host'='1,4';'ITG-File Server'='2';'ITG-Desktop'='3'}}
    @{Settings=@{SplitConfigurations=$false};Expected=@{'ITG-Configurations'='1,2,3,4'}}
    @{Settings=@{SplitConfigurations=$false;SplitConfigurationsByKind=$false};Expected=@{'ITG-Configurations'='1,2,3,4'}}
    @{Settings=@{SplitConfigurations=$true};Configurations=@($configurations)+@($blankKinds);Expected=@{'ITG-Server'='1,2,4';'ITG-Workstation'='3';'ITG-Uncategorized'='5,6,7,8,9'}}
    @{Settings=@{SplitConfigurations=$true};Configurations=$blankKinds;Prefix='';Expected=@{'Uncategorized'='5,6,7,8,9'}}
    @{Settings=@{SplitConfigurations=$true;SplitConfigurationsByKind=$false};Configurations=$blankNames;Expected=@{'ITG-Uncategorized'='5,6,7,8'}}
    @{Settings=@{SplitConfigurations=$false};Configurations=$blankKinds;Expected=@{'ITG-Configurations'='5,6,7,8,9'}}
    @{Settings=@{SplitConfigurations=$true};Configurations=@();Expected=@{}}
)) {
    & {
        $settings = Initialize-MigrationSettings -Settings $case.Settings
        $settings.ConPromptPrefix = if ($case.ContainsKey('Prefix')) { $case.Prefix } else { 'ITG-' }
        $ITGConfigurations = if ($case.ContainsKey('Configurations')) { @($case.Configurations) } else { $configurations }
        $ConfigurationPrefix = ''
        $ConfigImportAssetLayoutName = "$($settings.ConPromptPrefix)Configurations"
        $ConfigMigrationName = 'Configurations'
        $ConfigImportEnabled = $true
        $ConfigAssetFieldsMap = {}; $ConfigAssetLayoutFields = @()
        $ConfigImportIcon = 'desktop'; $ConfigHuduItemFilter = {}; $ConfigItemSelect = {}
        $imports = [Collections.Generic.List[object]]::new()
        function Import-Items {
            param($AssetFieldsMap, $AssetLayoutFields, $ImportIcon, $ImportEnabled, $HuduItemFilter, $ImportAssetLayoutName, $ItemSelect, $MigrationName, $ITGImports)
            $imports.Add(@{Name=$ImportAssetLayoutName;Ids=(@($ITGImports.id) -join ',')})
            return $ITGImports
        }
        function Find-FontAwesomeIcon { param($search) return 'desktop' }
        $null = . $importBlock
        Assert-ConfigurationSplit ($imports.Count -eq $case.Expected.Count) 'Incorrect number of configuration layouts.'
        foreach ($import in $imports) {
            Assert-ConfigurationSplit ($case.Expected.ContainsKey($import.Name) -and $case.Expected[$import.Name] -ceq $import.Ids) "Incorrect grouping for $($import.Name)."
        }
        $expectedIds = @($ITGConfigurations | ForEach-Object { $_.id } | Sort-Object) -join ','
        $matchedIds = @($MatchedConfigurations | ForEach-Object { $_.id } | Sort-Object) -join ','
        Assert-ConfigurationSplit ($matchedIds -ceq $expectedIds) 'Grouping lost or duplicated configurations.'

        $ImportConfigurations = $true; $ResumeFound = $false
        $MigrationName = 'Configurations'; $HuduBaseDomain = 'https://offline.huducloud.com'
        $PreflightHuduLayouts = @(); $PreflightCollisionFound = $false
        function Import-ITGlueItems { param($ItemSelect) return $ITGConfigurations }
        function Get-HuduAssetLayouts { return @() }
        . $preflightBlock
        $targets = @($PreflightConfigurationTargetLayouts | ForEach-Object { $_.TargetName } | Sort-Object) -join ','
        Assert-ConfigurationSplit ($targets -ceq (@($case.Expected.Keys | Sort-Object) -join ',')) 'Preflight targets disagree with the imported layout names.'
        Assert-ConfigurationSplit $configurationCollisionCheck.Success 'Empty Hudu layouts produced a collision.'

        if (@($case.Expected.Keys | Where-Object { $_ -like '*Uncategorized' }).Count -gt 0) {
            $fallbackTarget = "$($settings.ConPromptPrefix)Uncategorized"
            $PreflightHuduLayouts = @([pscustomobject]@{id=100;name=$fallbackTarget})
            . $preflightBlock 6>$null 3>$null
            Assert-ConfigurationSplit ($PreflightCollisionFound -and -not $configurationCollisionCheck.Success) 'Preflight missed an existing fallback layout.'
            Assert-ConfigurationSplit ($configurationCollisionCheck.Collisions.Count -eq 1 -and $configurationCollisionCheck.Collisions[0].TargetName -ceq $fallbackTarget) 'The fallback layout collision was not reported exactly once.'
        }
    }
}

# Normalization must also handle settings loaded as objects, preserving false.
foreach ($value in @($null, $true, $false)) {
    $settings = Initialize-MigrationSettings -Settings ([pscustomobject]@{SplitConfigurationsByKind=$value})
    Assert-ConfigurationSplit ($settings.SplitConfigurationsByKind -eq ($value ?? $true)) 'Object settings lost the default or explicit false.'
}
$settings = Initialize-MigrationSettings -Settings ([pscustomobject]@{})
Assert-ConfigurationSplit ($settings.SplitConfigurationsByKind -eq $true) 'Object settings without the option did not default to kind.'

Write-Output "Passed $checks configuration splitting checks (offline; kind, name, single layout, and preflight)."
