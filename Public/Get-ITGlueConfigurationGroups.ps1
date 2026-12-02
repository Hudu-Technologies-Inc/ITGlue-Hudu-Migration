function Get-ITGlueConfigurationGroups {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Configurations,

        [ValidateSet('configuration-type-kind', 'configuration-type-name')]
        [string]$ConfigurationTypeProperty = 'configuration-type-kind'
    )

    # Use the same fallback and group membership for preflight and import.
    $Configurations | Where-Object { $null -ne $_ } | Group-Object -Property {
        $attributes = $_.attributes
        $value = $null
        if ($attributes -is [System.Collections.IDictionary]) {
            $value = $attributes[$ConfigurationTypeProperty]
        } elseif ($null -ne $attributes) {
            $property = $attributes.PSObject.Properties[$ConfigurationTypeProperty]
            if ($null -ne $property) { $value = $property.Value }
        }

        if ([string]::IsNullOrWhiteSpace([string]$value)) { 'Uncategorized' }
        else { [string]$value }
    }
}
