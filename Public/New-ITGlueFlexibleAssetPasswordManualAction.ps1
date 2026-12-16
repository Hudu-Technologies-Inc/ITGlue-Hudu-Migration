function New-ITGlueFlexibleAssetPasswordManualAction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Password,
        [object[]]$MatchedAssets = @(),
        [string]$CompanyName
    )

    $attributes = $Password.ITGObject.attributes
    $metadata = @{}
    if ($attributes -is [System.Collections.IDictionary]) { $metadata = $attributes }
    else { foreach ($property in $attributes.PSObject.Properties) { $metadata[$property.Name] = $property.Value } }

    # For flexible-asset-traits, resource-id identifies the trait, not the asset.
    $parentUrl = [string]$metadata['parent-url']
    $parentId = if ($parentUrl -match '/records/(\d+)(?:[/?#]|$)') { $Matches[1] } else { '' }
    $orgId = [string]$metadata['organization-id']
    $parent = if ($parentId) {
        $MatchedAssets | Where-Object {
            [string]$_.ITGID -eq $parentId -and [string]$_.ITGObject.attributes.'organization-id' -eq $orgId
        } | Select-Object -First 1
    } else { $null }
    $name = if ($parent) { $parent.Name } else { [string]$metadata['cached-resource-name'] }
    if ([string]::IsNullOrWhiteSpace($name)) {
        $name = if ($parentId) { "Flexible asset $parentId" } else { "Embedded password $($Password.ITGID)" }
    }
    if ($metadata['organization-name']) { $CompanyName = [string]$metadata['organization-name'] }
    $notes = if ($parent) {
        'The embedded password field was not prepared for this asset.'
    } elseif ($parentId) {
        "Parent flexible asset $parentId was not retrieved for this migration; its password field was not migrated."
    } else {
        'The parent flexible asset could not be resolved from the ITGlue password metadata.'
    }
    [pscustomobject]@{
        Document_Name = $name
        Field_Name = [string]$metadata['name']
        Type = 'Asset password field'
        Company_Name = $CompanyName
        HuduID = if ($parent) { $parent.HuduID } else { '' }
        Notes = $notes
        Action = if ($parent) { 'Review and migrate the embedded password field' } else { 'Review parent asset retrieval before migrating this password field' }
        Data = "Type: $($metadata['resource-type']); Asset ID: $parentId; Trait ID: $($metadata['resource-id']); Password ID: $($Password.ITGID)"
        Hudu_URL = if ($parent) { $parent.HuduObject.url } else { '' }
        ITG_URL = $parentUrl
    }
}
