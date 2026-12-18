function Get-ITGluePasswordProperty {
    param([AllowNull()]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $Object[$Name] }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Merge-ITGluePasswordExportValues {
    param([Parameter(Mandatory)]$Password, [AllowNull()]$ExportRow)

    # Keep API credentials when supplied; a blank CSV cell must never erase a seed.
    $copy = @{}
    $attributes = @{}
    foreach ($pair in @(@{Source=$Password; Target=$copy}, @{Source=(Get-ITGluePasswordProperty $Password 'attributes'); Target=$attributes})) {
        if ($pair.Source -is [System.Collections.IDictionary]) {
            foreach ($key in $pair.Source.Keys) { $pair.Target[$key] = $pair.Source[$key] }
        } elseif ($null -ne $pair.Source) {
            foreach ($property in $pair.Source.PSObject.Properties) { $pair.Target[$property.Name] = $property.Value }
        }
    }
    foreach ($name in 'password', 'otp_secret') {
        $fallback = Get-ITGluePasswordProperty $ExportRow $name
        if ([string]::IsNullOrEmpty([string]$attributes[$name]) -and -not [string]::IsNullOrEmpty([string]$fallback)) {
            $attributes[$name] = $fallback
        }
    }
    # A detail response can reveal OTP that was missing/false in the earlier
    # index response. Preserve that evidence along with the cached seed.
    $fallbackOtpEnabled = Get-ITGluePasswordProperty $ExportRow 'otp-enabled'
    if ([string]$fallbackOtpEnabled -in @('True', '1')) { $attributes['otp-enabled'] = $true }
    $copy['attributes'] = [pscustomobject]$attributes
    [pscustomobject]$copy
}

function Test-ITGluePasswordHasOtp {
    param([AllowNull()]$Password)
    $attributes = Get-ITGluePasswordProperty $Password 'attributes'
    $enabled = Get-ITGluePasswordProperty $attributes 'otp-enabled'
    $secret = Get-ITGluePasswordProperty $attributes 'otp_secret'
    return ([string]$enabled -in @('True', '1') -or -not [string]::IsNullOrWhiteSpace([string]$secret))
}

function Resolve-ITGlueFlexibleAssetPasswordParent {
    param([Parameter(Mandatory)]$Password, [object[]]$MatchedAssets = @())
    $attributes = Get-ITGluePasswordProperty (Get-ITGluePasswordProperty $Password 'ITGObject') 'attributes'
    $parentUrl = [string](Get-ITGluePasswordProperty $attributes 'parent-url')
    $orgId = [string](Get-ITGluePasswordProperty $attributes 'organization-id')
    # A flexible-asset-traits resource-id is a trait ID, never a parent asset ID.
    if ($parentUrl -notmatch '/records/(\d+)(?:[/?#]|$)') { return $null }
    $parentId = $Matches[1]
    $MatchedAssets | Where-Object {
        [string]$_.ITGID -eq $parentId -and $_.HuduID -and
        [string](Get-ITGluePasswordProperty (Get-ITGluePasswordProperty $_.ITGObject 'attributes') 'organization-id') -eq $orgId
    } | Select-Object -First 1
}

function Get-ITGlueStandaloneEmbeddedPasswordIds {
    param([object[]]$Passwords = @(), [object[]]$FieldPasswords = @())
    $ids = @{}
    foreach ($fieldPassword in $FieldPasswords) {
        if ((Get-ITGluePasswordProperty $fieldPassword 'Destination') -eq 'Standalone password') {
            $ids[[string]$fieldPassword.ITGID] = $true
        }
    }
    $groups = @{}
    foreach ($password in $Passwords) {
        $attributes = $password.ITGObject.attributes
        if ((Get-ITGluePasswordProperty $attributes 'resource-type') -ne 'flexible-asset-traits') { continue }
        $traitId = [string](Get-ITGluePasswordProperty $attributes 'resource-id')
        $orgId = [string](Get-ITGluePasswordProperty $attributes 'organization-id')
        $key = if ($traitId) { "$orgId|$traitId" } else { "$orgId|password/$($password.ITGID)" }
        if (-not $groups.ContainsKey($key)) { $groups[$key] = [System.Collections.Generic.List[object]]::new() }
        $groups[$key].Add($password)
    }
    foreach ($group in $groups.Values) {
        if (@($group | Where-Object { $ids.ContainsKey([string]$_.ITGID) -or (Test-ITGluePasswordHasOtp $_.ITGObject) }).Count -gt 0) {
            foreach ($password in $group) { $ids[[string]$password.ITGID] = $true }
        }
    }
    return $ids
}

function Get-ITGlueEmbeddedPasswordFieldPlan {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)]$Asset,
        [string]$FieldName,
        [hashtable]$PasswordExportMap = @{},
        [hashtable]$RequestGate,
        [hashtable]$PasswordMetadataMap = @{},
        [switch]$ForceStandalone
    )

    $ids = @(@($Value) + @(Get-ITGluePasswordProperty $Value 'values') | ForEach-Object {
        $candidate = $_
        if ($null -ne $candidate) {
            if ($candidate -is [string] -or $candidate.GetType().IsValueType) {
                if (-not [string]::IsNullOrWhiteSpace([string]$candidate)) { [string]$candidate }
            } else {
                foreach ($name in 'id', 'resource-id', 'resource_id') {
                    $id = Get-ITGluePasswordProperty $candidate $name
                    if (-not [string]::IsNullOrWhiteSpace([string]$id)) { [string]$id; break }
                }
            }
        }
    } | Select-Object -Unique)

    $messages = [System.Collections.Generic.List[string]]::new()
    $metadataUnavailable = $false
    $passwords = @(foreach ($id in $ids) {
        $password = $null
        try {
            $password = $PasswordMetadataMap[[string]$id]
            # List metadata is enough for layout eligibility. Fetch a detail
            # response when the index did not expose an OTP flag or a seed.
            if ($password -and $null -eq (Get-ITGluePasswordProperty $password.attributes 'otp-enabled') -and -not (Test-ITGluePasswordHasOtp $password)) {
                $password = $null
            }
            if (-not $password) {
                $request = @{Id=$id; Include='related_items'}
                if ($RequestGate) { $request.RequestGate = $RequestGate }
                $password = (Get-ITGluePasswordsWithRetry @request).data
            }
            if (-not $password) { throw 'IT Glue returned no password metadata.' }
        } catch {
            $metadataUnavailable = $true
            $messages.Add("Warning: Could not fetch IT Glue metadata for embedded password $id in '$($Asset.Name)'; using CSV values and standalone passwords for this field.")
            $password = [pscustomobject]@{
                id = $id
                attributes = [pscustomobject]@{
                    name = "$($Asset.Name) $FieldName"
                    'resource-url' = $Asset.ITGObject.attributes.'resource-url'
                    'parent-url' = $Asset.ITGObject.attributes.'resource-url'
                    'organization-id' = Get-ITGluePasswordProperty $Asset.ITGObject.attributes 'organization-id'
                    'resource-type' = 'flexible-asset-traits'
                }
            }
        }
        Merge-ITGluePasswordExportValues -Password $password -ExportRow $PasswordExportMap[[string]$id]
    })
    $hasOtp = @($passwords | Where-Object { Test-ITGluePasswordHasOtp $_ }).Count -gt 0
    if ($hasOtp) {
        $messages.Add("Password field '$FieldName' in '$($Asset.Name)' contains TOTP; all $($passwords.Count) password(s) will be created as standalone passwords attached to the asset.")
    }
    [pscustomobject]@{
        Passwords = $passwords
        UseStandalonePasswords = ($ForceStandalone -or $hasOtp -or $metadataUnavailable)
        HasOtp = $hasOtp
        MetadataUnavailable = $metadataUnavailable
        Messages = @($messages)
    }
}

function Get-ITGluePasswordLayoutOmissions {
    param(
        [object[]]$Fields = @(),
        [object[]]$Assets = @(),
        [hashtable]$PasswordExportMap = @{},
        [hashtable]$PasswordMetadataMap = @{}
    )

    $omissions = @{}
    foreach ($field in $Fields) {
        if ($field.attributes.kind -ne 'Password') { continue }
        $nameKey = [string]$field.attributes.'name-key'
        foreach ($asset in $Assets) {
            $value = Get-ITGluePasswordProperty $asset.attributes.traits $nameKey
            if ($null -eq $value -or $value -is [string] -and [string]::IsNullOrWhiteSpace($value)) { continue }
            $source = [pscustomobject]@{Name=$asset.attributes.name; ITGObject=$asset}
            $plan = Get-ITGlueEmbeddedPasswordFieldPlan -Value $value -Asset $source -FieldName $field.attributes.name -PasswordExportMap $PasswordExportMap -PasswordMetadataMap $PasswordMetadataMap
            if ($plan.UseStandalonePasswords) {
                $omissions[$nameKey] = if ($plan.HasOtp) { 'TOTP' } else { 'Password metadata unavailable' }
                break
            }
        }
    }
    return $omissions
}
