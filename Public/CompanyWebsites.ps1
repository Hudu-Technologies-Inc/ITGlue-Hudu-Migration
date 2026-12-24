if (-not (Get-Command Get-HuduCompanyProperty -ErrorAction Ignore)) { . "$PSScriptRoot/CompanyMatching.ps1" }

function ConvertFrom-HuduWebsiteSuffixList {
    param([string]$Content, [switch]$RequireComplete)
    if ($Content.Length -gt 2MB -or ($RequireComplete -and $Content -notmatch '(?s)// ===BEGIN ICANN DOMAINS===.*// ===END ICANN DOMAINS===')) {
        throw 'The public suffix list is oversized or missing its ICANN section.'
    }
    $rules = [pscustomobject]@{
        Exact=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Wildcard=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Exception=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    }
    $idn = [Globalization.IdnMapping]::new()
    foreach ($line in ($Content -split '\r?\n')) {
        if ($line -eq '// ===BEGIN PRIVATE DOMAINS===') { break }
        $rule = ($line.Trim() -split '\s+', 2)[0]
        if (-not $rule -or $rule.StartsWith('//')) { continue }
        $set = $rules.Exact
        if ($rule.StartsWith('!')) { $set = $rules.Exception; $rule = $rule.Substring(1) }
        elseif ($rule.StartsWith('*.')) { $set = $rules.Wildcard; $rule = $rule.Substring(2) }
        $null = $set.Add($idn.GetAscii($rule))
    }
    if ($rules.Exact.Count -eq 0 -or ($RequireComplete -and ($rules.Exact.Count -lt 1000 -or
        -not $rules.Exact.Contains('com') -or -not $rules.Exact.Contains('net') -or
        -not $rules.Exact.Contains('org') -or -not $rules.Exact.Contains('co.uk')))) { throw 'The public suffix rules are empty or incomplete.' }
    return $rules
}

function Import-HuduWebsiteSuffixRules {
    [CmdletBinding()]
    param(
        [string]$Path,
        [string]$CacheDirectory = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ITGlue-Hudu-Migration')
    )
    if ($Path) { return ConvertFrom-HuduWebsiteSuffixList -Content (Get-Content -LiteralPath $Path -Raw -Encoding utf8 -ErrorAction Stop) -RequireComplete }
    $cachePath = Join-Path $CacheDirectory 'public_suffix_list.dat'
    $checkedPath = Join-Path $CacheDirectory 'public_suffix_list.checked'
    $cached = $null
    try { $cached = ConvertFrom-HuduWebsiteSuffixList -Content (Get-Content -LiteralPath $cachePath -Raw -Encoding utf8 -ErrorAction Stop) -RequireComplete } catch { }
    $temporaryPath = $null
    try {
        # Limit requests to once per day, including failed attempts.
        if ((Test-Path -LiteralPath $checkedPath -PathType Leaf) -and (Get-Item -LiteralPath $checkedPath -ErrorAction Stop).LastWriteTimeUtc -gt [datetime]::UtcNow.AddDays(-1)) {
            if ($cached) { return $cached }
            throw 'No valid public suffix cache is available; a download was already attempted within the last day.'
        }
        $null = [IO.Directory]::CreateDirectory($CacheDirectory)
        [IO.File]::WriteAllText($checkedPath, [datetime]::UtcNow.ToString('o'))
        $response = Invoke-WebRequest -Uri 'https://publicsuffix.org/list/public_suffix_list.dat' -MaximumRedirection 0 -TimeoutSec 30 -ErrorAction Stop
        $content = if ($response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($response.Content) } else { [string]$response.Content }
        $rules = ConvertFrom-HuduWebsiteSuffixList -Content $content -RequireComplete
        # Retain the source header/license and ICANN rules; private suffixes are not used.
        $endMarker = '// ===END ICANN DOMAINS==='
        $content = $content.Substring(0, $content.IndexOf($endMarker) + $endMarker.Length) + "`n"
        $temporaryPath = Join-Path $CacheDirectory "$([guid]::NewGuid().ToString('N')).tmp"
        [IO.File]::WriteAllText($temporaryPath, $content, [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temporaryPath, $cachePath, $true)
        return $rules
    } catch {
        if (-not $cached) { throw }
        Write-Warning "Could not refresh the public suffix list; using the validated cached copy. $($_.Exception.Message)"
        return $cached
    } finally {
        if ($temporaryPath -and [IO.File]::Exists($temporaryPath)) { [IO.File]::Delete($temporaryPath) }
    }
}

function Get-HuduWebsiteRegisteredDomain {
    param([string]$Hostname, $SuffixRules)
    $labels = $Hostname.Split('.')
    $suffixLength = 1
    for ($index=0; $index -lt $labels.Count; $index++) {
        $suffix = $labels[$index..($labels.Count - 1)] -join '.'
        # An exception removes its leftmost label from the public suffix, so
        # the exception itself is the registrable domain.
        if ($SuffixRules.Exception.Contains($suffix)) { return $suffix }
        if ($SuffixRules.Exact.Contains($suffix)) { $suffixLength = [Math]::Max($suffixLength, $labels.Count - $index) }
        if ($index -gt 0 -and $SuffixRules.Wildcard.Contains($suffix)) { $suffixLength = [Math]::Max($suffixLength, $labels.Count - $index + 1) }
    }
    if ($labels.Count -le $suffixLength) { return '' }
    return $labels[($labels.Count - $suffixLength - 1)..($labels.Count - 1)] -join '.'
}

function ConvertTo-HuduCompanyWebsiteAddress {
    param([AllowNull()][string]$Value, $SuffixRules)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $value = $Value.Trim()
    if ($value.StartsWith('//')) { $value = 'https:' + $value }
    elseif ($value -notmatch '^[a-z][a-z0-9+.-]*://') { $value = 'https://' + $value }
    $uri = $null
    if (-not [uri]::TryCreate($value, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -notin 'http', 'https' -or $uri.UserInfo -or
        $uri.HostNameType -notin 'Dns', 'IPv4', 'IPv6') { return $null }
    try {
        $hostname = $uri.IdnHost.TrimEnd('.').ToLowerInvariant()
        if ($uri.HostNameType -eq 'Dns') { $null = [Globalization.IdnMapping]::new().GetUnicode($hostname) }
    } catch { return $null }
    if ($uri.HostNameType -eq 'Dns' -and (-not $hostname.Contains('.') -or $hostname.Length -gt 253 -or
        @($hostname.Split('.') | Where-Object { $_ -notmatch '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$' }).Count -gt 0)) { return $null }
    $root = if ($uri.HostNameType -eq 'Dns') { Get-HuduWebsiteRegisteredDomain -Hostname $hostname -SuffixRules $SuffixRules } else { '' }
    if ($uri.HostNameType -eq 'Dns' -and -not $root) { return $null }
    $key = $hostname
    # Treat www as an alias only when removing it leaves the registered domain.
    if ($root -and $hostname.StartsWith('www.') -and $hostname.Substring(4) -eq $root) { $key = $root }
    $builder = [UriBuilder]::new($uri)
    $builder.Host = $hostname
    [pscustomobject]@{
        Url=$builder.Uri.GetLeftPart([UriPartial]::Authority); Hostname=$hostname; Key=$key
        RegisteredDomain=$root; IsRoot=([bool]$root -and $key -eq $root); Scheme=$uri.Scheme
    }
}

function Get-HuduWebsiteCompanyNameScore {
    param([string]$CompanyName, [string]$DomainLabel)
    $idn = [Globalization.IdnMapping]::new()
    $domainText = $idn.GetUnicode($DomainLabel).Normalize([Text.NormalizationForm]::FormD)
    # Keep letters and digits while discarding punctuation and accent marks.
    $domainKey = [regex]::Replace([regex]::Replace($domainText, '\p{M}', ''), '[^\p{L}\p{Nd}]', '').ToLowerInvariant()
    $companyText = [regex]::Replace($CompanyName.Normalize([Text.NormalizationForm]::FormD), '\p{M}', '').ToLowerInvariant()
    $words = [Collections.Generic.List[string]]::new()
    foreach ($word in [regex]::Matches($companyText, '[\p{L}\p{Nd}]+')) { $words.Add($word.Value) }
    while ($words.Count -gt 1 -and $words[-1] -in @('inc', 'incorporated', 'corp', 'corporation', 'llc', 'llp', 'ltd', 'limited', 'plc', 'company', 'co', 'gmbh', 'pty', 'pte', 'bv', 'ag')) { $words.RemoveAt($words.Count - 1) }
    $meaningful = @($words | Where-Object { $_ -notin 'the', 'and', 'of' })
    $companyKey = $meaningful -join ''
    if (-not $domainKey -or -not $companyKey) { return 0.0 }
    if ($companyKey -eq $domainKey) { return 1.0 }
    $score = 0.0
    if ($meaningful[0].Length -ge 3 -and $domainKey -eq $meaningful[0]) { $score = 0.9 }
    $acronym = ($meaningful | ForEach-Object { $_.Substring(0, 1) }) -join ''
    if ($acronym.Length -ge 3 -and $domainKey -eq $acronym) { $score = 0.9 }
    # Compare the complete normalized names as well, allowing small spelling
    # differences without letting a weak match decide a company's homepage.
    $previous = [int[]](0..$domainKey.Length)
    for ($row=1; $row -le $companyKey.Length; $row++) {
        $current = [int[]]::new($domainKey.Length + 1)
        $current[0] = $row
        for ($column=1; $column -le $domainKey.Length; $column++) {
            $cost = if ($companyKey[$row - 1] -eq $domainKey[$column - 1]) { 0 } else { 1 }
            $current[$column] = [Math]::Min([Math]::Min($previous[$column] + 1, $current[$column - 1] + 1), $previous[$column - 1] + $cost)
        }
        $previous = $current
    }
    return [Math]::Max($score, 1.0 - ($previous[$domainKey.Length] / [double][Math]::Max($companyKey.Length, $domainKey.Length)))
}

function Select-HuduCompanyWebsite {
    param([string]$CompanyName, [object[]]$Addresses)
    $distinct = @{}
    foreach ($address in ($Addresses | Sort-Object Url)) {
        if (-not $distinct.ContainsKey($address.Key) -or
            ($address.Scheme -eq 'https' -and $distinct[$address.Key].Scheme -ne 'https')) { $distinct[$address.Key] = $address }
    }
    $candidates = @($distinct.Values | Sort-Object Key)
    $selected = $null
    $reason = 'No valid websites are available.'
    if ($candidates.Count -eq 1) { $selected = $candidates[0]; $reason = 'Only website.' }
    elseif ($candidates.Count -gt 1) {
        $roots = @($candidates | Where-Object IsRoot)
        if ($roots.Count -eq 1) { $selected = $roots[0]; $reason = 'Only root domain.' }
        elseif ($roots.Count -gt 1) {
            $ranked = @($roots | ForEach-Object {
                [pscustomobject]@{ Address=$_; Score=(Get-HuduWebsiteCompanyNameScore -CompanyName $CompanyName -DomainLabel $_.RegisteredDomain.Split('.')[0]) }
            } | Sort-Object -Property @{Expression='Score';Descending=$true})
            if ($ranked[0].Score -ge 0.8 -and [Math]::Abs($ranked[0].Score - $ranked[1].Score) -gt 0.000001) {
                $selected = $ranked[0].Address; $reason = 'Closest company-name match among root domains.'
            } else { $reason = 'No unique close company-name match among root domains.' }
        } else { $reason = 'All websites are subdomains; no root-domain website is available.' }
    }
    [pscustomobject]@{ Selected=$selected; Reason=$reason; Candidates=@($candidates | ForEach-Object Url) }
}

function Expand-HuduCompanyWebsiteResponse {
    param([AllowNull()]$Response, [ValidateSet('company', 'website')][string]$Resource)
    $plural = if ($Resource -eq 'company') { 'companies' } else { 'websites' }
    foreach ($entry in $Response) { (Get-HuduCompanyProperty $entry $plural) ?? (Get-HuduCompanyProperty $entry $Resource) ?? $entry }
}

function Get-HuduCompanyITGlueWebsiteAddresses {
    param([object[]]$CompanyMappings, [object[]]$WebsiteMappings, $SuffixRules)
    $sourceOwners = @{}
    foreach ($mapping in $CompanyMappings) {
        $sourceId = [string](Get-HuduCompanyProperty $mapping 'ITGID')
        $targetId = [string](Get-HuduCompanyProperty $mapping 'HuduID')
        if ($sourceId -notmatch '^\d+$' -or [long]$sourceId -le 0 -or $targetId -notmatch '^\d+$' -or [long]$targetId -le 0) { continue }
        if ($sourceOwners.ContainsKey($sourceId) -and $sourceOwners[$sourceId] -ne $targetId) {
            # Conflicting company mappings cannot establish source ownership.
            $sourceOwners[$sourceId] = ''
        } else { $sourceOwners[$sourceId] = $targetId }
    }
    $byCompany = @{}
    foreach ($mapping in $WebsiteMappings) {
        $source = Get-HuduCompanyProperty $mapping 'ITGObject'
        $attributes = Get-HuduCompanyProperty $source 'attributes'
        $ownerId = [string](Get-HuduCompanyProperty $attributes 'organization-id')
        $domainId = [string]((Get-HuduCompanyProperty $source 'id') ?? (Get-HuduCompanyProperty $mapping 'ITGID'))
        if ($domainId -notmatch '^\d+$' -or [long]$domainId -le 0 -or -not $sourceOwners.ContainsKey($ownerId) -or -not $sourceOwners[$ownerId]) { continue }
        $address = ConvertTo-HuduCompanyWebsiteAddress -Value (Get-HuduCompanyProperty $attributes 'name') -SuffixRules $SuffixRules
        if (-not $address) { continue }
        $address | Add-Member -NotePropertyMembers @{ITGlueDomainID=$domainId;ITGlueOrganizationID=$ownerId}
        $targetId = $sourceOwners[$ownerId]
        if (-not $byCompany.ContainsKey($targetId)) { $byCompany[$targetId] = [Collections.Generic.List[object]]::new() }
        $byCompany[$targetId].Add($address)
    }
    return $byCompany
}

function New-HuduCompanyWebsiteSyncResult {
    param($Company, [string]$Status, [string]$Website, [string]$Reason, [string[]]$Candidates = @(), $CreatedWebsite, [string]$ITGlueDomainID, [string]$ITGlueOrganizationID)
    [pscustomobject]@{
        CompanyID=(Get-HuduCompanyProperty $Company 'id'); CompanyName=(Get-HuduCompanyProperty $Company 'name')
        Status=$Status; Website=$Website; Reason=$Reason; Candidates=$Candidates
        ITGlueDomainID=$ITGlueDomainID; ITGlueOrganizationID=$ITGlueOrganizationID
        Company=$Company; CreatedWebsite=$CreatedWebsite
    }
}

function Sync-HuduCompanyWebsites {
    [CmdletBinding()]
    param([object[]]$Companies, [object[]]$Websites, $SuffixRules, [hashtable]$ITGlueWebsiteAddressesByCompany = @{}, [bool]$CreateMissingWebsites = $true, [bool]$DisableWebsiteMonitoring = $true)
    $byCompany = @{}
    foreach ($website in $Websites) {
        $companyId = [string](Get-HuduCompanyProperty $website 'company_id')
        if (-not $companyId) { continue }
        if (-not $byCompany.ContainsKey($companyId)) { $byCompany[$companyId] = [Collections.Generic.List[object]]::new() }
        $byCompany[$companyId].Add($website)
    }
    $seen = @{}
    foreach ($company in $Companies) {
        $id = [string](Get-HuduCompanyProperty $company 'id')
        if (-not $id -or $id -notmatch '^\d+$' -or [long]$id -le 0 -or $seen.ContainsKey($id)) { continue }
        $seen[$id] = $true
        $activeKeys = @{}
        $hasActiveWebsites = $false
        $addresses = @(
            foreach ($website in $byCompany[$id]) {
                $isActive = -not (Get-HuduCompanyProperty $website 'archived_at') -and (Get-HuduCompanyProperty $website 'archived') -notin @($true, 'true')
                if ($isActive) { $hasActiveWebsites = $true }
                $address = ConvertTo-HuduCompanyWebsiteAddress -Value (Get-HuduCompanyProperty $website 'name') -SuffixRules $SuffixRules
                if ($address) {
                    if ($isActive) { $activeKeys[$address.Key] = $true }
                    $address
                }
            }
        )
        $currentWebsite = [string](Get-HuduCompanyProperty $company 'website')
        if ([string]::IsNullOrWhiteSpace($currentWebsite)) {
            # A candidate must be recorded under a mapped ITGlue organization
            # and already belong to this Hudu company. Use the source URL itself;
            # the registrable domain is for ranking, never a synthesized URL.
            $homepageAddresses = @(foreach ($sourceAddress in $ITGlueWebsiteAddressesByCompany[$id]) {
                if ($activeKeys.ContainsKey($sourceAddress.Key)) { $sourceAddress }
            })
            $selection = Select-HuduCompanyWebsite -CompanyName (Get-HuduCompanyProperty $company 'name') -Addresses $homepageAddresses
            if (-not $selection.Selected) {
                $status = if ($hasActiveWebsites) { 'Review' } else { 'Unchanged' }
                if ($hasActiveWebsites -and $homepageAddresses.Count -eq 0) { $selection.Reason = 'No active Hudu website could be verified against this company''s ITGlue domains.' }
                New-HuduCompanyWebsiteSyncResult -Company $company -Status $status -Reason $selection.Reason -Candidates $selection.Candidates
                continue
            }
            try {
                $response = Set-HuduCompany -Id ([int]$id) -Website $selection.Selected.Url -ErrorAction Stop
                $updated = Expand-HuduCompanyWebsiteResponse -Response $response -Resource company | Select-Object -First 1
                $savedAddress = ConvertTo-HuduCompanyWebsiteAddress -Value (Get-HuduCompanyProperty $updated 'website') -SuffixRules $SuffixRules
                if ((Get-HuduCompanyProperty $updated 'id') -ne $id -or -not $savedAddress -or $savedAddress.Key -ne $selection.Selected.Key) { throw 'Hudu did not return the saved company website.' }
                if ($company -is [Collections.IDictionary]) { $company['website'] = Get-HuduCompanyProperty $updated 'website' }
                else { $company | Add-Member -NotePropertyName website -NotePropertyValue (Get-HuduCompanyProperty $updated 'website') -Force }
                New-HuduCompanyWebsiteSyncResult -Company $company -Status UpdatedCompany -Website $savedAddress.Url -Reason $selection.Reason -Candidates $selection.Candidates `
                    -ITGlueDomainID $selection.Selected.ITGlueDomainID -ITGlueOrganizationID $selection.Selected.ITGlueOrganizationID
            } catch { New-HuduCompanyWebsiteSyncResult -Company $company -Status Failed -Reason "Could not fill the company website: $($_.Exception.Message)" -Candidates $selection.Candidates }
            continue
        }
        $address = ConvertTo-HuduCompanyWebsiteAddress -Value $currentWebsite -SuffixRules $SuffixRules
        if (-not $address) {
            New-HuduCompanyWebsiteSyncResult -Company $company -Status Review -Reason 'The existing company website is not a usable HTTP or HTTPS URL.'
            continue
        }
        # Duplicate prevention uses every owned Hudu website, including archived
        # records and sites that did not come from ITGlue.
        if (@($addresses | Where-Object Key -eq $address.Key).Count -gt 0) {
            New-HuduCompanyWebsiteSyncResult -Company $company -Status Unchanged -Website $address.Url -Reason 'The company website is already in Websites.'
            continue
        }
        if (-not $CreateMissingWebsites) {
            New-HuduCompanyWebsiteSyncResult -Company $company -Status Skipped -Website $address.Url -Reason 'Website creation is disabled by ImportDomains.'
            continue
        }
        try {
            $paused = $DisableWebsiteMonitoring.ToString().ToLowerInvariant()
            $tracking = (-not $DisableWebsiteMonitoring).ToString().ToLowerInvariant()
            $response = New-HuduWebsite -CompanyId ([int]$id) -Name $address.Url -Notes 'Created from the company website field during ITGlue migration.' `
                -Paused $paused -DisableDNS $paused -DisableSSL $paused -DisableWhois $paused -EnableDMARC $tracking -EnableDKIM $tracking -EnableSPF $tracking -ErrorAction Stop
            $created = Expand-HuduCompanyWebsiteResponse -Response $response -Resource website | Select-Object -First 1
            $createdAddress = ConvertTo-HuduCompanyWebsiteAddress -Value (Get-HuduCompanyProperty $created 'name') -SuffixRules $SuffixRules
            $createdId = 0L
            if (-not [long]::TryParse([string](Get-HuduCompanyProperty $created 'id'), [ref]$createdId) -or $createdId -le 0 -or
                (Get-HuduCompanyProperty $created 'company_id') -ne $id -or -not $createdAddress -or $createdAddress.Key -ne $address.Key) { throw 'Hudu did not return the created company website record.' }
            New-HuduCompanyWebsiteSyncResult -Company $company -Status CreatedWebsite -Website $createdAddress.Url -Reason 'Added the company website to Websites.' -CreatedWebsite $created
        } catch { New-HuduCompanyWebsiteSyncResult -Company $company -Status Failed -Website $address.Url -Reason "Could not add the company website to Websites: $($_.Exception.Message)" }
    }
}
