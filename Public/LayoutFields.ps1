# Build fresh field definitions at each migration phase, matching the original
# inline assignments. No request or previous run can mutate a later layout.
function New-MigrationLayoutFields {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Locations', 'Configurations', 'Contacts', 'FlexibleAssets', 'Certificates')]
        [string]$LayoutType
    )

    switch ($LayoutType) {
        'Certificates' {
            $position = 0
            foreach ($field in @(
                @('Certificate Info','RichText'), @('Common Name','Text'),
                @('Cert Issued','Date'), @('Cert Expires','Date'), @('Issuer','Text'),
                @('Organization','Text'), @('Country','Text'), @('Subject Alternative Name','Text'),
                @('Certificate','Password'), @('Serial','Text'), @('Signature Algorithm','Text'),
                @('Enhanced Key Usage List','Text'), @('Notes','RichText'),
                @('Private Key','Password'), @('Intermediate Chain','Password'), @('Certificate Signing Request','Password'),
                @('Host','Text'), @('Subject','Text'), @('Organizational Unit','Text'), @('Certificate Type','Text'),
                @('Public Key Algorithm','Text'), @('Certificate SHA256','Text'), @('ITGlue ID','Text'), @('Source Fingerprint','Text'),
                @('Enable HTTPS Check','CheckBox')
            )) {
                $position++
                $definition=@{label=$field[0];field_type=$field[1];position=$position;show_in_list=($field[0] -in @('Cert Expires','Certificate Type','Common Name','Public Key Algorithm','Issuer','Cert Issued','Signature Algorithm','Private Key','Certificate'));expiration=($field[0] -eq 'Cert Expires')}
                if ($field[0] -eq 'Enable HTTPS Check') { $definition.hint='this field is for use with https://github.com/JohnDuprey/HuduCertificateBot' }
                $definition
            }
            return
        }
        'Locations' {
            return @(
                @{
                    label        = 'Address 1'
                    field_type   = 'Text'
                    show_in_list = 'true'
                    position     = 1
                },
                @{
                    label        = 'Address 2'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 2
                },
                @{
                    label        = 'City'
                    field_type   = 'Text'
                    show_in_list = 'true'
                    position     = 3
                },
                @{
                    label        = 'Postal Code'
                    field_type   = 'Text'
                    show_in_list = 'true'
                    position     = 4
                },
                @{
                    label        = 'Region'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 5
                },
                @{
                    label        = 'Country'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 6
                },
                @{
                    label        = 'Phone'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 7
                },
                @{
                    label        = 'Fax'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 8
                },
                @{
                    label        = 'Notes'
                    field_type   = 'RichText'
                    show_in_list = 'false'
                    position     = 9
                },
                @{
                    label        = 'ITG Date Created'
                    field_type   = 'Date'
                    show_in_list = 'true'
                    position     = 10
                },
                @{
                    label        = 'ITG Date Last Updated'
                    field_type   = 'Date'
                    show_in_list = 'true'
                    position     = 11
                }
            )
        }
        'Configurations' {
            return @(
                @{
                    label        = 'Hostname'
                    field_type   = 'Text'
                    show_in_list = 'true'
                    position     = 1
                },
                @{
                    label        = 'Primary IP'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 2
                },
                @{
                    label        = 'MAC Address'
                    field_type   = 'Text'
                    show_in_list = 'true'
                    position     = 3
                },
                @{
                    label        = 'Default Gateway'
                    field_type   = 'Text'
                    show_in_list = 'true'
                    position     = 4
                },
                @{
                    label        = 'Serial Number'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 5
                },
                @{
                    label        = 'Asset Tag'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 6
                },
                @{
                    label        = 'Position'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 7
                },
                @{
                    label        = 'Installed By'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 8
                },
                @{
                    label        = 'Purchased By'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 9
                },
                @{
                    label        = 'Notes'
                    field_type   = 'RichText'
                    show_in_list = 'false'
                    position     = 10
                },
                @{
                    label        = 'Operating System Notes'
                    field_type   = 'RichText'
                    show_in_list = 'false'
                    position     = 11
                },
                @{
                    label        = 'Warranty Expires At'
                    field_type   = 'Date'
                    expiration   = 'true'
                    show_in_list = 'false'
                    position     = 12
                },
                @{
                    label        = 'Installed At'
                    field_type   = 'Date'
                    show_in_list = 'false'
                    position     = 13
                },
                @{
                    label        = 'Purchased At'
                    field_type   = 'Date'
                    show_in_list = 'false'
                    position     = 14
                },
                @{
                    label        = 'Configuration Type Name'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 15
                },
                @{
                    label        = 'Configuration Type Kind'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 16
                },
                # @{
                #     label        = 'Configuration Status Name'
                #     field_type   = 'Text'
                #     show_in_list = 'false'
                #     position     = 17
                # },
                @{
                    label        = 'Manufacturer Name'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 18
                },
                @{
                    label        = 'Model ID'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 19
                },
                @{
                    label        = 'Operating System Name'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 20
                },
                @{
                    label        = 'Model Name'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 22
                },
                @{
                    label        = 'Contact Name'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 23
                },
                @{
                    label        = 'ITG Date Created'
                    field_type   = 'Date'
                    show_in_list = 'true'
                    position     = 24
                },
                @{
                    label        = 'ITG Date Last Updated'
                    field_type   = 'Date'
                    show_in_list = 'true'
                    position     = 25
                }
            )
        }
        'Contacts' {
            return @(
                @{
                    label        = 'First Name'
                    field_type   = 'Text'
                    show_in_list = 'true'
                    position     = 1
                },
                @{
                    label        = 'Last Name'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 2
                },
                @{
                    label        = 'Title'
                    field_type   = 'Text'
                    show_in_list = 'true'
                    position     = 3
                },
                @{
                    label        = 'Contact Type'
                    field_type   = 'Text'
                    show_in_list = 'true'
                    position     = 4
                },
                # @{
                #     label        = 'Important'
                #     field_type   = 'Text'
                #     show_in_list = 'false'
                #     position     = 6
                # },
                @{
                    label        = 'Notes'
                    field_type   = 'RichText'
                    show_in_list = 'false'
                    position     = 7
                },
                @{
                    label        = 'Emails'
                    field_type   = 'Email'
                    show_in_list = 'true'
                    position     = 8
                },
                @{
                    label        = 'Phones'
                    field_type   = 'Phone'
                    show_in_list = 'true'
                    position     = 9
                },
                @{
                    label        = 'ITG Date Created'
                    field_type   = 'Date'
                    show_in_list = 'true'
                    position     = 10
                }
                @{
                    label        = 'ITG Date Last Updated'
                    field_type   = 'Date'
                    show_in_list = 'true'
                    position     = 11
                }
            )
        }
        'FlexibleAssets' {
            return @(
                @{
                    label        = 'ITG Date Created'
                    field_type   = 'Date'
                    show_in_list = 'true'
                    position     = 498
                },
                @{
                    label        = 'ITG Date Last Updated'
                    field_type   = 'Date'
                    show_in_list = 'true'
                    position     = 499
                },
                @{
                    label        = 'Imported from ITGlue'
                    field_type   = 'Date'
                    show_in_list = 'false'
                    position     = 500
                },
                @{
                    label        = 'ITGlue URL'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 501
                },
                @{
                    label        = 'ITGlue ID'
                    field_type   = 'Text'
                    show_in_list = 'false'
                    position     = 502
                }

            )
        }
    }
}

# A read-only plan shared by collision preflight and the certificate job. Keep
# field IDs/settings so extending a layout never replaces its existing data.
function Get-HuduCertificateLayoutUpdate {
    param([Parameter(Mandatory)]$Layout, [bool]$Owned = $false)
    $fields = @((Get-HuduCompanyProperty $Layout 'fields') ?? (Get-HuduCompanyProperty $Layout 'asset_layout_fields') | Where-Object { $null -ne $_ } | ForEach-Object {
        $copy = @{}
        if ($_ -is [Collections.IDictionary]) {
            foreach ($key in $_.Keys) { $copy[$key] = $_[$key] }
        } else {
            foreach ($property in $_.PSObject.Properties) { $copy[$property.Name] = $property.Value }
        }
        $copy
    })
    $expected = @(New-MigrationLayoutFields -LayoutType Certificates)
    if (-not $Owned) {
        # Only adopt the complete shared schema, never an unrelated layout that
        # happens to have the same name. Extra user fields are preserved below.
        $sharedLabels=@('Certificate Info','Enable HTTPS Check','Common Name','Cert Issued','Cert Expires','Issuer','Organization','Country','Subject Alternative Name','Certificate','Serial','Signature Algorithm','Enhanced Key Usage List','Notes')
        foreach ($field in $expected | Where-Object label -in $sharedLabels) {
            $matches = @($fields | Where-Object label -eq $field.label)
            if ($matches.Count -ne 1 -or ($matches[0].field_type -ine $field.field_type -and -not ($field.field_type -eq 'Password' -and $matches[0].field_type -ieq 'ConfidentialText'))) {
                throw "Existing Certificates layout is incompatible: '$($field.label)' must be $($field.field_type)."
            }
        }
    }
    $aliases = @{'Cert Issued'='Issued At';'Cert Expires'='Expires At';'Subject Alternative Name'='Subject Alternative Names';'Serial'='Serial Number'}
    $changed = $false
    $position = [int](($fields | ForEach-Object { [int](Get-HuduCompanyProperty $_ 'position') } | Measure-Object -Maximum).Maximum)
    foreach ($field in $expected) {
        $matches = @($fields | Where-Object label -eq $field.label)
        if (-not $matches.Count -and $Owned -and $aliases.ContainsKey($field.label)) {
            $matches = @($fields | Where-Object label -eq $aliases[$field.label])
        }
        if ($matches.Count -gt 1) { throw "Certificates layout has duplicate '$($field.label)' fields." }
        if ($matches.Count -and $matches[0].field_type -ine $field.field_type -and -not ($field.field_type -eq 'Password' -and $matches[0].field_type -ieq 'ConfidentialText')) {
            throw "Certificates layout field '$($field.label)' must be $($field.field_type)."
        }
        if ($matches.Count) {
            if ($matches[0].label -cne $field.label) { $matches[0].label = $field.label; $changed = $true }
            if ($field.expiration -and (Get-HuduCompanyProperty $matches[0] 'expiration') -notin @($true,'true')) { $matches[0].expiration = $true; $changed = $true }
            if ($field.label -in @('Public Key Algorithm','Issuer','Cert Issued','Signature Algorithm','Private Key','Certificate') -and
                (Get-HuduCompanyProperty $matches[0] 'show_in_list') -notin @($true,'true')) { $matches[0].show_in_list=$true; $changed=$true }
            if ($field.label -eq 'Enable HTTPS Check' -and (Get-HuduCompanyProperty $matches[0] 'hint') -cne $field.hint) { $matches[0].hint=$field.hint; $changed=$true }
        } else {
            $position++
            $field.position = $position
            $fields += $field
            $changed = $true
        }
    }
    $httpsField=$fields | Where-Object label -eq 'Enable HTTPS Check'
    $lastPosition=1+[int](($fields | Where-Object label -ne 'Enable HTTPS Check' | ForEach-Object { [int](Get-HuduCompanyProperty $_ 'position') } | Measure-Object -Maximum).Maximum)
    if ([int]$httpsField.position -ne $lastPosition) { $httpsField.position=$lastPosition; $changed=$true }
    [pscustomobject]@{Fields=$fields;Changed=$changed}
}
