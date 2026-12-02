function Test-ITGlueIntegratorLayout {
    param([AllowNull()][string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    $Name = $Name.Trim()

    return (
        $Name -ilike '*(auto)*' -or
        $Name -ilike '*(liongard)*' -or
        $Name -ilike '*datto*rmm*' -or
        $Name -ilike '*connectwise*' -or
        $Name -ilike '*autotask*' -or
        $Name -ilike "Microsoft Licenses*" -or
        $Name -ilike "Office Licenses*" -or
        $Name -imatch '^Office 365 Licenses \[([0-9a-f]{4}([0-9a-f]{2})?|Disconnected)\]$' -or
        $Name -ilike "Microsoft 365: *" -or
        $Name -ilike 'Entra ID: *'
    )
}
`