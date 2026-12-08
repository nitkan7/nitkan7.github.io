/*==============================================================================
  Shrink Advisor - is a shrink worth it, and will it be cheap?

  For every data/log file it reports:
    * LayoutBar - the file drawn left (start) to right (end), one char per
      1/50th of the file: block = allocated, light shade = free. For logs,
      filled = ACTIVE VLFs. Use a monospaced grid font (Consolas).
    * Size / allocated / free
    * High-water mark (HWM) = end of the last allocated extent
        - Tail free  (Size - HWM)  -> released with NO page movement
        - Mid free   (HWM - Used)  -> needs page movement (fragmentation, blocking, log)
    * Autogrowth events from the default trace (recently grown = will regrow)
    * Log: VLF count, trailing inactive VLFs, log_reuse_wait_desc
    * Verdict + a suggested zero-movement target

  How HWM is found:
    Data files -> reads each GAM page (one every 511,232 pages = ~4 GB) with
                  DBCC PAGE ... WITH TABLERESULTS. One cheap page read per 4 GB.
    Log files  -> sys.dm_db_log_info.

  Requirements / notes:
    * SQL Server 2017+ (STRING_AGG).
    * MoveMB = allocated data above TargetWithHeadroomMB (data files only).
      It is a volume estimate, not a time or log-size estimate.
    * Log targets reflect active VLFs right now, not your peak log usage.
    * The default trace is deprecated.
    * sysadmin (DBCC PAGE). Read-only: nothing is changed.
    * DBCC PAGE is undocumented - validate on a non-prod instance first.
    * tempdb is skipped on purpose.
    * Default trace rolls over (5 x 20 MB), so the autogrowth window is limited;
      see TraceWindowStart in the output.
==============================================================================*/
SET NOCOUNT ON;

DECLARE @DatabaseName     sysname       = NULL;  -- NULL = all user DBs
DECLARE @IncludeSystemDBs bit           = 0;
DECLARE @ShowDetails      bit           = 0;     -- 1 = every column
DECLARE @HeadroomPct      decimal(5,2)  = 20;    -- free space to leave after shrink
DECLARE @MinReclaimMB     int           = 1024;  -- below this, don't bother
DECLARE @GrowthDays       int           = 30;    -- autogrowth lookback (limited by trace)

/*----------------------------------------------------------------------------*/
IF OBJECT_ID('tempdb..#files')  IS NOT NULL DROP TABLE #files;
IF OBJECT_ID('tempdb..#gam')    IS NOT NULL DROP TABLE #gam;
IF OBJECT_ID('tempdb..#ranges') IS NOT NULL DROP TABLE #ranges;
IF OBJECT_ID('tempdb..#grow')   IS NOT NULL DROP TABLE #grow;
IF OBJECT_ID('tempdb..#bars')   IS NOT NULL DROP TABLE #bars;
IF OBJECT_ID('tempdb..#report') IS NOT NULL DROP TABLE #report;

CREATE TABLE #files (
    database_id       int,
    database_name     sysname,
    file_id           int,
    logical_name      sysname,
    type_desc         nvarchar(60),
    size_pages        bigint,
    growth            int,
    is_percent_growth bit,
    max_size          int,
    used_pages        bigint NULL,
    hwm_pages         bigint NULL,
    vlf_count         int    NULL,
    err               nvarchar(2048) NULL
);

CREATE TABLE #gam (ParentObject nvarchar(255), [Object] nvarchar(255),
                   Field nvarchar(255), [VALUE] nvarchar(255));

CREATE TABLE #ranges (database_id int, file_id int,
                      first_page bigint, last_page bigint, is_alloc bit);

INSERT #files (database_id, database_name, file_id, logical_name, type_desc,
               size_pages, growth, is_percent_growth, max_size)
SELECT mf.database_id, d.name, mf.file_id, mf.name, mf.type_desc,
       mf.size, mf.growth, mf.is_percent_growth, mf.max_size
FROM sys.master_files mf
JOIN sys.databases d ON d.database_id = mf.database_id
WHERE d.state = 0                                  -- ONLINE
  AND d.database_id <> 2                           -- skip tempdb
  AND d.source_database_id IS NULL                 -- skip database snapshots
  AND d.is_read_only = 0                           -- cannot be shrunk
  AND mf.type IN (0, 1)                            -- ROWS, LOG
  AND (@IncludeSystemDBs = 1 OR d.database_id > 4)
  AND (@DatabaseName IS NULL OR d.name = @DatabaseName)
  AND HAS_DBACCESS(d.name) = 1;

/*---------------------------- Data files: GAM scan ---------------------------*/
DECLARE @dbid int, @fid int, @size bigint, @gam bigint, @cmd nvarchar(300);

DECLARE cf CURSOR LOCAL FAST_FORWARD FOR
    SELECT database_id, file_id, size_pages FROM #files WHERE type_desc = N'ROWS';
OPEN cf;
FETCH NEXT FROM cf INTO @dbid, @fid, @size;
WHILE @@FETCH_STATUS = 0
BEGIN
    BEGIN TRY
        SET @gam = 2;                               -- first GAM page
        WHILE @gam < @size
        BEGIN
            TRUNCATE TABLE #gam;
            SET @cmd = N'DBCC PAGE(' + CAST(@dbid AS nvarchar(10)) + N','
                                     + CAST(@fid  AS nvarchar(10)) + N','
                                     + CAST(@gam  AS nvarchar(20))
                     + N',3) WITH TABLERESULTS, NO_INFOMSGS;';
            INSERT #gam EXEC (@cmd);

            /* Rows look like:  Field '(1:0)  - (1:1056)'  VALUE '    ALLOCATED'
                                Field '(1:1064)  -'        VALUE 'NOT ALLOCATED'
               Page ids are extent start pages.                                 */
            INSERT #ranges (database_id, file_id, first_page, last_page, is_alloc)
            SELECT @dbid, @fid, p.first_page, p.last_page,
                   CASE WHEN g.[VALUE] LIKE N'%NOT ALLOCATED%' THEN 0 ELSE 1 END
            FROM #gam g
            CROSS APPLY (SELECT f = LTRIM(RTRIM(g.Field))) a
            CROSS APPLY (SELECT
                 c1 = CHARINDEX(N':', a.f),
                 p1 = CHARINDEX(N')', a.f),
                 c2 = LEN(a.f) - CHARINDEX(N':', REVERSE(a.f)) + 1,
                 p2 = LEN(a.f) - CHARINDEX(N')', REVERSE(a.f)) + 1) pos
            CROSS APPLY (SELECT
                 first_page = TRY_CAST(SUBSTRING(a.f, pos.c1 + 1, pos.p1 - pos.c1 - 1) AS bigint),
                 last_page  = TRY_CAST(SUBSTRING(a.f, pos.c2 + 1, pos.p2 - pos.c2 - 1) AS bigint)) p
            WHERE (g.ParentObject LIKE N'%Extent Alloc Status%'
                   OR g.[Object]  LIKE N'%Extent Alloc Status%')
              AND g.Field LIKE N'(%:%)%'
              AND p.first_page IS NOT NULL
              AND p.last_page  IS NOT NULL;

            IF @@ROWCOUNT = 0                       -- every GAM page must parse
                THROW 50001, N'A GAM page returned no allocation ranges; results for this file are not reliable.', 1;

            SET @gam = CASE WHEN @gam = 2 THEN 511232 ELSE @gam + 511232 END;  -- GAMs: 2, 511232, 1022464...
        END
    END TRY
    BEGIN CATCH
        UPDATE #files SET err = ERROR_MESSAGE()
        WHERE database_id = @dbid AND file_id = @fid;
    END CATCH;
    FETCH NEXT FROM cf INTO @dbid, @fid, @size;
END
CLOSE cf; DEALLOCATE cf;

UPDATE f
SET used_pages = r.alloc_pages,
    hwm_pages  = CASE WHEN r.hwm > f.size_pages THEN f.size_pages ELSE r.hwm END
FROM #files f
JOIN (SELECT database_id, file_id,
             alloc_pages = SUM(CASE WHEN is_alloc = 1
                                    THEN ((last_page - first_page) / 8 + 1) * 8 ELSE 0 END),
             hwm         = MAX(CASE WHEN is_alloc = 1 THEN last_page + 8 END)
      FROM #ranges GROUP BY database_id, file_id) r
  ON r.database_id = f.database_id AND r.file_id = f.file_id
WHERE f.err IS NULL;

/* Fail loudly, never silently: a data file with no parsed ranges means the
   DBCC PAGE output format was not recognized - without this guard the report
   would fall back to "file 100% full", which is a lie. */
UPDATE f SET err = N'GAM scan returned no allocation ranges - DBCC PAGE output format not recognized; inspect DBCC PAGE(db,1,2,3) WITH TABLERESULTS manually'
FROM #files f
WHERE f.type_desc = N'ROWS' AND f.err IS NULL
  AND NOT EXISTS (SELECT 1 FROM #ranges r
                  WHERE r.database_id = f.database_id AND r.file_id = f.file_id);

/*---------------------------- Log files: VLF layout --------------------------*/
UPDATE f
SET vlf_count  = v.vlf_count,
    used_pages = CAST(v.active_mb * 128 AS bigint),
    hwm_pages  = f.size_pages - CAST(v.tail_inactive_mb * 128 AS bigint)
FROM #files f
CROSS APPLY (
    SELECT vlf_count = COUNT(*),
           active_mb = SUM(CASE WHEN li.vlf_active = 1 THEN li.vlf_size_mb ELSE 0 END),
           tail_inactive_mb = SUM(CASE WHEN li.vlf_begin_offset > ISNULL(la.last_active_offset, -1)
                                       THEN li.vlf_size_mb ELSE 0 END)
    FROM sys.dm_db_log_info(f.database_id) li
    OUTER APPLY (SELECT last_active_offset = MAX(x.vlf_begin_offset)
                 FROM sys.dm_db_log_info(f.database_id) x
                 WHERE x.file_id = li.file_id AND x.vlf_active = 1) la
    WHERE li.file_id = f.file_id
) v
WHERE f.type_desc = N'LOG';

/* Same rule for logs: no VLF rows must not be reported as "100% used". */
UPDATE #files
SET err = N'sys.dm_db_log_info returned no VLF rows; log usage unknown'
WHERE type_desc = N'LOG' AND err IS NULL AND ISNULL(vlf_count, 0) = 0;

/*---------------------------- Layout bars (Tier 2) ---------------------------
   One fixed-width bar per file. Each character = 1/@BarWidth of the file:
     ░ bucket empty (free)      ▒ < 33% allocated
     ▓ < 90% allocated          █ >= 90% allocated
   Data files: fill = allocated extents (from the GAM ranges in #ranges).
   Log files : fill = ACTIVE VLFs (inactive VLFs draw as free - truncatable).
   View with a monospaced grid font (Tools > Options > Fonts and Colors >
   Grid Results > Consolas) so the bars line up. Needs STRING_AGG (2017+).  */
DECLARE @BarWidth int = 50;

;WITH n AS (
    SELECT TOP (@BarWidth)
           b = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1
    FROM sys.all_objects
),
br AS (   /* unified allocated ranges, page units, end-exclusive */
    SELECT database_id, file_id,
           sp = CAST(first_page AS float),
           ep = CAST(last_page + 8 AS float)
    FROM #ranges
    WHERE is_alloc = 1
    UNION ALL
    SELECT f.database_id, f.file_id,
           CAST(li.vlf_begin_offset / 8192 AS float),
           CAST(li.vlf_begin_offset / 8192 AS float) + CAST(li.vlf_size_mb AS float) * 128
    FROM #files f
    CROSS APPLY sys.dm_db_log_info(f.database_id) li
    WHERE f.type_desc = N'LOG'
      AND li.file_id = f.file_id
      AND li.vlf_active = 1
),
bucketfill AS (
    SELECT f.database_id, f.file_id, n.b,
           fill = CASE WHEN x.ov / c.bs > 1 THEN 1 ELSE x.ov / c.bs END
    FROM #files f
    CROSS APPLY (SELECT bs = f.size_pages / CAST(@BarWidth AS float)) c
    CROSS JOIN n
    OUTER APPLY (
        SELECT ov = ISNULL(SUM(o.v), 0)
        FROM br
        CROSS APPLY (SELECT
            lo = CASE WHEN br.sp > n.b * c.bs       THEN br.sp ELSE n.b * c.bs       END,
            hi = CASE WHEN br.ep < (n.b + 1) * c.bs THEN br.ep ELSE (n.b + 1) * c.bs END) m
        CROSS APPLY (SELECT
            v = CASE WHEN m.hi - m.lo > 0 THEN m.hi - m.lo ELSE 0 END) o
        WHERE br.database_id = f.database_id AND br.file_id = f.file_id
    ) x
    WHERE f.err IS NULL AND f.size_pages > 0
)
SELECT database_id, file_id,
       bar = STRING_AGG(
               CASE WHEN fill <= 0    THEN NCHAR(9617)   -- free
                    WHEN fill < 0.33  THEN NCHAR(9618)
                    WHEN fill < 0.90  THEN NCHAR(9619)
                    ELSE NCHAR(9608) END, N'')
             WITHIN GROUP (ORDER BY b)
INTO #bars
FROM bucketfill
GROUP BY database_id, file_id;

/*---------------------------- Autogrowth history -----------------------------*/
CREATE TABLE #grow (database_id int, logical_name sysname,
                    grow_events int, last_grow datetime, total_grow_mb decimal(18,1));
DECLARE @trc nvarchar(260), @sep nchar(1), @trcStart datetime;

SELECT @trc = path FROM sys.traces WHERE is_default = 1;
IF @trc IS NOT NULL
BEGIN
    SET @sep = CASE WHEN CHARINDEX(N'\', @trc) > 0 THEN N'\' ELSE N'/' END;
    SET @trc = LEFT(@trc, LEN(@trc) - CHARINDEX(@sep, REVERSE(@trc))) + @sep + N'log.trc';

    SELECT @trcStart = MIN(StartTime) FROM sys.fn_trace_gettable(@trc, DEFAULT);

    INSERT #grow
    SELECT DatabaseID, FileName, COUNT(*), MAX(StartTime),
           SUM(CAST(IntegerData AS bigint)) * 8 / 1024.0          -- IntegerData = pages grown
    FROM sys.fn_trace_gettable(@trc, DEFAULT)
    WHERE EventClass IN (92, 93)                   -- Data / Log File Auto Grow
      AND StartTime >= DATEADD(DAY, -@GrowthDays, GETDATE())
    GROUP BY DatabaseID, FileName;
END

/*---------------------------- Report ----------------------------------------*/
SELECT
    f.database_name                              AS DatabaseName,
    f.logical_name                               AS FileName,
    bb.bar                                       AS LayoutBar,   -- start of file ... end of file
    f.type_desc                                  AS FileType,
    m.size_mb                                    AS SizeMB,
    CASE WHEN f.err IS NULL THEN m.used_mb END   AS UsedMB,
    CASE WHEN f.err IS NULL THEN m.size_mb - m.used_mb END AS FreeMB,
    CASE WHEN f.err IS NULL THEN CAST(100.0 * (m.size_mb - m.used_mb) / NULLIF(m.size_mb, 0) AS decimal(5,1)) END AS FreePct,
    CASE WHEN f.err IS NULL THEN m.hwm_mb END    AS HighWaterMB,
    CASE WHEN f.err IS NULL THEN m.size_mb - m.hwm_mb END AS TailFreeMB,      -- free, no movement
    CASE WHEN f.err IS NULL THEN m.hwm_mb  - m.used_mb END AS MidFileFreeMB,   -- needs page moves
    CASE WHEN f.is_percent_growth = 1 THEN CAST(f.growth AS varchar(10)) + ' %'
         ELSE CAST(f.growth / 128 AS varchar(10)) + ' MB' END     AS Growth,
    ISNULL(g.grow_events, 0)                     AS AutoGrowEvents,
    g.last_grow                                  AS LastAutoGrow,
    g.total_grow_mb                              AS AutoGrownMB,
    @trcStart                                    AS TraceWindowStart,
    f.vlf_count                                  AS VLFCount,
    CASE WHEN f.type_desc = N'LOG' THEN d.log_reuse_wait_desc END AS LogReuseWait,
    CASE WHEN f.err IS NULL THEN t.target_mb END AS TargetWithHeadroomMB,
    CASE WHEN f.type_desc = N'ROWS' AND f.err IS NULL
         THEN CAST(ISNULL(mv.move_pages, 0) / 128.0 AS decimal(18,1)) END AS MoveMB,
    CASE WHEN f.err IS NULL THEN t.nomove_target_mb END AS ZeroMoveTargetMB,
    CASE WHEN f.err IS NULL THEN m.size_mb - t.nomove_target_mb END AS ReclaimNoMoveMB,
    CASE WHEN f.err IS NULL THEN t.nomove_target_mb - t.target_mb END AS ReclaimNeedsMoveMB,
    v.verdict                                    AS Verdict,
    CASE WHEN v.code = 'YES' THEN
            N'USE ' + QUOTENAME(f.database_name) + N'; DBCC SHRINKFILE (N'''
            + REPLACE(f.logical_name, N'''', N'''''') + N''', ' + CAST(t.nomove_target_mb AS nvarchar(20)) + N');'
         WHEN v.code = 'MAYBE' AND f.type_desc = N'ROWS' THEN
            N'-- page movement: shrink in steps toward ' + CAST(t.target_mb AS nvarchar(20))
            + N' MB, off-hours, then rebuild fragmented indexes (WAIT_AT_LOW_PRIORITY on 2022+)'
         WHEN v.code = 'MAYBE' AND f.type_desc = N'LOG' THEN
            N'-- take a log backup (or CHECKPOINT in SIMPLE), re-run this, then shrink'
    END                                          AS SuggestedAction,
    f.err                                        AS Error,
    m.size_mb - t.target_mb                      AS ReclaimableMB
INTO #report
FROM #files f
JOIN sys.databases d ON d.database_id = f.database_id
LEFT JOIN #grow g ON g.database_id = f.database_id AND g.logical_name = f.logical_name
LEFT JOIN #bars bb ON bb.database_id = f.database_id AND bb.file_id = f.file_id
CROSS APPLY (SELECT
    size_mb = CAST(f.size_pages / 128.0 AS decimal(18,1)),
    used_mb = CAST(ISNULL(f.used_pages, f.size_pages) / 128.0 AS decimal(18,1)),
    hwm_mb  = CAST(ISNULL(f.hwm_pages,  f.size_pages) / 128.0 AS decimal(18,1)),
    grow_mb = CAST(CASE WHEN f.is_percent_growth = 1
                        THEN f.size_pages * f.growth / 100.0 / 128
                        ELSE f.growth / 128.0 END AS decimal(18,1))) m
CROSS APPLY (SELECT target_mb = CAST(CEILING(
        CASE WHEN m.used_mb * (1 + @HeadroomPct / 100) > m.used_mb + m.grow_mb
             THEN m.used_mb * (1 + @HeadroomPct / 100)
             ELSE m.used_mb + m.grow_mb END) AS bigint)) t0
CROSS APPLY (SELECT
    target_mb        = CASE WHEN t0.target_mb > m.size_mb THEN CAST(CEILING(m.size_mb) AS bigint) ELSE t0.target_mb END,
    nomove_target_mb = CAST(CEILING(CASE WHEN m.hwm_mb > t0.target_mb THEN m.hwm_mb ELSE t0.target_mb END) AS bigint)) t
CROSS APPLY (SELECT code, verdict FROM (VALUES
    (CASE
       WHEN f.err IS NOT NULL                                  THEN 'ERR'
       WHEN m.size_mb - t.target_mb < @MinReclaimMB            THEN 'NO'
       WHEN ISNULL(g.grow_events, 0) > 0                       THEN 'NO-GROW'
       WHEN m.size_mb - t.nomove_target_mb >= @MinReclaimMB    THEN 'YES'
       ELSE 'MAYBE' END)) c(code)
    CROSS APPLY (SELECT verdict = CASE c.code
       WHEN 'ERR'     THEN 'ERROR - could not analyse (see Error)'
       WHEN 'NO'      THEN 'NO - too little to reclaim after headroom'
       WHEN 'NO-GROW' THEN 'NO - file auto-grew within the lookback window; space is likely to be reused'
       WHEN 'YES'     THEN 'YES - tail is free; shrink releases space with no page movement'
       ELSE CASE WHEN f.type_desc = N'LOG'
                 THEN 'MAYBE - active VLF near end of log; truncate first'
                 ELSE 'MAYBE - free space is mid-file; shrink must move pages (costly)' END
     END) vv) v
OUTER APPLY (   /* allocated pages sitting above the target */
    SELECT move_pages = SUM(x.pages)    -- per-row maths first, then SUM (avoids Msg 8124)
    FROM (SELECT pages = r.last_page + 8 -
                 CASE WHEN r.first_page > t.target_mb * 128
                      THEN r.first_page ELSE t.target_mb * 128 END
          FROM #ranges r
          WHERE r.database_id = f.database_id AND r.file_id = f.file_id
            AND r.is_alloc = 1
            AND r.last_page + 8 > t.target_mb * 128) x
) mv
;

IF @ShowDetails = 1
    SELECT * FROM #report ORDER BY ReclaimableMB DESC;
ELSE
    SELECT DatabaseName, FileName, FileType, LayoutBar, SizeMB, UsedMB,
           TargetWithHeadroomMB, TailFreeMB, MoveMB, LogReuseWait,
           Verdict, SuggestedAction, Error
    FROM #report
    ORDER BY ReclaimableMB DESC;
