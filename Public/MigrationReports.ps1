# Shared local exports and Hudu publication for the migration's wrap-up reports.
function Get-MigrationReportProperty {
    param([AllowNull()]$InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject[$Name] }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
}

function Export-MigrationReportCsv {
    param([object[]]$Rows, [string[]]$Columns, [string]$Path)
    $csvRows = @(
        foreach ($row in $Rows) {
            $values = [ordered]@{}
            foreach ($column in $Columns) {
                $value = Get-MigrationReportProperty $row $column
                $text = if ($null -eq $value) { '' }
                    elseif ($value -is [string] -or $value -is [ValueType]) { [string]$value }
                    else { ConvertTo-Json -InputObject $value -Depth 10 -Compress }
                # These are report values, never spreadsheet formulas.
                if ($text -match '^[=+@\-\t\r\n]') { $text = "'$text" }
                $values[$column] = $text
            }
            [pscustomobject]$values
        }
    )
    if ($csvRows.Count -gt 0) {
        $csvRows | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding utf8BOM
    } else {
        $empty = [ordered]@{}
        foreach ($column in $Columns) { $empty[$column] = '' }
        # An empty report still needs a CSV with the same column headings.
        ([pscustomobject]$empty | ConvertTo-Csv -NoTypeInformation)[0] | Set-Content -LiteralPath $Path -Encoding utf8BOM
    }
}

function Get-MigrationReportArticle {
    param([AllowNull()]$Response)
    foreach ($entry in $Response) {
        (Get-MigrationReportProperty $entry 'articles') ?? (Get-MigrationReportProperty $entry 'article') ?? $entry
    }
}

function Resolve-MigrationReportUrl {
    param([string]$Url, [string]$BaseUrl)
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    if ($Url -notmatch '^[a-z][a-z0-9+.-]*:' -and $BaseUrl) { $Url = "$($BaseUrl.TrimEnd('/'))/$($Url.TrimStart('/'))" }
    $parsed = $null
    if ([uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$parsed) -and $parsed.Scheme -in 'http', 'https') { return $Url }
    return ''
}

function New-MigrationReportNavigationHtml {
    param([object[]]$Reports, $CurrentReport, [switch]$Local, [switch]$CsvAttached)
    $html = [System.Text.StringBuilder]::new()
    [void]$html.AppendLine('<!-- migration-report-navigation -->')
    [void]$html.AppendLine('<nav aria-label="Migration reports">')
    $links = @(
        foreach ($report in $Reports) {
            if ($report.HtmlPath -eq $CurrentReport.HtmlPath) { continue }
            $url = if ($Local) { [IO.Path]::GetFileName($report.HtmlPath) } else { $report.Url }
            if (-not $url) { continue }
            '<li><a href="{0}">{1}</a></li>' -f [System.Net.WebUtility]::HtmlEncode($url), [System.Net.WebUtility]::HtmlEncode($report.Title)
        }
    )
    if ($links.Count -gt 0) {
        [void]$html.AppendLine('<p><strong>Related migration reports</strong></p><ul>')
        [void]$html.AppendLine(($links -join [Environment]::NewLine))
        [void]$html.AppendLine('</ul>')
    }
    if ($Local) {
        [void]$html.AppendLine(('<p><a href="{0}">Download companion CSV</a></p>' -f [System.Net.WebUtility]::HtmlEncode([IO.Path]::GetFileName($CurrentReport.CsvPath))))
        if ($CurrentReport.Url) {
            [void]$html.AppendLine(('<p><a href="{0}">View this report in Hudu</a></p>' -f [System.Net.WebUtility]::HtmlEncode($CurrentReport.Url)))
        }
    } elseif ($CsvAttached) {
        [void]$html.AppendLine('<p>A companion CSV is attached to this article in Related Files.</p>')
    }
    [void]$html.AppendLine('</nav>')
    [void]$html.AppendLine('<!-- /migration-report-navigation -->')
    return $html.ToString()
}

function Add-MigrationReportNavigationHtml {
    param([string]$Html, [string]$Navigation)
    $Html = [regex]::Replace($Html, '(?s)<!-- migration-report-navigation -->.*?<!-- /migration-report-navigation -->\s*', '')
    $heading = [regex]::Match($Html, '(?is)<h1\b[^>]*>.*?</h1>')
    if ($heading.Success) { return $Html.Insert($heading.Index + $heading.Length, [Environment]::NewLine + $Navigation) }
    return $Navigation + $Html
}

function Publish-HuduMigrationReportSet {
    [CmdletBinding()]
    param([object[]]$Reports, [string]$HuduBaseUrl, [switch]$LocalOnly)

    $prepared = @(
        foreach ($report in $Reports) {
            [pscustomobject]@{
                Title=$report.Title; HtmlPath=$report.HtmlPath; CsvPath=$report.CsvPath
                Html=(Get-Content -LiteralPath $report.HtmlPath -Raw -ErrorAction Stop)
                Article=$null; Url=''
            }
        }
    )
    # Reserve every destination before writing any final report with cross-links.
    if (-not $LocalOnly) {
        foreach ($report in $prepared) {
            try {
                $report.Article = Get-MigrationReportArticle (Get-HuduArticles -Name $report.Title -ErrorAction Stop) |
                    Where-Object { (Get-MigrationReportProperty $_ 'name') -eq $report.Title -and -not (Get-MigrationReportProperty $_ 'company_id') } |
                    Select-Object -First 1
                if (-not $report.Article) {
                    $placeholder = '<h1>{0}</h1><p>This migration report is being prepared.</p>' -f [System.Net.WebUtility]::HtmlEncode($report.Title)
                    $report.Article = Get-MigrationReportArticle (New-HuduArticle -Name $report.Title -Content $placeholder -ErrorAction Stop) | Select-Object -First 1
                }
                if (-not (Get-MigrationReportProperty $report.Article 'id')) { throw 'Hudu returned no report article ID.' }
                if (-not (Get-MigrationReportProperty $report.Article 'url')) {
                    $refreshed = Get-MigrationReportArticle (Get-HuduArticles -Id $report.Article.id -ErrorAction Stop) | Select-Object -First 1
                    if ($refreshed) { $report.Article = $refreshed }
                }
                $report.Url = Resolve-MigrationReportUrl -Url (Get-MigrationReportProperty $report.Article 'url') -BaseUrl $HuduBaseUrl
                if (-not $report.Url) { Write-Warning "Hudu returned no usable URL for $($report.Title); links to that article are unavailable." }
            } catch {
                $report.Article = $null
                Write-Warning "Could not reserve the Hudu report '$($report.Title)'. Local HTML and CSV files are available. $($_.Exception.Message)"
            }
        }
    }

    foreach ($report in $prepared) {
        $navigation = New-MigrationReportNavigationHtml -Reports $prepared -CurrentReport $report -Local
        Add-MigrationReportNavigationHtml -Html $report.Html -Navigation $navigation | Set-Content -LiteralPath $report.HtmlPath -Encoding utf8
    }
    if ($LocalOnly -or @($prepared | Where-Object Article).Count -eq 0) { return }

    $existingUploads = @()
    try {
        $existingUploads = @(foreach ($response in (Get-HuduUploads -ErrorAction Stop)) {
            (Get-MigrationReportProperty $response 'uploads') ?? (Get-MigrationReportProperty $response 'upload') ?? $response
        })
    } catch {
        Write-Warning "Could not list existing report CSV attachments; older copies may remain after this run. $($_.Exception.Message)"
    }
    foreach ($report in $prepared) {
        if (-not $report.Article) { continue }
        $upload = $null
        try {
            # Upload the current CSV before removing any previous copy. The normal
            # attachment helper skips by filename and would retain stale reports.
            $response = New-HuduUpload -FilePath $report.CsvPath -uploadable_id $report.Article.id -uploadable_type 'Article' -ErrorAction Stop
            $upload = (Get-MigrationReportProperty $response 'upload') ?? $response
            if (-not (Get-MigrationReportProperty $upload 'id')) { throw 'Hudu returned no CSV upload ID.' }
        } catch {
            $upload = $null
            Write-Warning "Could not attach the CSV to '$($report.Title)'. The local CSV is available. $($_.Exception.Message)"
        }
        try {
            $navigation = New-MigrationReportNavigationHtml -Reports $prepared -CurrentReport $report -CsvAttached:($null -ne $upload)
            $content = Add-MigrationReportNavigationHtml -Html $report.Html -Navigation $navigation
            # Hudu articles take a body fragment; retain the complete local page.
            $body = [regex]::Match($content, '(?is)<body\b[^>]*>(.*?)</body>')
            if ($body.Success) { $content = $body.Groups[1].Value }
            $null = Set-HuduArticle -Id $report.Article.id -Name $report.Title -Content $content -ErrorAction Stop
            Write-Host "Created or updated Hudu report: $($report.Title) ($($report.Url))" -ForegroundColor Cyan
        } catch {
            Write-Warning "Could not update the Hudu report '$($report.Title)'. Local HTML and CSV files are available. $($_.Exception.Message)"
            continue
        }
        if ($upload) {
            $fileName = [IO.Path]::GetFileName($report.CsvPath)
            foreach ($old in $existingUploads) {
                if ((Get-MigrationReportProperty $old 'uploadable_type') -eq 'Article' -and
                    (Get-MigrationReportProperty $old 'uploadable_id') -eq $report.Article.id -and
                    (Get-MigrationReportProperty $old 'name') -eq $fileName -and
                    (Get-MigrationReportProperty $old 'id') -and $old.id -ne $upload.id) {
                    try { $null = Remove-HuduUpload -Id $old.id -Confirm:$false -ErrorAction Stop }
                    catch { Write-Warning "Could not remove the previous CSV attachment from '$($report.Title)'. $($_.Exception.Message)" }
                }
            }
        }
    }
}
