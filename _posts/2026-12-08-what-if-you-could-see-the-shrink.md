---
title: What if you could see the Shrink 👀 ?
date: 2026-12-08
categories: [Internals, Shrink]
tags: [Shrink]     # TAG names should always be lowercase
description: yeah, what if you could see where actually there is space to shrink 🔍 ?
---

Well, Shrink is such a controversial topic right? and trust me if its for databases spanning multiple terabytes, its nothing but a such a pain. I worked with multiple such DBs and you know what, its always a blind folded waiting game. Even though the numbers say there is a fair amount of space that can be reclaimed, practicals will be tiresome, timetaking and eats your patience.

That's when I kinda had this weird idea, if something says there is X % free space in a file, where actually is it present ? is it in the end, or in the mid or in the start or is it bits and pieces throughout ?

With the help of Claude, I'd proudly say I kinda vibecoded the [shrink_advisor.sql](https://github.com/nitkan7/nitkan7.github.io/tree/main/assets/demos/post_13/shrink_advisor.sql){:target="_blank"} 😄.

What does it do ?

![image](../assets/img/post_assets/post_13/01-advisor-all-databases.png)

So, that's that - you can really see where actually the free space is located inside the files. It will really give a good idea as to how the shrink may go, more like a school grade sheet.

### What it technically is ?

> The Shrink Advisor is a read-only T-SQL script. For data files, it reads the GAM pages, SQL Server’s maps of which 64 KB chunks of the file are in use. There’s one GAM for roughly every 4 GB, and the script reads them with the undocumented DBCC PAGE. That tells it where the data sits and where the end of data is. For log files, it checks which VLFs are active using sys.dm_db_log_info. It draws each file as a 50-character bar and picks a target size: the used space plus 20%, or plus one autogrowth, whichever is bigger. MoveMB is how much data sits above that target and would have to move - DO NOT RUN IT ON PROD SYSTEMS WITHOUT UNDERSTANDING HOW IT WORKS.
{: .prompt-info }


There can be questions regarding the actual implementation, but since all of it is experimental**, right?** I will take the results with a grain of salt and chill. Let’s just go further with the experiment and see how things shrink and move around, since we have come this far…

<small>*Below is a small clickable simulator of shrinks*</small>

<iframe src="/assets/demos/post_13/shrink-log-demo-v3.html"
        title="Step-through demo: what a data file shrink moves and logs"
        style="width:100%; height:580px; border:1px solid #ccc; border-radius:8px;"
        loading="lazy"></iframe>

[Open the demo in a new tab](/assets/demos/post_13/shrink-log-demo-v3.html){:target="_blank"}

(I just put it up here, because I really liked the sim and it kinda explained it very nicely)

Now, Let's set up the lab and see stuff in action.

```sql
/*==============================================================================
  ShrinkLab 00 - setup
  Drops and recreates ShrinkLab.
  Builds: [ Filler ~400 MB ][ ... ][ Keeper ~100 MB ] in a 1 GB data file.
==============================================================================*/
USE master;
GO
IF DB_ID(N'ShrinkLab') IS NOT NULL
BEGIN
    ALTER DATABASE ShrinkLab SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE ShrinkLab;
END
GO
CREATE DATABASE ShrinkLab;
ALTER DATABASE ShrinkLab MODIFY FILE (NAME = ShrinkLab,     SIZE = 1024MB);
ALTER DATABASE ShrinkLab MODIFY FILE (NAME = ShrinkLab_log, SIZE = 1024MB);
ALTER DATABASE ShrinkLab SET RECOVERY FULL;
ALTER DATABASE ShrinkLab SET AUTO_CLOSE OFF;
BACKUP DATABASE ShrinkLab TO DISK = N'NUL';   -- lab only: starts the log chain, discards the backup
GO
USE ShrinkLab;
GO
-- char(8000) = one row per page, so MB and page counts are easy to check
CREATE TABLE dbo.Filler (id int IDENTITY PRIMARY KEY, pad char(8000) NOT NULL);
CREATE TABLE dbo.Keeper (id int IDENTITY PRIMARY KEY, pad char(8000) NOT NULL);

INSERT dbo.Filler (pad)                       -- 51,200 pages = ~400 MB
SELECT TOP (51200) REPLICATE('F', 8000)
FROM sys.all_columns a CROSS JOIN sys.all_columns b;

INSERT dbo.Keeper (pad)                       -- 12,800 pages = ~100 MB
SELECT TOP (12800) REPLICATE('SHRINKME', 1000) -- easy to find in the log later
FROM sys.all_columns a CROSS JOIN sys.all_columns b;
GO
```

This goes ahead and creates database, with two tables, one large filler table - which we are gonna delete and the second keeper table, which we're gonna dig more into and move around and stuff.

Then, lets see how these are arranged inside the file.

```sql
USE ShrinkLab;
GO
-- 1. Where does each table sit in the file? (100 MB slices)
-- sys.dm_db_database_page_allocations is UNDOCUMENTED: lab only
SELECT OBJECT_NAME(object_id)                  AS table_name,
       allocated_page_page_id / 12800 * 100    AS from_mb,      -- 12800 pages = 100 MB
       COUNT(*) / 128.0                        AS mb_in_this_slice
FROM sys.dm_db_database_page_allocations(DB_ID(), NULL, NULL, NULL, 'LIMITED')
WHERE is_allocated = 1
  AND OBJECT_NAME(object_id) IN (N'Filler', N'Keeper')
GROUP BY OBJECT_NAME(object_id), allocated_page_page_id / 12800
ORDER BY from_mb, table_name;
GO
```

![image](../assets/img/post_assets/post_13/03-table-positions-in-file.png)

Notice the gap from the 500MB to 700MB range, that's a gap that happened when allocation occured and really kinda dunno why. Now, when we run the shrink_advisor, see how it looks.

![image](../assets/img/post_assets/post_13/02-advisor-with-filler.png)

Viola, this lays down what sits where in the file 😁

<small>*I'd Really ask you not to focus on the other columns, because they are more of a work in progress.*</small>

Now, Since we have layout of both the tables, Let's drop the filler one and run the shrink_advisor to see how stuff has changed inside the file.

```sql
-- 2. Drop Filler: frees ~400 MB in front of Keeper, but moves nothing
USE ShrinkLab;
GO
DROP TABLE dbo.Filler;
CHECKPOINT;
WAITFOR DELAY '00:00:30';   -- large drops are deallocated in the background
GO
-- >>> run shrink_advisor.sql here ("after drop")
```

![image](../assets/img/post_assets/post_13/04-advisor-after-drop.png)

```sql
-- 3. Does the advisor's UsedMB agree with SQL Server? (documented DMVs)
USE ShrinkLab;
GO
SELECT SUM(allocated_extent_page_count) / 128.0 AS used_mb
FROM sys.dm_db_file_space_usage;

SELECT OBJECT_NAME(object_id)              AS table_name,
       SUM(reserved_page_count) / 128.0    AS reserved_mb
FROM sys.dm_db_partition_stats
WHERE OBJECTPROPERTY(object_id, 'IsUserTable') = 1
GROUP BY object_id;
GO
```
![image](../assets/img/post_assets/post_13/05-used-space-check.png)

yep, the numbers match and so far we're good.

Next - a quick check to see how the fragmentation and log usage looks, because there are two claims right, 
 - Shrinking fragments stuff
 - Shrinking writes log

```sql
-- 4. "Before" fragmentation of Keeper
USE ShrinkLab;
GO
SELECT index_level, page_count, fragment_count, avg_fragmentation_in_percent
FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.Keeper'), 1, NULL, 'DETAILED');
GO
-- 5. Clear the log so the shrink's log can be measured
CHECKPOINT;
BACKUP LOG ShrinkLab TO DISK = N'NUL';   -- lab only: discards the backup

SELECT used_log_space_in_bytes / 1048576.0 AS log_used_mb
FROM sys.dm_db_log_space_usage;
GO
```

![image](../assets/img/post_assets/post_13/06-before-shrink-fragmentation-and-log.png)

The numbers match here, the leaf rows have 12800 pages (one page per row (1 tuple is roughly 8KB)) and there is almost zero fragmentation and 87MB of log usage is kind of justifiable for the inserts and all the stuff that happened so far.

Next -> We will do the ***SHRINK***.

```sql
USE ShrinkLab;
GO
SET STATISTICS TIME ON;
DBCC SHRINKFILE (N'ShrinkLab', 169);
SET STATISTICS TIME OFF;
GO
SELECT used_log_space_in_bytes / 1048576.0 AS log_used_mb   -- compare with 01 step 5
FROM sys.dm_db_log_space_usage;
GO
-- >>> run shrink_advisor.sql here ("after shrink")
```

![image](../assets/img/post_assets/post_13/07-shrink-output-and-log.png)

We've shrunk it and the file size has reduced and one other observation - Log usage has increased - 87 to 219MB.

![image](../assets/img/post_assets/post_13/08-advisor-after-shrink.png)

Tadaaaaaa - Look at the second line 😆 

Data has moved to the start of file where gaps were there and shrink worked fine and our advisor depicts fine.

What next ? There's just one math pending, Shrink generates logs, but what's inside them ?

```sql
USE ShrinkLab;
GO
-- 1. What did the shrink log?
SELECT Operation, Context,
       COUNT(*)                                             AS records,
       SUM(CAST([Log Record Length] AS bigint)) / 1048576.0 AS total_mb,
       AVG([Log Record Length])                             AS avg_bytes
FROM fn_dblog(NULL, NULL)
GROUP BY Operation, Context
ORDER BY total_mb DESC;
GO
```

![image](../assets/img/post_assets/post_13/09-shrink-log-operations.png)

we're looking inside the actual log records and their sequential writes. As we saw up in the earlier simulation, shrink first copies the pages to the earliest available free slot. That is marked as LOP_INSERT_ROW for around 12800 rows.

Let's look into one of the records

```sql
--Open one of those records (bytes 1-8 = row header + id, then the data)
SELECT TOP (1)
       [Current LSN], [Transaction ID], Operation, AllocUnitName,
       [Page ID], [Slot ID], [Log Record Length],
       [RowLog Contents 0],
       CAST(SUBSTRING([RowLog Contents 0], 9, 40) AS varchar(40)) AS data_after_id
FROM fn_dblog(NULL, NULL)
WHERE Operation = N'LOP_INSERT_ROWS'
  AND Context   = N'LCX_CLUSTERED'
  AND CHARINDEX(0x534852494E4B4D45, [RowLog Contents 0]) > 0
ORDER BY [Current LSN];
GO
```

![image](../assets/img/post_assets/post_13/11-one-log-record.png)

![image](../assets/img/post_assets/post_13/image.png)

Once the inserts are done at the start, the data at the end gets ejected off.

All of it does look alien language to me tooo! Just look at the first line - DeallocTempSwapPage, Deallocation happens there. ignore the rest 😅

![image](../assets/img/post_assets/post_13/14-dealloc-then-next-swappage.png)

What next ! Rebuild the Indexes to maintain peace and sanity, as we've blown up the fragmentation. 

![image](../assets/img/post_assets/post_13/15-after-shrink-fragmentation.png)

Well, That's it for the day I guess. It's more of seeing how the file looks on the inside and how shrink shrinks...😎

Happy Noodling 😁
