# Read-only access metadata helpers. Keep snapshots separate from item contents so
# password values, notes, and document bodies never enter the access report.
function Get-ITGlueAccessProperty {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    foreach ($key in @($Name, $Name.Replace('-', '_'))) {
        if ($Object -is [System.Collections.IDictionary]) {
            if ($Object.Contains($key)) { return ,$Object[$key] }
        } else {
            $property = $Object.PSObject.Properties[$key]
            if ($null -ne $property) { return ,$property.Value }
        }
    }
    return $null
}

function ConvertTo-ITGlueAccessBoolean {
    param($Value)
    if ($Value -is [bool]) { return $Value }
    switch (([string]$Value).Trim().ToLowerInvariant()) {
        { $_ -in 'true', '1', 'yes' } { return $true }
        { $_ -in 'false', '0', 'no' } { return $false }
        default { return $null }
    }
}

function Get-ITGlueAccessResourceKey {
    param($Resource)
    $type = ([string](Get-ITGlueAccessProperty $Resource 'type')).Replace('_', '-').ToLowerInvariant()
    # ITGlue labels group relationship pointers differently from the included
    # resource. They still identify the same access record, not the group itself.
    if ($type -in 'user-resource-accesses', 'group-resource-accesses') { $type = 'resource-accesses' }
    return "$type/$(Get-ITGlueAccessProperty $Resource 'id')"
}

function Get-ITGlueAccessSnapshot {
    param($Item, [object[]]$Included = @(), [hashtable]$IncludedLookup)
    $saved = Get-ITGlueAccessProperty $Item 'ITGlueAccess'
    if ($saved -and $Included.Count -eq 0 -and -not $IncludedLookup) { return $saved }
    $attributes = Get-ITGlueAccessProperty $Item 'attributes'
    $relationships = Get-ITGlueAccessProperty $Item 'relationships'
    if ($null -eq $IncludedLookup) {
        $IncludedLookup = @{}
        foreach ($resource in $Included) {
            $IncludedLookup[(Get-ITGlueAccessResourceKey $resource)] = $resource
        }
    }
    $result = [ordered]@{
        Restricted = ConvertTo-ITGlueAccessBoolean (Get-ITGlueAccessProperty $attributes 'restricted')
        Users = @(); Groups = @(); UserListAvailable = $false; GroupListAvailable = $false
        UnresolvedAccessCount = 0; UnresolvedUserAccessCount = 0; UnresolvedGroupAccessCount = 0; Status = 'Unavailable'
    }
    foreach ($kind in 'user', 'group') {
        $relationship = Get-ITGlueAccessProperty $relationships "$kind-resource-accesses"
        # A missing/null relationship is different from an explicitly empty data array.
        $entries = Get-ITGlueAccessProperty $relationship 'data'
        $available = $null -ne $entries
        $principals = @(
            foreach ($pointer in @($entries)) {
                if ($null -eq $pointer) {
                    if ($available) {
                        $result.UnresolvedAccessCount++
                        $result["Unresolved$($kind)AccessCount"]++
                    }
                    continue
                }
                $resourceKey = Get-ITGlueAccessResourceKey $pointer
                $resource = if ($IncludedLookup.ContainsKey($resourceKey)) { $IncludedLookup[$resourceKey] } else { $pointer }
                $accessAttributes = Get-ITGlueAccessProperty $resource 'attributes'
                $accessorType = [string](Get-ITGlueAccessProperty $accessAttributes 'accessor-type')
                if ($accessorType -and $accessorType -ine $kind) {
                    $result.UnresolvedAccessCount++
                    $result["Unresolved$($kind)AccessCount"]++
                    continue
                }
                $id = Get-ITGlueAccessProperty $accessAttributes 'accessor-id'
                if (-not $id) { $id = Get-ITGlueAccessProperty $accessAttributes "$kind-id" }
                if (-not $id) {
                    $accessRelationships = Get-ITGlueAccessProperty $resource 'relationships'
                    $accessor = Get-ITGlueAccessProperty $accessRelationships $kind
                    $id = Get-ITGlueAccessProperty (Get-ITGlueAccessProperty $accessor 'data') 'id'
                }
                $resourceType = [string](Get-ITGlueAccessProperty $resource 'type')
                $isPrincipal = $resourceType -eq "${kind}s"
                if (-not $id -and $isPrincipal) { $id = Get-ITGlueAccessProperty $resource 'id' }
                if (-not $id) {
                    # Resource-access record IDs are NOT user/group IDs.
                    $result.UnresolvedAccessCount++
                    $result["Unresolved$($kind)AccessCount"]++
                    continue
                }
                $name = Get-ITGlueAccessProperty $accessAttributes "$kind-name"
                if (-not $name) { $name = Get-ITGlueAccessProperty $accessAttributes 'accessor-name' }
                if (-not $name -and ($isPrincipal -or $accessorType -ieq $kind)) { $name = Get-ITGlueAccessProperty $accessAttributes 'name' }
                [pscustomobject]@{ Id = [string]$id; Name = [string]$name }
            }
        )
        if ($kind -eq 'user') { $result.Users = @($principals | Sort-Object Id -Unique); $result.UserListAvailable = $available }
        else { $result.Groups = @($principals | Sort-Object Id -Unique); $result.GroupListAvailable = $available }
    }
    if ($result.UserListAvailable -and $result.GroupListAvailable -and $result.UnresolvedAccessCount -eq 0) { $result.Status = 'Complete' }
    elseif ($result.UserListAvailable -or $result.GroupListAvailable) { $result.Status = 'Partial' }
    return [pscustomobject]$result
}

function Get-ITGlueAccessData {
    param($Response)
    $data = Get-ITGlueAccessProperty $Response 'data'
    if ($null -eq $data -or (Get-ITGlueAccessProperty $Response 'errors')) {
        throw 'ITGlue did not return item data. Refusing to treat a failed request as an empty page.'
    }
    $lookup = @{}
    $included = Get-ITGlueAccessProperty $Response 'included'
    foreach ($resource in @($included)) {
        if ($null -ne $resource) {
            $lookup[(Get-ITGlueAccessResourceKey $resource)] = $resource
        }
    }
    foreach ($item in @($data)) {
        if ($null -eq $item) { continue }
        $snapshot = Get-ITGlueAccessSnapshot -Item $item -IncludedLookup $lookup
        if ($item -is [System.Collections.IDictionary]) { $item['ITGlueAccess'] = $snapshot }
        else { $item | Add-Member -NotePropertyName ITGlueAccess -NotePropertyValue $snapshot -Force }
        $item
    }
}

function Get-ITGlueAccessDirectory {
    [CmdletBinding()]
    param([string]$MigrationLogs, [string]$ApiEndpoint, [string]$ApiKey)
    $cachePath = Join-Path $MigrationLogs 'ITGlueAccessDirectory.json'
    if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
        try {
            $cached = Get-Content -LiteralPath $cachePath -Raw | ConvertFrom-Json -Depth 30
            if ((Get-ITGlueAccessProperty $cached 'Version') -eq 1 -and
                (Get-ITGlueAccessProperty $cached 'ApiEndpoint') -eq $ApiEndpoint -and
                (Get-ITGlueAccessProperty $cached 'Complete') -eq $true) { return $cached }
        } catch { Write-Warning "Could not read the ITGlue access directory cache: $($_.Exception.Message)" }
    }
    $directory = [pscustomobject]@{
        Version = 1; ApiEndpoint = $ApiEndpoint; RetrievedAt = [datetime]::UtcNow.ToString('o')
        Complete = $true; Users = @(); Groups = @(); Organizations = @(); Issues = @()
    }
    $users = @{}; $groups = @{}; $organizations = @{}
    $headers = @{ 'x-api-key' = $ApiKey; 'Content-Type' = 'application/vnd.api+json' }
    try {
        foreach ($endpoint in 'users', 'groups') {
            try {
                if ([string]::IsNullOrWhiteSpace($ApiEndpoint) -or [string]::IsNullOrWhiteSpace($ApiKey)) { throw 'API endpoint or key is unavailable.' }
                $page = 1
                do {
                    $uri = "$($ApiEndpoint.TrimEnd('/'))/${endpoint}?page[size]=1000&page[number]=$page"
                    if ($endpoint -eq 'groups') { $uri += '&include=users,organizations' }
                    $response = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -ErrorAction Stop
                    $data = Get-ITGlueAccessProperty $response 'data'
                    if ($null -eq $data -or (Get-ITGlueAccessProperty $response 'errors')) { throw 'The API did not return a data array.' }
                    $included = Get-ITGlueAccessProperty $response 'included'
                    foreach ($resource in @($data) + @($included)) {
                        if ($null -eq $resource) { continue }
                        $id = [string](Get-ITGlueAccessProperty $resource 'id')
                        $attributes = Get-ITGlueAccessProperty $resource 'attributes'
                        switch (Get-ITGlueAccessProperty $resource 'type') {
                            'users' {
                                $name = [string](Get-ITGlueAccessProperty $attributes 'name')
                                if (-not $name) { $name = ("$(Get-ITGlueAccessProperty $attributes 'first-name') $(Get-ITGlueAccessProperty $attributes 'last-name')").Trim() }
                                # The users endpoint is authoritative; group includes can be sparse.
                                if ($endpoint -eq 'users' -or -not $users.ContainsKey($id)) {
                                    $users[$id] = [pscustomobject]@{
                                        Id = $id; Name = $name; Email = [string](Get-ITGlueAccessProperty $attributes 'email')
                                        Role = [string](Get-ITGlueAccessProperty $attributes 'role-name')
                                        AllOrganizations = ConvertTo-ITGlueAccessBoolean (Get-ITGlueAccessProperty $attributes 'all-organizations')
                                    }
                                }
                            }
                            'groups' {
                                $relationships = Get-ITGlueAccessProperty $resource 'relationships'
                                $members = Get-ITGlueAccessProperty (Get-ITGlueAccessProperty $relationships 'users') 'data'
                                $orgs = Get-ITGlueAccessProperty (Get-ITGlueAccessProperty $relationships 'organizations') 'data'
                                $groups[$id] = [pscustomobject]@{
                                    Id = $id; Name = [string](Get-ITGlueAccessProperty $attributes 'name')
                                    UserIds = @($members | ForEach-Object { [string](Get-ITGlueAccessProperty $_ 'id') } | Where-Object { $_ } | Sort-Object -Unique)
                                    OrganizationIds = @($orgs | ForEach-Object { [string](Get-ITGlueAccessProperty $_ 'id') } | Where-Object { $_ } | Sort-Object -Unique)
                                    UsersAvailable = $null -ne $members; OrganizationsAvailable = $null -ne $orgs
                                }
                            }
                            'organizations' { $organizations[$id] = [pscustomobject]@{ Id = $id; Name = [string](Get-ITGlueAccessProperty $attributes 'name') } }
                        }
                    }
                    $meta = Get-ITGlueAccessProperty $response 'meta'
                    $pagination = (Get-ITGlueAccessProperty $meta 'pagination') ?? $meta
                    $totalPages = Get-ITGlueAccessProperty $pagination 'total-pages'
                    $links = Get-ITGlueAccessProperty $response 'links'
                    $page++
                    $hasNext = if ($null -ne $totalPages) { $page -le [int]$totalPages }
                        elseif ($null -ne (Get-ITGlueAccessProperty $links 'next')) { [bool](Get-ITGlueAccessProperty $links 'next') }
                        else { @($data).Count -eq 1000 }
                } while ($hasNext)
            } catch {
                $directory.Complete = $false
                $directory.Issues += "The ITGlue $endpoint directory could not be fully retrieved; names or memberships may be incomplete."
                Write-Warning $directory.Issues[-1]
            }
        }
    } finally { $headers.Clear() }
    $directory.Users = @($users.Values | Sort-Object Name, Id)
    $directory.Groups = @($groups.Values | Sort-Object Name, Id)
    $directory.Organizations = @($organizations.Values | Sort-Object Name, Id)
    ConvertTo-Json -InputObject $directory -Depth 20 | Out-File -LiteralPath $cachePath -Encoding utf8
    return $directory
}

function ConvertTo-ITGlueAccessHtml {
    param($Value)
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function New-ITGlueAccessReportLink {
    param([string]$Url, [string]$Label, [string]$BaseUrl)
    if ($Url -and $Url -notmatch '^[a-z][a-z0-9+.-]*:' -and $BaseUrl) { $Url = "$($BaseUrl.TrimEnd('/'))/$($Url.TrimStart('/'))" }
    $parsed = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$parsed) -or $parsed.Scheme -notin 'http', 'https') { return 'Not available' }
    return '<a href="{0}" target="_blank" rel="noopener noreferrer">{1}</a>' -f (ConvertTo-ITGlueAccessHtml $Url), (ConvertTo-ITGlueAccessHtml $Label)
}

function Get-ITGlueAccessPrincipalLabel {
    param($Principal, [string]$Kind, [hashtable]$Lookup)
    $id = [string]$Principal.Id
    $record = if ($Lookup.ContainsKey($id)) { $Lookup[$id] } else { $Principal }
    $name = [string](Get-ITGlueAccessProperty $record 'Name')
    $email = [string](Get-ITGlueAccessProperty $record 'Email')
    if (-not $name) { $name = if ($email) { $email } else { "Unresolved $Kind" } }
    if ($email -and $name -ne $email) { $name += " <$email>" }
    return "$name (ID $id)"
}

function ConvertTo-ITGlueAccessReportCsvRows {
    param([object[]]$Rows, $Directory, [string[]]$Issues = @(), [string]$HuduBaseUrl)
    $users = @{}; $groups = @{}; $organizations = @{}
    foreach ($user in $Directory.Users) { $users[[string]$user.Id] = $user }
    foreach ($group in $Directory.Groups) { $groups[[string]$group.Id] = $group }
    foreach ($org in $Directory.Organizations) { $organizations[[string]$org.Id] = $org }
    foreach ($row in $Rows) {
        $item = [ordered]@{ RecordType='Item' }
        foreach ($name in 'CompanyName', 'ItemType', 'ItemName', 'ITGlueID', 'HuduID', 'ITGlueUrl', 'HuduTargetType', 'Restricted', 'AccessStatus', 'UserListAvailable', 'GroupListAvailable', 'UnresolvedAccessCount', 'UnresolvedUserAccessCount', 'UnresolvedGroupAccessCount') {
            $item[$name] = Get-ITGlueAccessProperty $row $name
        }
        $item.HuduUrl = Resolve-MigrationReportUrl -Url $row.HuduUrl -BaseUrl $HuduBaseUrl
        $item.Users = @($row.Users | ForEach-Object { Get-ITGlueAccessPrincipalLabel -Principal $_ -Kind User -Lookup $users }) -join '; '
        $item.Groups = @($row.Groups | ForEach-Object { Get-ITGlueAccessPrincipalLabel -Principal $_ -Kind Group -Lookup $groups }) -join '; '
        [pscustomobject]$item
    }
    foreach ($user in $Directory.Users) {
        [pscustomobject]@{
            RecordType='User'; PrincipalID=$user.Id; PrincipalName=$user.Name; Email=$user.Email; Role=$user.Role; AllOrganizations=$user.AllOrganizations
            Groups=(@($Directory.Groups | Where-Object { $_.UserIds -contains $user.Id } | ForEach-Object { Get-ITGlueAccessPrincipalLabel -Principal $_ -Kind Group -Lookup $groups }) -join '; ')
        }
    }
    foreach ($group in $Directory.Groups) {
        [pscustomobject]@{
            RecordType='Group'; PrincipalID=$group.Id; PrincipalName=$group.Name; UsersAvailable=$group.UsersAvailable; OrganizationsAvailable=$group.OrganizationsAvailable
            Members=(@($group.UserIds | ForEach-Object { Get-ITGlueAccessPrincipalLabel -Principal ([pscustomobject]@{Id=$_;Name=''}) -Kind User -Lookup $users }) -join '; ')
            Organizations=(@($group.OrganizationIds | ForEach-Object {
                $name = if ($organizations.ContainsKey([string]$_)) { $organizations[[string]$_].Name } else { 'Unresolved organization' }
                "$name (ID $_)"
            }) -join '; ')
        }
    }
    foreach ($issue in $Issues) { [pscustomobject]@{ RecordType='Data gap'; Issue=$issue } }
}

function New-ITGlueAccessReportHtml {
    param([object[]]$Rows, $Directory, [string[]]$Issues = @(), [string]$HuduBaseUrl)
    $users = @{}; $groups = @{}; $organizations = @{}
    foreach ($user in $Directory.Users) { $users[[string]$user.Id] = $user }
    foreach ($group in $Directory.Groups) { $groups[[string]$group.Id] = $group }
    foreach ($org in $Directory.Organizations) { $organizations[[string]$org.Id] = $org }
    $restricted = @($Rows | Where-Object { $_.Restricted -eq $true })
    $unknown = @($Rows | Where-Object { $null -eq $_.Restricted })
    $html = [System.Text.StringBuilder]::new()
    [void]$html.AppendLine('<h1>ITGlue Access Restrictions Report</h1>')
    [void]$html.AppendLine("<p>Generated $([datetime]::UtcNow.ToString('yyyy-MM-dd HH:mm')) UTC. Reviewed $($Rows.Count) item(s): $($restricted.Count) restricted, $($unknown.Count) with restriction status unavailable.</p>")
    [void]$html.AppendLine('<p>This is an audit of ITGlue item restrictions and user/group allowlists. These permissions have not been applied in Hudu. Administrators have global ITGlue access and may be absent from the allowlists. Organization access, roles, and parent folder restrictions also affect access; this report does not calculate effective permissions or sign-in conditional access policies.</p>')
    [void]$html.AppendLine('<p>Coverage is limited to items retrieved for this migration. Document folders are not fetched by the migration, so their restrictions and inherited access require separate review. Document allowlists may be unavailable through the document responses. Missing metadata is shown as unavailable, never as unrestricted or as an empty allowlist.</p>')
    if ($Issues.Count -gt 0) {
        [void]$html.AppendLine('<h2>Data gaps</h2><ul>')
        foreach ($issue in $Issues) { [void]$html.AppendLine("<li>$(ConvertTo-ITGlueAccessHtml $issue)</li>") }
        [void]$html.AppendLine('</ul>')
    }
    [void]$html.AppendLine('<h2>Coverage</h2><table><thead><tr><th>Item type</th><th>Reviewed</th><th>Restricted</th><th>Restriction unknown</th><th>Restricted allowlist incomplete</th></tr></thead><tbody>')
    foreach ($type in 'Passwords', 'Flexible assets', 'Configurations', 'Contacts', 'Locations', 'Documents', 'Password folders', 'Checklists', 'Checklist templates') {
        $items = @($Rows | Where-Object { $_.ItemType -eq $type })
        $restrictedItems = @($items | Where-Object { $_.Restricted -eq $true })
        $unknownItems = @($items | Where-Object { $null -eq $_.Restricted })
        $incomplete = @($restrictedItems | Where-Object { $_.AccessStatus -ne 'Complete' })
        [void]$html.AppendLine("<tr><td>$type</td><td>$($items.Count)</td><td>$($restrictedItems.Count)</td><td>$($unknownItems.Count)</td><td>$($incomplete.Count)</td></tr>")
    }
    [void]$html.AppendLine('</tbody></table><h2>Restricted items</h2>')
    if ($restricted.Count -eq 0) { [void]$html.AppendLine('<p>No restricted items were identified in the available metadata. Review the coverage and data gaps above.</p>') }
    else {
        [void]$html.AppendLine('<table><thead><tr><th>Company</th><th>Item type</th><th>Item / ITGlue ID</th><th>Allowed users</th><th>Allowed groups</th><th>Access data</th><th>Links</th></tr></thead><tbody>')
        foreach ($row in $restricted) {
            $userLabels = @($row.Users | ForEach-Object { ConvertTo-ITGlueAccessHtml (Get-ITGlueAccessPrincipalLabel -Principal $_ -Kind User -Lookup $users) })
            $groupLabels = @($row.Groups | ForEach-Object { ConvertTo-ITGlueAccessHtml (Get-ITGlueAccessPrincipalLabel -Principal $_ -Kind Group -Lookup $groups) })
            $unresolvedUsers = (Get-ITGlueAccessProperty $row 'UnresolvedUserAccessCount') ?? $row.UnresolvedAccessCount
            $unresolvedGroups = (Get-ITGlueAccessProperty $row 'UnresolvedGroupAccessCount') ?? $row.UnresolvedAccessCount
            $userText = if (-not $row.UserListAvailable) { 'Unavailable' } elseif ($userLabels.Count -gt 0) { $userLabels -join '<br>' } elseif ($unresolvedUsers -gt 0) { 'Unavailable (unresolved access records)' } else { 'No explicit user entries' }
            $groupText = if (-not $row.GroupListAvailable) { 'Unavailable' } elseif ($groupLabels.Count -gt 0) { $groupLabels -join '<br>' } elseif ($unresolvedGroups -gt 0) { 'Unavailable (unresolved access records)' } else { 'No explicit group entries' }
            $status = $row.AccessStatus
            if ($row.UnresolvedAccessCount -gt 0) { $status += "; $($row.UnresolvedAccessCount) unresolved access record(s)" }
            $huduLabel = if ((Get-ITGlueAccessProperty $row 'HuduTargetType') -eq 'Asset password field') { 'Hudu asset (password field)' } else { 'Hudu' }
            $huduLink = New-ITGlueAccessReportLink -Url $row.HuduUrl -Label $huduLabel -BaseUrl $HuduBaseUrl
            $itgLink = New-ITGlueAccessReportLink -Url $row.ITGlueUrl -Label ITGlue
            [void]$html.AppendLine("<tr><td>$(ConvertTo-ITGlueAccessHtml $row.CompanyName)</td><td>$(ConvertTo-ITGlueAccessHtml $row.ItemType)</td><td>$(ConvertTo-ITGlueAccessHtml $row.ItemName) (ID $(ConvertTo-ITGlueAccessHtml $row.ITGlueID))</td><td>$userText</td><td>$groupText</td><td>$(ConvertTo-ITGlueAccessHtml $status)</td><td>$huduLink | $itgLink</td></tr>")
        }
        [void]$html.AppendLine('</tbody></table>')
    }
    [void]$html.AppendLine('<h2>User and group allowlist index</h2><p>Items below explicitly name this user or group. Group membership is listed separately; an allowlist entry alone does not establish effective access.</p>')
    $assignments = @{}
    foreach ($row in $restricted) {
        foreach ($kind in 'User', 'Group') {
            $principals = if ($kind -eq 'User') { $row.Users } else { $row.Groups }
            foreach ($principal in $principals) {
                $key = "$kind/$($principal.Id)"
                if (-not $assignments.ContainsKey($key)) {
                    $lookup = if ($kind -eq 'User') { $users } else { $groups }
                    $assignments[$key] = [pscustomobject]@{
                        Kind = $kind; Label = Get-ITGlueAccessPrincipalLabel -Principal $principal -Kind $kind -Lookup $lookup
                        Items = [System.Collections.Generic.List[object]]::new()
                    }
                }
                $assignments[$key].Items.Add($row)
            }
        }
    }
    [void]$html.AppendLine('<table><thead><tr><th>Type</th><th>User / group</th><th>Explicitly allowed restricted items</th></tr></thead><tbody>')
    foreach ($assignment in @($assignments.Values | Sort-Object Kind, Label)) {
        $items = @($assignment.Items | ForEach-Object {
            $label = "$($_.CompanyName) / $($_.ItemType) / $($_.ItemName) (ID $($_.ITGlueID))"
            $link = New-ITGlueAccessReportLink -Url $_.ITGlueUrl -Label $label
            if ($link -eq 'Not available') { ConvertTo-ITGlueAccessHtml $label } else { $link }
        })
        [void]$html.AppendLine("<tr><td>$($assignment.Kind)</td><td>$(ConvertTo-ITGlueAccessHtml $assignment.Label)</td><td>$($items -join '<br>')</td></tr>")
    }
    [void]$html.AppendLine('</tbody></table><h2>ITGlue users</h2><table><thead><tr><th>User</th><th>Role</th><th>All organizations</th><th>Groups</th></tr></thead><tbody>')
    foreach ($user in $Directory.Users) {
        $label = Get-ITGlueAccessPrincipalLabel -Principal $user -Kind User -Lookup $users
        $allOrgs = if ($null -eq $user.AllOrganizations) { 'Unavailable' } elseif ($user.AllOrganizations) { 'Yes' } else { 'No' }
        $role = [string]$user.Role
        if ($role -match '^(Admin|Administrator)$') { $role += ' (global ITGlue access)' }
        $memberships = @($Directory.Groups | Where-Object { $_.UserIds -contains $user.Id } | ForEach-Object { ConvertTo-ITGlueAccessHtml (Get-ITGlueAccessPrincipalLabel -Principal $_ -Kind Group -Lookup $groups) })
        [void]$html.AppendLine("<tr><td>$(ConvertTo-ITGlueAccessHtml $label)</td><td>$(ConvertTo-ITGlueAccessHtml $role)</td><td>$allOrgs</td><td>$($memberships -join '<br>')</td></tr>")
    }
    [void]$html.AppendLine('</tbody></table><h2>ITGlue groups and organization access</h2><p>Organization scopes are the group relationships returned by ITGlue. Users with all-organizations enabled and administrators can have broader access. Direct organization grants and inherited restrictions may require separate review.</p><table><thead><tr><th>Group</th><th>Members</th><th>Organizations</th></tr></thead><tbody>')
    foreach ($group in $Directory.Groups) {
        $label = Get-ITGlueAccessPrincipalLabel -Principal $group -Kind Group -Lookup $groups
        $members = @($group.UserIds | ForEach-Object { ConvertTo-ITGlueAccessHtml (Get-ITGlueAccessPrincipalLabel -Principal ([pscustomobject]@{Id=$_;Name=''}) -Kind User -Lookup $users) })
        $orgs = @($group.OrganizationIds | ForEach-Object {
            $name = if ($organizations.ContainsKey([string]$_)) { $organizations[[string]$_].Name } else { 'Unresolved organization' }
            ConvertTo-ITGlueAccessHtml "$name (ID $_)"
        })
        $memberText = if (-not $group.UsersAvailable) { 'Unavailable' } elseif ($members.Count -eq 0) { 'No explicit members' } else { $members -join '<br>' }
        $orgText = if (-not $group.OrganizationsAvailable) { 'Unavailable' } elseif ($orgs.Count -eq 0) { 'No explicit organization entries' } else { $orgs -join '<br>' }
        [void]$html.AppendLine("<tr><td>$(ConvertTo-ITGlueAccessHtml $label)</td><td>$memberText</td><td>$orgText</td></tr>")
    }
    [void]$html.AppendLine('</tbody></table>')
    if ($unknown.Count -gt 0) {
        [void]$html.AppendLine('<h2>Items with unavailable restriction status</h2><table><thead><tr><th>Company</th><th>Item type</th><th>Item</th><th>ITGlue ID</th></tr></thead><tbody>')
        foreach ($row in $unknown) { [void]$html.AppendLine("<tr><td>$(ConvertTo-ITGlueAccessHtml $row.CompanyName)</td><td>$(ConvertTo-ITGlueAccessHtml $row.ItemType)</td><td>$(ConvertTo-ITGlueAccessHtml $row.ItemName)</td><td>$(ConvertTo-ITGlueAccessHtml $row.ITGlueID)</td></tr>") }
        [void]$html.AppendLine('</tbody></table>')
    }
    return $html.ToString()
}
