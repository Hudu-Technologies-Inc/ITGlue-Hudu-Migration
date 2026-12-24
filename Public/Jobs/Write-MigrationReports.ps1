[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MigrationLogsPath,
    [string]$HuduBaseUrl,
    [System.Collections.ArrayList]$ManualActions,
    [string]$Summary,
    [switch]$IncludePublicArticles,
    [switch]$LocalOnly
)

. "$PSScriptRoot\..\MigrationReports.ps1"
if (-not (Get-Command Format-ManualActionsReport -ErrorAction Ignore)) { . "$PSScriptRoot\..\Normalize-String.ps1" }

Format-ManualActionsReport -ManualActions $ManualActions -OutputPath (Join-Path $MigrationLogsPath 'ManualActions.html') -Summary $Summary -HuduBaseUrl $HuduBaseUrl
$manualReportRows = @(
    foreach ($action in $ManualActions) {
        if ($null -eq $action) { continue }
        [pscustomobject]@{
            Document_Name=(Get-MigrationReportProperty $action 'Document_Name')
            Company_Name=(Get-MigrationReportProperty $action 'Company_Name')
            Type=((Get-MigrationReportProperty $action 'Type') ?? (Get-MigrationReportProperty $action 'Asset_Type'))
            HuduID=(Get-MigrationReportProperty $action 'HuduID')
            Field_Name=(Get-MigrationReportProperty $action 'Field_Name')
            Notes=((Get-MigrationReportProperty $action 'Notes') ?? (Get-MigrationReportProperty $action 'Problem'))
            Action=((Get-MigrationReportProperty $action 'Action') ?? (Get-MigrationReportProperty $action 'Actions'))
            Data=(Get-MigrationReportProperty $action 'Data')
            Hudu_URL=(Resolve-MigrationReportUrl -Url (Get-MigrationReportProperty $action 'Hudu_URL') -BaseUrl $HuduBaseUrl)
            ITG_URL=(Get-MigrationReportProperty $action 'ITG_URL')
        }
    }
)
Export-MigrationReportCsv -Rows $manualReportRows -Columns @('Document_Name', 'Company_Name', 'Type', 'HuduID', 'Field_Name', 'Notes', 'Action', 'Data', 'Hudu_URL', 'ITG_URL') -Path (Join-Path $MigrationLogsPath 'ManualActions.csv')
$migrationReports = @(
    [pscustomobject]@{ Title='Manual Actions Required Report'; HtmlPath=(Join-Path $MigrationLogsPath 'ManualActions.html'); CsvPath=(Join-Path $MigrationLogsPath 'ManualActions.csv') }
    [pscustomobject]@{ Title='ITGlue Access Restrictions Report'; HtmlPath=(Join-Path $MigrationLogsPath 'ITGlueAccessReport.html'); CsvPath=(Join-Path $MigrationLogsPath 'ITGlueAccessReport.csv') }
    if ($IncludePublicArticles) {
        [pscustomobject]@{ Title='Public ITGlue Articles Report'; HtmlPath=(Join-Path $MigrationLogsPath 'PublicITGlueArticlesReport.html'); CsvPath=(Join-Path $MigrationLogsPath 'PublicITGlueArticlesReport.csv') }
    }
)
Publish-HuduMigrationReportSet -Reports $migrationReports -HuduBaseUrl $HuduBaseUrl -LocalOnly:$LocalOnly
