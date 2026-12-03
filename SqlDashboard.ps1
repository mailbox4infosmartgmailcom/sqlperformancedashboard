[CmdletBinding()]
param(
    [string]$Server = 'localhost',
    [string]$OutputPath = (Join-Path (Get-Location) 'sql-dashboard.html'),
    [ValidateRange(5, 3600)]
    [int]$RefreshSeconds = 30,
    [PSCredential]$Credential
)

$connectionString = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
$connectionString['Data Source'] = $Server
$connectionString['Initial Catalog'] = 'master'
$connectionString['Application Name'] = 'SQL Server Performance Dashboard'
$connectionString['Connect Timeout'] = 15

if ($Credential) {
    $connectionString['Integrated Security'] = $false
    $connectionString['User ID'] = $Credential.UserName
    $connectionString['Password'] = $Credential.GetNetworkCredential().Password
} else {
    $connectionString['Integrated Security'] = $true
}

$queries = [ordered]@{
    Overview = @'
SELECT
    @@SERVERNAME AS ServerName,
    CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)) AS ProductVersion,
    CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS Edition,
    DATEDIFF(MINUTE, si.sqlserver_start_time, GETDATE()) AS UptimeMinutes,
    (SELECT COUNT_BIG(*) FROM sys.dm_exec_sessions WHERE is_user_process = 1) AS UserSessions,
    (SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE session_id <> @@SPID) AS ActiveRequests,
    (SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0) AS BlockedRequests,
    (SELECT SUM(runnable_tasks_count)
       FROM sys.dm_os_schedulers
       WHERE status = N'VISIBLE ONLINE') AS RunnableTasks,
    pm.physical_memory_in_use_kb / 1024 AS SqlMemoryMB,
    sm.total_physical_memory_kb / 1024 AS HostMemoryMB,
    sm.available_physical_memory_kb / 1024 AS AvailableHostMemoryMB,
    CAST(
        100.0 * (sm.total_physical_memory_kb - sm.available_physical_memory_kb)
        / NULLIF(sm.total_physical_memory_kb, 0) AS decimal(5,1)
    ) AS HostMemoryUsedPercent
FROM sys.dm_os_sys_info AS si
CROSS JOIN sys.dm_os_process_memory AS pm
CROSS JOIN sys.dm_os_sys_memory AS sm;
'@

    Cpu = @'
SELECT TOP (1)
    ring.EventData.value(
        '(./Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'int'
    )
        AS SqlCpuPercent,
    ring.EventData.value(
        '(./Record/SchedulerMonitorEvent/SystemHealth/SystemIdle)[1]', 'int'
    )
        AS SystemIdlePercent,
    100 - ring.EventData.value(
        '(./Record/SchedulerMonitorEvent/SystemHealth/SystemIdle)[1]', 'int'
    )
        AS SystemCpuPercent
FROM sys.dm_os_ring_buffers AS rb
CROSS APPLY (VALUES (CONVERT(xml, rb.record))) AS ring(EventData)
WHERE rb.ring_buffer_type = N'RING_BUFFER_SCHEDULER_MONITOR'
  AND ring.EventData.exist('/Record/SchedulerMonitorEvent/SystemHealth') = 1
ORDER BY rb.[timestamp] DESC;
'@

    Requests = @'
SELECT TOP (25)
    r.session_id AS SessionId,
    s.login_name AS Login,
    s.host_name AS Host,
    DB_NAME(r.database_id) AS DatabaseName,
    r.status AS Status,
    r.command AS Command,
    r.total_elapsed_time / 1000.0 AS ElapsedSeconds,
    r.cpu_time AS CpuMilliseconds,
    r.logical_reads AS LogicalReads,
    r.reads AS Reads,
    r.writes AS Writes,
    r.wait_type AS WaitType,
    r.blocking_session_id AS BlockingSessionId,
    LEFT(REPLACE(REPLACE(st.text, CHAR(13), N' '), CHAR(10), N' '), 2000) AS SqlText
FROM sys.dm_exec_requests AS r
LEFT JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS st
WHERE r.session_id <> @@SPID
ORDER BY r.total_elapsed_time DESC;
'@

    Waits = @'
SELECT TOP (15)
    wait_type AS WaitType,
    waiting_tasks_count AS WaitingTasks,
    wait_time_ms / 1000.0 AS WaitSeconds,
    signal_wait_time_ms / 1000.0 AS SignalWaitSeconds
FROM sys.dm_os_wait_stats
WHERE wait_type NOT IN (
    N'SLEEP_TASK', N'BROKER_TASK_STOP', N'LAZYWRITER_SLEEP',
    N'RESOURCE_QUEUE', N'XE_TIMER_EVENT', N'XE_DISPATCHER_WAIT',
    N'LOGMGR_QUEUE', N'CHECKPOINT_QUEUE', N'WAITFOR',
    N'BROKER_TO_FLUSH', N'BROKER_EVENTHANDLER',
    N'FT_IFTS_SCHEDULER_IDLE_WAIT', N'DIRTY_PAGE_POLL',
    N'SP_SERVER_DIAGNOSTICS_SLEEP', N'HADR_FILESTREAM_IOMGR_IOCOMPLETION'
)
ORDER BY wait_time_ms DESC;
'@

    DatabaseStorage = @'
SELECT
    d.name AS DatabaseName,
    d.state_desc AS State,
    CAST(SUM(CASE WHEN mf.type = 0 THEN mf.size ELSE 0 END) * 8.0 / 1024 AS decimal(18,1))
        AS DataSizeMB,
    CAST(SUM(CASE WHEN mf.type = 1 THEN mf.size ELSE 0 END) * 8.0 / 1024 AS decimal(18,1))
        AS LogSizeMB
FROM sys.databases AS d
LEFT JOIN sys.master_files AS mf ON mf.database_id = d.database_id
GROUP BY d.name, d.state_desc
ORDER BY SUM(mf.size) DESC;
'@

    BackupRecency = @'
WITH BackupTimes AS (
    SELECT
        d.name AS DatabaseName,
        d.recovery_model_desc AS RecoveryModel,
        MAX(CASE WHEN b.type = 'D' THEN b.backup_finish_date END) AS LastFullBackup,
        MAX(CASE WHEN b.type = 'I' THEN b.backup_finish_date END) AS LastDifferentialBackup,
        MAX(CASE WHEN b.type = 'L' THEN b.backup_finish_date END) AS LastLogBackup
    FROM sys.databases AS d
    LEFT JOIN sys.database_recovery_status AS drs
      ON drs.database_id = d.database_id
    LEFT JOIN msdb.dbo.backupset AS b
      ON b.database_name = d.name AND b.database_guid = drs.database_guid
    WHERE d.name <> N'tempdb'
    GROUP BY d.name, d.recovery_model_desc
)
SELECT
    DatabaseName,
    RecoveryModel,
    COALESCE(CONVERT(nvarchar(19), LastFullBackup, 120), N'Never') AS LastFullBackup,
    CAST(DATEDIFF(MINUTE, LastFullBackup, GETDATE()) / 60.0 AS decimal(18,1))
        AS FullBackupAgeHours,
    COALESCE(CONVERT(nvarchar(19), LastDifferentialBackup, 120), N'Never')
        AS LastDifferentialBackup,
    CAST(DATEDIFF(MINUTE, LastDifferentialBackup, GETDATE()) / 60.0 AS decimal(18,1))
        AS DifferentialBackupAgeHours,
    CASE WHEN RecoveryModel = N'SIMPLE' THEN N'N/A'
         ELSE COALESCE(CONVERT(nvarchar(19), LastLogBackup, 120), N'Never')
    END AS LastLogBackup,
    CASE WHEN RecoveryModel = N'SIMPLE' THEN NULL
         ELSE CAST(DATEDIFF(MINUTE, LastLogBackup, GETDATE()) / 60.0 AS decimal(18,1))
    END AS LogBackupAgeHours
FROM BackupTimes
ORDER BY DatabaseName;
'@

    LogUsage = @'
CREATE TABLE #LogSpace (
    [Database Name] sysname,
    [Log Size (MB)] float,
    [Log Space Used (%)] float,
    [Status] int
);

INSERT INTO #LogSpace
EXEC ('DBCC SQLPERF(LOGSPACE)');

SELECT
    ls.[Database Name] AS DatabaseName,
    CAST(ls.[Log Size (MB)] AS decimal(18,1)) AS LogSizeMB,
    CAST(ls.[Log Space Used (%)] AS decimal(5,1)) AS LogUsedPercent,
    d.log_reuse_wait_desc AS LogReuseWait
FROM #LogSpace AS ls
LEFT JOIN sys.databases AS d ON d.name = ls.[Database Name]
ORDER BY ls.[Log Space Used (%)] DESC;
'@

    TempDbUsage = @'
SELECT
    f.name AS FileName,
    CAST(f.size * 8.0 / 1024 AS decimal(18,1)) AS FileSizeMB,
    CAST(COALESCE(u.unallocated_extent_page_count, 0) * 8.0 / 1024 AS decimal(18,1))
        AS FreeSpaceMB,
    CAST(COALESCE(u.user_object_reserved_page_count, 0) * 8.0 / 1024 AS decimal(18,1))
        AS UserObjectsMB,
    CAST(COALESCE(u.internal_object_reserved_page_count, 0) * 8.0 / 1024 AS decimal(18,1))
        AS InternalObjectsMB,
    CAST(COALESCE(u.version_store_reserved_page_count, 0) * 8.0 / 1024 AS decimal(18,1))
        AS VersionStoreMB
FROM tempdb.sys.database_files AS f
LEFT JOIN tempdb.sys.dm_db_file_space_usage AS u ON u.file_id = f.file_id
WHERE f.type = 0
ORDER BY f.file_id;
'@

    FileIo = @'
SELECT TOP (20)
    DB_NAME(mf.database_id) AS DatabaseName,
    mf.name AS FileName,
    mf.type_desc AS FileType,
    vfs.num_of_reads AS Reads,
    CAST(vfs.io_stall_read_ms / NULLIF(vfs.num_of_reads, 0) AS decimal(18,1))
        AS AvgReadLatencyMs,
    vfs.num_of_writes AS Writes,
    CAST(vfs.io_stall_write_ms / NULLIF(vfs.num_of_writes, 0) AS decimal(18,1))
        AS AvgWriteLatencyMs,
    vfs.io_stall AS TotalStallMs
FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
JOIN sys.master_files AS mf
  ON mf.database_id = vfs.database_id AND mf.file_id = vfs.file_id
ORDER BY vfs.io_stall DESC;
'@

    TopCachedQueries = @'
SELECT TOP (15)
    qs.execution_count AS Executions,
    CAST(qs.total_worker_time / 1000.0 AS decimal(18,1)) AS TotalCpuMs,
    CAST(qs.total_elapsed_time / 1000.0 AS decimal(18,1)) AS TotalElapsedMs,
    qs.total_logical_reads AS LogicalReads,
    LEFT(REPLACE(REPLACE(st.text, CHAR(13), N' '), CHAR(10), N' '), 2000) AS SqlText
FROM sys.dm_exec_query_stats AS qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st
ORDER BY qs.total_worker_time DESC;
'@
}

function Invoke-SqlQuery {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$Query
    )

    $command = $Connection.CreateCommand()
    $command.CommandText = $Query
    $command.CommandTimeout = 30
    $reader = $null
    $rows = [System.Collections.Generic.List[object]]::new()

    try {
        $reader = $command.ExecuteReader()
        while ($reader.Read()) {
            $item = [ordered]@{}
            for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                $item[$reader.GetName($i)] = if ($reader.IsDBNull($i)) {
                    $null
                } else {
                    $reader.GetValue($i)
                }
            }
            $rows.Add([pscustomobject]$item)
        }
    } finally {
        if ($reader) { $reader.Dispose() }
        $command.Dispose()
    }

    return $rows.ToArray()
}

function ConvertTo-HtmlText {
    param([object]$Value)

    if ($null -eq $Value) { return '' }
    return [System.Net.WebUtility]::HtmlEncode(
        [Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)
    )
}

function New-HtmlTable {
    param(
        [object[]]$Rows,
        [string[]]$Columns
    )

    $builder = [System.Text.StringBuilder]::new()
    [void]$builder.AppendLine('<div class="table-wrap"><table><thead><tr>')
    foreach ($column in $Columns) {
        [void]$builder.AppendLine("<th>$(ConvertTo-HtmlText $column)</th>")
    }
    [void]$builder.AppendLine('</tr></thead><tbody>')

    if (!$Rows -or $Rows.Count -eq 0) {
        [void]$builder.AppendLine(
            "<tr><td colspan='$($Columns.Count)' class='empty'>No rows returned</td></tr>"
        )
    } else {
        foreach ($row in $Rows) {
            [void]$builder.AppendLine('<tr>')
            foreach ($column in $Columns) {
                $value = $row.PSObject.Properties[$column].Value
                [void]$builder.AppendLine("<td>$(ConvertTo-HtmlText $value)</td>")
            }
            [void]$builder.AppendLine('</tr>')
        }
    }

    [void]$builder.AppendLine('</tbody></table></div>')
    return $builder.ToString()
}

$connection = [System.Data.SqlClient.SqlConnection]::new($connectionString.ConnectionString)
$fullOutputPath = [System.IO.Path]::GetFullPath($OutputPath)

try {
    $connection.Open()

    while ($true) {
        $results = [ordered]@{}
        foreach ($name in $queries.Keys) {
            $results[$name] = @(Invoke-SqlQuery -Connection $connection -Query $queries[$name])
        }

        if ($results.Overview.Count -eq 0) {
            throw 'The overview query returned no data.'
        }

        $overview = $results.Overview[0]
        $cpu = if ($results.Cpu.Count -gt 0) { $results.Cpu[0] } else { $null }

        $cards = @(
            @{ Label = 'Server'; Value = $overview.ServerName },
            @{ Label = 'SQL version'; Value = $overview.ProductVersion },
            @{ Label = 'Uptime (hours)'; Value = [math]::Round($overview.UptimeMinutes / 60, 1) },
            @{ Label = 'User sessions'; Value = $overview.UserSessions },
            @{ Label = 'Active requests'; Value = $overview.ActiveRequests },
            @{ Label = 'Blocked requests'; Value = $overview.BlockedRequests },
            @{ Label = 'SQL CPU %'; Value = if ($cpu) { $cpu.SqlCpuPercent } else { 'Unavailable' } },
            @{ Label = 'Host memory used %'; Value = $overview.HostMemoryUsedPercent },
            @{ Label = 'Runnable tasks'; Value = $overview.RunnableTasks }
        )

        $html = [System.Text.StringBuilder]::new()
        [void]$html.AppendLine('<!doctype html><html><head><meta charset="utf-8">')
        [void]$html.AppendLine("<meta http-equiv='refresh' content='$RefreshSeconds'>")
        [void]$html.AppendLine('<title>SQL Server Performance Dashboard</title>')
        [void]$html.AppendLine(@'
<style>
body{font:14px Segoe UI,Arial,sans-serif;background:#f4f6f8;color:#20242a;margin:24px}
h1{margin-bottom:4px}.updated{color:#667085;margin-bottom:20px}
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(155px,1fr));gap:12px;margin:18px 0 28px}
.card,section{background:white;border:1px solid #dfe3e8;border-radius:8px;padding:14px}
.label{color:#667085;font-size:12px}.value{font-size:20px;font-weight:600;margin-top:6px;overflow-wrap:anywhere}
section{margin:14px 0}h2{font-size:17px;margin:2px 0 12px}
.table-wrap{overflow-x:auto}table{border-collapse:collapse;width:100%;font-size:12px}
th,td{text-align:left;padding:7px 9px;border-bottom:1px solid #e8ebef;vertical-align:top}
th{background:#f7f8fa;position:sticky;top:0}td{max-width:520px;overflow-wrap:anywhere}
.empty{color:#667085;text-align:center}
</style></head><body>
'@)
        [void]$html.AppendLine('<h1>SQL Server Performance Dashboard</h1>')
        [void]$html.AppendLine(
            "<div class='updated'>Updated $(ConvertTo-HtmlText (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'))</div>"
        )
        [void]$html.AppendLine('<div class="cards">')
        foreach ($card in $cards) {
            [void]$html.AppendLine(
                "<div class='card'><div class='label'>$(ConvertTo-HtmlText $card.Label)</div><div class='value'>$(ConvertTo-HtmlText $card.Value)</div></div>"
            )
        }
        [void]$html.AppendLine('</div>')

        $columnsBySection = @{
            Cpu = @('SqlCpuPercent', 'SystemIdlePercent', 'SystemCpuPercent')
            Requests = @('SessionId', 'Login', 'Host', 'DatabaseName', 'Status', 'Command',
                'ElapsedSeconds', 'CpuMilliseconds', 'LogicalReads', 'Reads', 'Writes',
                'WaitType', 'BlockingSessionId', 'SqlText')
            Waits = @('WaitType', 'WaitingTasks', 'WaitSeconds', 'SignalWaitSeconds')
            DatabaseStorage = @('DatabaseName', 'State', 'DataSizeMB', 'LogSizeMB')
            BackupRecency = @('DatabaseName', 'RecoveryModel', 'LastFullBackup',
                'FullBackupAgeHours', 'LastDifferentialBackup', 'DifferentialBackupAgeHours',
                'LastLogBackup', 'LogBackupAgeHours')
            LogUsage = @('DatabaseName', 'LogSizeMB', 'LogUsedPercent', 'LogReuseWait')
            TempDbUsage = @('FileName', 'FileSizeMB', 'FreeSpaceMB', 'UserObjectsMB',
                'InternalObjectsMB', 'VersionStoreMB')
            FileIo = @('DatabaseName', 'FileName', 'FileType', 'Reads', 'AvgReadLatencyMs',
                'Writes', 'AvgWriteLatencyMs', 'TotalStallMs')
            TopCachedQueries = @('Executions', 'TotalCpuMs', 'TotalElapsedMs', 'LogicalReads', 'SqlText')
        }

        $sectionTitles = @{
            Cpu = 'CPU'
            Requests = 'Active Requests'
            Waits = 'Wait Statistics'
            DatabaseStorage = 'Database Storage'
            BackupRecency = 'Backup Recency'
            LogUsage = 'Transaction Log Usage'
            TempDbUsage = 'TempDB Space'
            FileIo = 'File I/O'
            TopCachedQueries = 'Top Cached Queries'
        }

        foreach ($name in @('Cpu', 'Requests', 'Waits', 'DatabaseStorage', 'BackupRecency',
                'LogUsage', 'TempDbUsage', 'FileIo', 'TopCachedQueries')) {
            [void]$html.AppendLine(
                "<section><h2>$(ConvertTo-HtmlText $sectionTitles[$name])</h2>$(New-HtmlTable -Rows $results[$name] -Columns $columnsBySection[$name])</section>"
            )
        }
        [void]$html.AppendLine('</body></html>')

        $tempPath = "$fullOutputPath.tmp"
        [System.IO.File]::WriteAllText(
            $tempPath,
            $html.ToString(),
            [System.Text.UTF8Encoding]::new($true)
        )
        Move-Item -LiteralPath $tempPath -Destination $fullOutputPath -Force

        Write-Host "Dashboard updated: $fullOutputPath"
        Start-Sleep -Seconds $RefreshSeconds
    }
} finally {
    $connection.Dispose()
}