/* =====================================================================
   TAPS purge - PostgreSQL port + 15-month retention
   Call chain (cron):  CALL taps.purgejob(N)
       -> taps.getnextpurgerange()   function  (picks file range, no commits)
       -> taps.purgefilebyrange()    procedure (loops files)
            -> taps.fileispurgable() function  (unchanged)
            -> taps.purgefile()      procedure (deletes, commits per batch)

   Rules that make COMMIT work in Postgres:
     - every level that commits (or calls something that commits) is a PROCEDURE
       invoked with CALL; no FUNCTION anywhere in between
     - no EXCEPTION block around a COMMIT
     - procedures must NOT be SECURITY DEFINER and must have no SET clause
     - psql must run in autocommit (default). Never use psql -1 / --single-transaction.

   Deploy in UAT first. Run section 0 before section 1.
   ===================================================================== */


/* ---------------------------------------------------------------------
   0. PRE-DEPLOY CHECKS (read-only)
   --------------------------------------------------------------------- */

-- 0a. Current object types (f = function, p = procedure), SECURITY DEFINER, grants
SELECT p.proname, p.prokind, p.prosecdef AS security_definer, p.proconfig,
       pg_get_function_identity_arguments(p.oid) AS args, p.proacl
FROM pg_proc p
WHERE p.pronamespace = 'taps'::regnamespace
  AND p.proname IN ('purgejob','getnextpurgerange','purgefilebyrange','purgefile','fileispurgable');
-- Save proacl output: DROP FUNCTION below removes those grants.

-- 0b. Batch limits (NULL = job silently purges nothing)
SELECT controlkey, long FROM taps.control WHERE controlkey LIKE 'PurgeRecs%';

-- 0c. Does the "newest 10,000 files" window reach the 15-month cutoff?
SELECT max(filenumber)         AS max_file,
       max(filenumber) - 10000 AS window_start,
       max(filenumber) FILTER (WHERE received < date_trunc('month', current_date) - interval '15 months') AS cutoff_15m,
       min(filenumber)         AS min_file
FROM taps.infile;
-- If cutoff_15m < window_start, change the window in getnextpurgerange (see TODO there).

-- 0d. Key column type + index on every table purgefile deletes from.
--     col_type must be bigint/integer (compared to SUBJECT.SERIAL_NUM bigint).
--     NULL col_type  = table/column name mismatch.
--     NULL leading_indexes = full table scan per 2,000-serial batch -> create an index first.
WITH t(tbl, col) AS (VALUES
    ('motor_vehicle_data','serial_num'), ('registered_item','serial_num'),
    ('remarks','serial_num'),            ('legal','serial_num'),
    ('bankruptcy','serial_num'),         ('banking','serial_num'),
    ('collection','serial_num'),         ('trade','serial_num'),
    ('error_action','serial_number'),    ('ident','serial_num'),
    ('loaderror','serial_num'),          ('segment_review_flags','serial_number'),
    ('taps_indic_lookup','subject_serial_number'),
    ('subject','serial_num'),            ('subject','fnum'))
SELECT t.tbl, t.col,
       format_type(a.atttypid, a.atttypmod) AS col_type,
       (SELECT string_agg(i.indexrelid::regclass::text, ', ')
          FROM pg_index i
         WHERE i.indrelid = c.oid AND i.indkey[0] = a.attnum) AS leading_indexes
FROM t
LEFT JOIN pg_class c     ON c.relname = t.tbl AND c.relnamespace = 'taps_split'::regnamespace
LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = t.col AND NOT a.attisdropped
ORDER BY 1, 2;

-- 0e. Foreign keys in taps_split (delete order in purgefile must respect them)
SELECT conrelid::regclass AS child, confrelid::regclass AS parent, pg_get_constraintdef(oid)
FROM pg_constraint
WHERE contype = 'f' AND connamespace = 'taps_split'::regnamespace;

-- 0f. Session timezone used for the 23:45 cut-off (run as the cron user)
SHOW timezone;


/* ---------------------------------------------------------------------
   1. DEPLOY (DDL is transactional in Postgres: all or nothing)
   --------------------------------------------------------------------- */
BEGIN;

DROP FUNCTION IF EXISTS taps.purgejob(integer);
DROP FUNCTION IF EXISTS taps.purgefilebyrange(integer, integer, integer);
DROP FUNCTION IF EXISTS taps.purgefile(integer);


-- 1a. getnextpurgerange: stays a FUNCTION (no commits). 15-month cutoff, weekday fix.
CREATE OR REPLACE FUNCTION taps.getnextpurgerange(
    IN filestart integer, OUT purgestart integer, OUT purgeend integer)
RETURNS record
LANGUAGE plpgsql
AS $$
DECLARE
    v_weekday        boolean   := extract(isodow FROM current_date) BETWEEN 1 AND 5;  -- Mon-Fri (DB2 DAYOFWEEK 2-6)
    v_cutoff         timestamp := date_trunc('month', current_date) - interval '15 months';
    v_fileend        integer;
    v_maxrecsperfile integer;
    v_maxrecsperjob  integer;
BEGIN
    purgestart := 0;
    purgeend   := 0;

    SELECT long INTO v_maxrecsperfile FROM taps.control
     WHERE controlkey = CASE WHEN v_weekday THEN 'PurgeRecsPerFileMF' ELSE 'PurgeRecsPerFileSS' END;
    SELECT long INTO v_maxrecsperjob FROM taps.control
     WHERE controlkey = CASE WHEN v_weekday THEN 'PurgeRecsPerJobMF' ELSE 'PurgeRecsPerJobSS' END;

    IF v_maxrecsperfile IS NULL OR v_maxrecsperjob IS NULL THEN
        RAISE EXCEPTION 'taps.control PurgeRecs* limits missing';
    END IF;

    IF filestart <= 1 THEN
        -- TODO: decide after check 0c. If cutoff_15m < window_start use:
        --   filestart := (SELECT min(filenumber) FROM taps.infile);
        filestart := (SELECT max(filenumber) - 10000 FROM taps.infile);
    END IF;

    SELECT max(filenumber) INTO v_fileend
      FROM taps.infile
     WHERE received < v_cutoff;          -- was DATE(RECEIVED) < ... - 3 months

    SELECT coalesce(min(filenumber), 0), coalesce(max(filenumber), 0)
      INTO purgestart, purgeend
      FROM (SELECT i.filenumber,
                   sum(i.totalrecords) OVER (ORDER BY i.filenumber) AS runningtotal
              FROM taps.infile i
             WHERE i.filenumber BETWEEN filestart AND v_fileend
               AND taps.fileispurgable(i.status, i.totalrecords, i.datatype, v_maxrecsperfile) = 1
               AND EXISTS (SELECT 1 FROM taps_split.subject s WHERE s.fnum = i.filenumber)
           ) sub
     WHERE runningtotal <= v_maxrecsperjob;
END;
$$;


-- 1b. purgefile: PROCEDURE. Deletes one file's subjects from 14 tables in 2,000-serial batches.
CREATE PROCEDURE taps.purgefile(IN fnumber integer)
LANGUAGE plpgsql
AS $$
DECLARE
    c_batch   CONSTANT integer := 2000;
    c_eod     CONSTANT time    := time '23:45';
    -- {table, key column, label written to TAPS.LOG (same labels as DB2 version)}
    -- Children first, SUBJECT last: if the job stops at EOD the SUBJECT rows survive
    -- and the file is picked up again on the next run.
    c_targets CONSTANT text[] := ARRAY[
        ['motor_vehicle_data',   'serial_num',            'MOTOR_VEHICLE_DATA'],
        ['registered_item',      'serial_num',            'REGISTEREDITEM'],
        ['remarks',              'serial_num',            'REMARKS'],
        ['legal',                'serial_num',            'LEGAL'],
        ['bankruptcy',           'serial_num',            'BANKRUPTCY'],
        ['banking',              'serial_num',            'BANKING'],
        ['collection',           'serial_num',            'COLLECTION'],
        ['trade',                'serial_num',            'TRADE'],
        ['error_action',         'serial_number',         'ERROR_ACTION'],
        ['ident',                'serial_num',            'IDENT'],
        ['loaderror',            'serial_num',            'LOADERROR'],
        ['segment_review_flags', 'serial_number',         'SEGMENT_REVIEW_FLAGS'],
        ['taps_indic_lookup',    'subject_serial_number', 'TAPS_INDIC_LOOKUP'],
        ['subject',              'serial_num',            'SUBJECT']
    ];
    v_tgt      text[];
    v_max      integer;
    v_min_ser  bigint;
    v_max_ser  bigint;
    v_from     integer;
    v_rows     bigint;
    v_total    bigint;
    v_subjects bigint := 0;
BEGIN
    INSERT INTO taps.log (datetime, appl, text)
    VALUES (clock_timestamp(), 'DEBUG', 'PURGE STARTED FOR FILE ' || fnumber);

    DROP TABLE IF EXISTS pg_temp.tmp_purge_serial;
    CREATE TEMP TABLE tmp_purge_serial (
        recordnumber integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
        serial_num   bigint  NOT NULL UNIQUE
    ) ON COMMIT PRESERVE ROWS;

    INSERT INTO pg_temp.tmp_purge_serial (serial_num)
    SELECT serial_num FROM taps_split.subject WHERE fnum = fnumber ORDER BY serial_num;
    ANALYZE pg_temp.tmp_purge_serial;     -- autovacuum never analyzes temp tables

    SELECT coalesce(max(recordnumber), 0), coalesce(min(serial_num), -1), coalesce(max(serial_num), -1)
      INTO v_max, v_min_ser, v_max_ser
      FROM pg_temp.tmp_purge_serial;

    INSERT INTO taps.log (datetime, appl, text)
    VALUES (clock_timestamp(), 'DEBUG',
            'RECORD COUNT = ' || v_max || ' MIN SERIAL = ' || v_min_ser || ' MAX SERIAL = ' || v_max_ser);
    COMMIT;

    FOREACH v_tgt SLICE 1 IN ARRAY c_targets LOOP
        v_total := 0;
        v_from  := 1;

        -- Walk every batch. (DB2 version stopped at the first batch that deleted 0 rows,
        -- which left orphans in sparse tables such as BANKRUPTCY/LEGAL.)
        WHILE v_from <= v_max LOOP
            IF clock_timestamp()::time >= c_eod THEN
                INSERT INTO taps.log (datetime, appl, text)
                VALUES (clock_timestamp(), 'DEBUG',
                        'PURGE STOPPED AT EOD FOR FILE ' || fnumber || ', ' || v_subjects || ' SUBJECT ROWS DELETED');
                COMMIT;
                RETURN;
            END IF;

            EXECUTE format(
                'DELETE FROM taps_split.%I d
                   USING pg_temp.tmp_purge_serial s
                  WHERE d.%I = s.serial_num
                    AND s.recordnumber BETWEEN $1 AND $2',
                v_tgt[1], v_tgt[2])
            USING v_from, v_from + c_batch - 1;

            GET DIAGNOSTICS v_rows = ROW_COUNT;
            v_total := v_total + v_rows;
            IF v_tgt[1] = 'subject' THEN
                v_subjects := v_subjects + v_rows;
            END IF;
            COMMIT;

            v_from := v_from + c_batch;
        END LOOP;

        INSERT INTO taps.log (datetime, appl, text)
        VALUES (clock_timestamp(), 'DEBUG',
                'FILE ' || fnumber || ': ' || v_total || ' ROWS DELETED FOR ' || v_tgt[3]);
        COMMIT;
    END LOOP;

    INSERT INTO taps.log (datetime, appl, text)
    VALUES (clock_timestamp(), 'DEBUG',
            'PURGE COMPLETE FOR FILE ' || fnumber || ', ' || v_subjects || ' SUBJECT ROWS DELETED');

    DROP TABLE IF EXISTS pg_temp.tmp_purge_serial;
    COMMIT;
END;
$$;


-- 1c. purgefilebyrange: PROCEDURE. Loops the file range, re-checks each file.
CREATE PROCEDURE taps.purgefilebyrange(IN lfilestart integer, IN lfileend integer, IN ljob integer)
LANGUAGE plpgsql
AS $$
DECLARE
    c_lockclass    CONSTANT integer := hashtext('taps.purgefile');
    lfile          integer := lfilestart;
    maxrecsperfile integer;
BEGIN
    SELECT long INTO maxrecsperfile FROM taps.control
     WHERE controlkey = CASE WHEN extract(isodow FROM current_date) BETWEEN 1 AND 5
                             THEN 'PurgeRecsPerFileMF' ELSE 'PurgeRecsPerFileSS' END;

    IF maxrecsperfile IS NULL THEN
        RAISE EXCEPTION 'taps.control PurgeRecsPerFile* missing';
    END IF;

    WHILE lfile <= lfileend AND clock_timestamp()::time < time '23:45' LOOP
        IF EXISTS (SELECT 1 FROM taps.infile i
                    WHERE i.filenumber = lfile
                      AND taps.fileispurgable(i.status, i.totalrecords, i.datatype, maxrecsperfile) = 1)
           AND EXISTS (SELECT 1 FROM taps_split.subject s WHERE s.fnum = lfile)
        THEN
            -- Session-level lock (survives purgefile's COMMITs): stops two parallel
            -- jobs purging the same file. Released explicitly, or when the session ends.
            IF pg_try_advisory_lock(c_lockclass, lfile) THEN
                CALL taps.purgefile(lfile);
                PERFORM pg_advisory_unlock(c_lockclass, lfile);
            END IF;
        END IF;
        lfile := lfile + 1;
    END LOOP;
END;
$$;


-- 1d. purgejob: PROCEDURE. Entry point called from cron.
CREATE PROCEDURE taps.purgejob(IN ljobnumber integer)
LANGUAGE plpgsql
AS $$
DECLARE
    lpurgestart integer := -1;
    lpurgeend   integer := 0;
    lcount      integer := ljobnumber;
    sappl       varchar(20) := 'PURGEJOB' || ljobnumber;
BEGIN
    -- Job N takes the Nth consecutive chunk of eligible files.
    WHILE lcount > 0 LOOP
        SELECT r.purgestart, r.purgeend INTO lpurgestart, lpurgeend
          FROM taps.getnextpurgerange(lpurgeend + 1) r;
        lcount := lcount - 1;
    END LOOP;

    IF lpurgestart = 0 AND lpurgeend = 0 THEN
        INSERT INTO taps.log (datetime, appl, text)
        VALUES (clock_timestamp(), sappl, ljobnumber || ' - NO FILES TO PURGE');
        COMMIT;
        RETURN;
    END IF;

    INSERT INTO taps.log (datetime, appl, text)
    VALUES (clock_timestamp(), sappl, 'PURGE STARTED FOR FILES ' || lpurgestart || ' TO ' || lpurgeend);
    COMMIT;

    CALL taps.purgefilebyrange(lpurgestart, lpurgeend, ljobnumber);

    INSERT INTO taps.log (datetime, appl, text)
    VALUES (clock_timestamp(), sappl, 'PURGE ENDED FOR FILES ' || lpurgestart || ' TO ' || lpurgeend);
    COMMIT;
END;
$$;


-- 1e. Re-apply grants captured in 0a (example - replace role name):
-- GRANT EXECUTE ON PROCEDURE taps.purgejob(integer)                            TO <cron_role>;
-- GRANT EXECUTE ON PROCEDURE taps.purgefilebyrange(integer, integer, integer)  TO <cron_role>;
-- GRANT EXECUTE ON PROCEDURE taps.purgefile(integer)                           TO <cron_role>;
-- GRANT EXECUTE ON FUNCTION  taps.getnextpurgerange(integer)                   TO <cron_role>;
-- The cron role also needs DELETE on the 14 taps_split tables (procedures run as invoker).

COMMIT;


/* ---------------------------------------------------------------------
   2. POST-DEPLOY TESTS (UAT)
   --------------------------------------------------------------------- */

-- 2a. Dry run - which files would job 1 / 2 / 3 take today? (read-only)
SELECT * FROM taps.getnextpurgerange(1);

-- 2b. Single file end-to-end (pick a small file from 2a's range)
-- CALL taps.purgefile(<filenumber>);
-- SELECT * FROM taps.log WHERE appl = 'DEBUG' ORDER BY datetime DESC LIMIT 30;

-- 2c. Full job
-- CALL taps.purgejob(1);
-- SELECT * FROM taps.log WHERE datetime > now() - interval '1 day' ORDER BY datetime;
