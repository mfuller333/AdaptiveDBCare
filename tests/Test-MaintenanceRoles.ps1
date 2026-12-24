[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string] $ServerInstance
)

$ErrorActionPreference = 'Stop'
$databaseName = 'AdaptiveDBCare_AG_' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$procedurePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\usp_UpdateStatisticsIfChanged.sql'))
$indexPath = Join-Path $PSScriptRoot '..\usp_RebuildIndexesIfBloated.sql'
$target = "A_${databaseName}_Target"
$created = @()

if (-not (Get-Command sqlcmd -ErrorAction SilentlyContinue)) {
    throw 'sqlcmd is required for this SQL Server integration test.'
}

function Invoke-TestSql {
    param(
        [Parameter(Mandatory = $true)] [string] $Database,
        [string] $Query,
        [string] $InputFile
    )

    $arguments = @('-S', $ServerInstance, '-E', '-b', '-l', '10', '-t', '120', '-d', $Database)
    if ($InputFile) {
        $arguments += @('-i', $InputFile)
    }
    else {
        $arguments += @('-Q', $Query)
    }

    $result = & sqlcmd @arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "SQL integration step failed: $($result -join [Environment]::NewLine)"
    }
}

try {
    foreach ($db in @($databaseName, $target)) {
        Invoke-TestSql -Database master -Query "CREATE DATABASE [$db];"
        $created += $db
        # Keep the read-only fixture open across separate sqlcmd sessions on Express.
        Invoke-TestSql -Database master -Query "ALTER DATABASE [$db] SET AUTO_CLOSE OFF;"
        Invoke-TestSql -Database $db -Query @"
CREATE TABLE dbo.Probe (Id int NOT NULL, Value int NOT NULL, Pad char(600) NOT NULL);
INSERT dbo.Probe SELECT TOP (18000) ROW_NUMBER() OVER (ORDER BY a.object_id,b.object_id), 1, 'x'
FROM sys.all_objects a CROSS JOIN sys.all_objects b;
-- Stay below the guarded 55 percent threshold even before ghost cleanup.
CREATE UNIQUE CLUSTERED INDEX IX_Probe ON dbo.Probe(Id) WITH (FILLFACTOR = 45);
CREATE STATISTICS S_Value ON dbo.Probe(Value) WITH FULLSCAN;
DELETE dbo.Probe WHERE Id % 2 = 0;
"@
    }
    foreach ($file in @($procedurePath, $indexPath)) {
        Invoke-TestSql -Database $databaseName -InputFile $file
        Invoke-TestSql -Database $databaseName -InputFile $file
    }
    Invoke-TestSql -Database $databaseName -Query @"
EXEC DBA.usp_RebuildIndexesIfBloated @TargetDatabases=N'$databaseName', @Help=1;
EXEC DBA.usp_UpdateStatisticsIfChanged @Help=1;
EXEC DBA.usp_RebuildIndexesIfBloated @TargetDatabases=N'$databaseName', @LogDatabase=N'$databaseName',
    @MinPageDensityPct=70, @MinPageCount=1000, @MinAvgFragmentSizePages=NULL,
    @UseExistingFillFactor=1, @MaxDOP=1, @MaxRuntimeMinutes=15, @WhatIf=1;
"@
    Invoke-TestSql -Database $databaseName -Query @"
EXEC DBA.usp_RebuildIndexesIfBloated @TargetDatabases=N'$databaseName', @LogDatabase=N'$databaseName',
    @MinAvgFragmentSizePages=8, @MaxDOP=1, @MaxRuntimeMinutes=15, @WhatIf=1;
SELECT log_id, run_utc, schema_name, table_name, index_name, partition_number, page_count,
       page_density_pct, fragmentation_pct, avg_fragment_size_pages, candidate_reason,
       source_fill_factor, fill_factor_guard_applied, [action], cmd
FROM DBA.IndexBloatRebuildLog WHERE database_name = DB_NAME();
IF (SELECT COUNT(*) FROM DBA.IndexBloatRebuildLog WHERE index_name='IX_Probe'
    AND [action]='DRYRUN' AND candidate_reason='DENSITY') <> 2 THROW 51100, 'Density previews failed.', 1;
EXEC DBA.usp_UpdateStatisticsIfChanged @TargetDatabases=N'$databaseName',
    @ChangeThresholdPercent=20, @SampleMode='DEFAULT', @WhatIf=1;
SELECT run_id, schema_name, table_name, stats_name, stats_id, [rows], modification_counter,
       change_pct, last_updated, [action], [status], cmd
FROM DBA.UpdateStatsLog WHERE database_name = DB_NAME();
IF NOT EXISTS (SELECT 1 FROM DBA.UpdateStatsLog WHERE stats_name='S_Value' AND [action]='DRYRUN'
    AND [status]='SKIPPED' AND change_pct >= 20) THROW 51101, 'Statistics preview failed.', 1;
BEGIN TRY
    EXEC DBA.usp_UpdateStatisticsIfChanged @TargetDatabases=N'$target', @LogDatabase=N'$target', @ChangeScope='ALL_CHANGES';
    THROW 51102, 'Unexpected log destination accepted.', 1;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() <> 51011 THROW;
END CATCH;
"@
    Invoke-TestSql -Database master -Query "ALTER DATABASE [$target] SET READ_ONLY;"
    Invoke-TestSql -Database $databaseName -Query @"
IF NOT EXISTS (SELECT 1 FROM sys.databases WHERE name=N'$target' AND is_read_only=1)
    THROW 51111, 'Read-only fixture did not retain its state.', 1;
EXEC DBA.usp_UpdateStatisticsIfChanged @TargetDatabases=N'$target,$databaseName', @ChangeScope='ALL_CHANGES', @WhatIf=1;
IF EXISTS (SELECT 1 FROM DBA.UpdateStatsLog WHERE database_name=N'$target')
    THROW 51103, 'Read-only target included.', 1;
IF (SELECT COUNT(DISTINCT run_id) FROM DBA.UpdateStatsLog) <> 2 THROW 51104, 'Writable target skipped.', 1;
"@
    Invoke-TestSql -Database master -Query "ALTER DATABASE [$target] SET READ_WRITE;"
    # Substitute role inputs in the disposable view only. Keep the installed decision logic.
    Invoke-TestSql -Database $databaseName -Query @"
CREATE TABLE dbo.RoleInput (replica_id uniqueidentifier NULL, group_database_id uniqueidentifier NULL, is_primary bit NULL);
INSERT dbo.RoleInput VALUES (NEWID(),NEWID(),0);
DECLARE @view nvarchar(max) = OBJECT_DEFINITION(OBJECT_ID('DBA.WritableStatisticsDatabases'));
SET @view = REPLACE(@view,'CREATE VIEW','ALTER VIEW');
SET @view = REPLACE(@view,'FROM sys.databases AS d','FROM sys.databases AS d CROSS JOIN dbo.RoleInput AS r');
SET @view = REPLACE(@view,'d.replica_id','r.replica_id');
SET @view = REPLACE(@view,'d.group_database_id','r.group_database_id');
SET @view = REPLACE(@view,'sys.fn_hadr_is_primary_replica(d.name)',
    'CASE WHEN d.name = N''$target'' THEN r.is_primary ELSE 1 END');
EXEC sys.sp_executesql @view;
EXEC DBA.usp_UpdateStatisticsIfChanged @TargetDatabases=N'$target', @ChangeScope='ALL_CHANGES', @WhatIf=0;
UPDATE dbo.RoleInput SET is_primary=NULL;
EXEC DBA.usp_UpdateStatisticsIfChanged @TargetDatabases=N'$target', @ChangeScope='ALL_CHANGES', @WhatIf=0;
IF EXISTS (SELECT 1 FROM DBA.UpdateStatsLog WHERE database_name=N'$target')
    THROW 51105, 'Secondary or unknown role admitted.', 1;
UPDATE dbo.RoleInput SET is_primary=1;
EXEC('CREATE TRIGGER DBA.LoseRole ON DBA.UpdateStatsLog AFTER INSERT AS UPDATE dbo.RoleInput SET is_primary=0;');
EXEC DBA.usp_UpdateStatisticsIfChanged @TargetDatabases=N'$target,$databaseName', @ChangeScope='ALL_CHANGES', @WhatIf=0;
IF (SELECT COUNT(*) FROM DBA.UpdateStatsLog WHERE database_name=N'$target' AND [status]='SKIPPED'
    AND [action]='UPDATE' AND error_message IS NOT NULL) < 2 THROW 51106, 'Queued commands were not skipped.', 1;
IF EXISTS (SELECT 1 FROM DBA.UpdateStatsLog WHERE [status] IN ('PENDING','FAILED'))
    OR NOT EXISTS (SELECT 1 FROM DBA.UpdateStatsLog WHERE database_name=N'$databaseName' AND [status]='SUCCESS')
    THROW 51107, 'Unexpected execution outcome.', 1;
DROP TRIGGER DBA.LoseRole;
UPDATE dbo.RoleInput SET is_primary=1;
EXEC DBA.usp_UpdateStatisticsIfChanged @TargetDatabases=N'$target', @ChangeScope='ALL_CHANGES', @WhatIf=0;
IF NOT EXISTS (SELECT 1 FROM DBA.UpdateStatsLog WHERE database_name=N'$target' AND [status]='SUCCESS')
    THROW 51108, 'Primary did not update.', 1;
EXEC DBA.usp_RebuildIndexesIfBloated @TargetDatabases=N'$target', @LogDatabase=N'$databaseName',
    @Online=0, @MaxDOP=1, @WhatIf=0;
IF NOT EXISTS (SELECT 1 FROM DBA.IndexBloatRebuildLog WHERE database_name=N'$target' AND [status]='SUCCESS')
    THROW 51109, 'Rebuild failed.', 1;
"@
    Invoke-TestSql -Database $databaseName -InputFile $procedurePath
    Invoke-TestSql -Database master -Query "ALTER DATABASE [$databaseName] SET READ_ONLY;"
    Invoke-TestSql -Database $databaseName -Query @"
BEGIN TRY
    EXEC DBA.usp_UpdateStatisticsIfChanged @TargetDatabases=N'$target', @ChangeScope='ALL_CHANGES';
    THROW 51110, 'Read-only log accepted.', 1;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() <> 51012 THROW;
END CATCH;
"@
    Write-Output 'PASS: maintenance previews, execution, read-only databases and simulated AG roles'
}
finally {
    foreach ($db in $created) {
        Invoke-TestSql -Database master -Query @"
IF DB_ID(N'$db') IS NOT NULL
BEGIN
    ALTER DATABASE [$db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [$db];
END;
"@
    }
}
