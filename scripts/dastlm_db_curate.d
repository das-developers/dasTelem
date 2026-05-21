#!/usr/bin/env dub
/+ dub.sdl:
   name "dastlm_db_curate"
   dependency "dpq2" version="*" path="../../dpq2"
   dependency "das2" version="*" path="../../das2D"
   dependency "dastelem" version="*" path="../"
   subConfiguration "dpq2" "static"
   subConfiguration "das2" "spice"
+/

// Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
//
// This file is part of dasTelem, a space mission telemetry handling system
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//    http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

/* ************************************************************************* *
 * dastlm_db_curate: dasTelem database curation tool.
 *
 * AUTHOR:
 *   Chris Piker <chris-piker@uiowa.edu> via Claude Opus 4.7
 *
 * USE CASE
 * --------
 * Not every dasTelem deployment has PostgreSQL streaming replication
 * available -- institutional IT may not allow it, or a downstream
 * database may want to build off a telemetry base while adding its
 * own tables (e.g. tracers_sci layers an "sci" schema on top of the
 * dasTelem "public" schema). In those cases the operationally cheap
 * path to sync new bulk telemetry is: pg_dump -Fd on the upstream,
 * ship the directory, restore + selective merge on the downstream.
 * This program is the downstream half of that workflow as a set of
 * curation subcommands.
 *
 * SUBCOMMANDS
 * -----------
 *   stage  BACKUP_DIR TEMP_DB           Create TEMP_DB and restore the
 *                                       pg_dump directory backup into it.
 *                                       Optional --source TAG records the
 *                                       upstream identity in TEMP_DB's
 *                                       stage_manifest_t for later forensics.
 *                                       Optional --target-hint TARG_DB
 *                                       records the intended merge target.
 *                                       No safety gates here -- stage is a
 *                                       general dasTelem-shaped restore.
 *   diff   TEMP_DB TARG_DB              Compare TEMP_DB against TARG_DB:
 *                                       run safety gates and print per-table
 *                                       row-count deltas. Read-only.
 *   merge  TEMP_DB TARG_DB              Merge in-scope rows from TEMP_DB
 *                                       into TARG_DB. Re-runs safety gates;
 *                                       refuses on failure unless --force.
 *                                       Writes audit rows to merge_t and
 *                                       merge_tbl_t in TARG_DB.
 *   scope                               Print the in-scope dasTelem table
 *                                       universe and exit.
 *   help                                Print top-level help.
 *
 * The split into subcommands serves three purposes:
 *   1. pg_hba.conf often restricts which database names accept remote
 *      connections; operator-controlled TEMP_DB fits the allow list.
 *   2. Careful DBAs want to inspect a staged DB before merging; this
 *      makes that the default workflow.
 *   3. Future admin verbs (cleanup, verify, schema-diff) can join the
 *      same program without restructuring.
 *
 * stage is intentionally simple -- it does not need to know the target.
 * That makes stage useful as a standalone "stand up a fresh dasTelem-
 * shaped DB from a backup" primitive (for testing, inspection, or any
 * non-merge purpose). The trade-off is that bulk data is restored even
 * if a subsequent diff would have refused on a version/schema mismatch;
 * for the same-version contract this is rare, and 'diff' run immediately
 * after stage is the cheap way to verify.
 *
 * TEMP_DB and TARG_DB are positional dbname args (explicit beats
 * implicit). Cluster connection info (host, port, user, password)
 * comes from $DASTELEM with -U/-H/-p overrides. See CLUSTER CONNECTION
 * below.
 *
 * ASSUMPTIONS AND CONTRACT
 * ------------------------
 * Designed for one specific case: merging from another dasTelem
 * database of the SAME dasTelem schema version. If schemas differ,
 * that is a database-administrator problem to fix (typically by
 * upgrading the lagging side's dasTelem load); this program refuses
 * to merge and reports what diverged, but it does not auto-reconcile
 * and does not generate migration scripts.
 *
 * Other assumptions:
 *   - The curator role (from $DASTELEM / -U) has CREATEDB (for stage),
 *     CREATE on public (for auto-creating any in-scope tables missing
 *     from target during merge), and INSERT/UPDATE on the in-scope
 *     universe of public.* tables on TARG_DB.  tlm_curator (defined
 *     in deps/dastelem/sql/common.sql) is the standard fit.  Note this
 *     role is intentionally NOT a superuser and NOT the owner of any
 *     mission DB -- 'drop database TARG_DB' from this role fails, which
 *     is a small but real safety net.
 *   - No other process is concurrently writing to the in-scope tables
 *     on TARG_DB during a merge. Postgres row-level locks make a
 *     concurrent writer technically safe but throughput-wasteful; we
 *     do not engineer for it.
 *   - The pg_restore backup was produced by pg_dump -Fd against a
 *     dasTelem-managed database. Other dump formats are out of scope.
 *
 * POLICY: SOURCE WINS, NEVER DELETE
 * ---------------------------------
 * For row-level overlap between TEMP_DB (source) and TARG_DB (target)
 * during a merge:
 *   - L0 bulk tables (matching 'l0%_t'): ON CONFLICT (tt2k) DO NOTHING.
 *     TT2000 is unique per spacecraft by construction; the same tt2k
 *     on both sides refers to the same packet. Source never overwrites
 *     existing bulk rows.
 *   - Metadata tables (everything else in scope): ON CONFLICT (pk)
 *     DO UPDATE SET <every non-PK column from EXCLUDED>. Source wins.
 *     PKs are read from pg_constraint at runtime per table so we are
 *     not hardcoding them.
 *
 * Target-only rows are never deleted from any table. A downstream
 * database that has added its own rows to dasTelem-managed metadata
 * tables (e.g. additional inst_t entries for project-specific hardware)
 * keeps those rows across every merge.
 *
 * Tables in public that are not recognized as dasTelem-managed (e.g.
 * tracers_sci's leading-underscore _cal_* tables, or any non-dasTelem
 * project tables) are not touched. Same for everything in schemas
 * other than public.
 *
 * IN-SCOPE TABLE UNIVERSE
 * -----------------------
 * Static names compiled from these SQL files in deps/dastelem/sql:
 *   common.sql     -- tt2k_seg_t, version_t, mis_prop_t
 *   hardware.sql   -- inst_t, inst_prop_t, inst_model_t,
 *                     inst_model_prop_t, asm_t, asm_prop_t,
 *                     asm_member_t
 *   level0.sql     -- pkt_base_t, pkt_hdr_t, pkt_type_t,
 *                     pkt_type_prop_t
 *   level1.sql     -- ds_t, ds_prop_t, ds_dim_t, ds_dim_prop_t,
 *                     ds_var_t, ds_var_prop_t, ds_var_chan_t,
 *                     pkt_subcom_t
 *   quicklook.sql  -- cal_frame_t, cal_compsys_t, cal_frame_prop_t,
 *                     cal_dim_prop_t, cal_var_t, cal_var_prop_t
 *
 * Dynamic names: any table in public matching the l0_*_t pattern
 * produced by level0.sql's l0table() naming function
 *   ('l0' || instrument || '_' || model || '_x' || hex(l0id) || '_t').
 *
 * Foreign-key ordering: the static groups are listed in TABLES_* below
 * in dependency-safe order; auto-creation of source-only tables during
 * merge walks the list in order so FK targets precede referencers.
 *
 * Excluded: level2.sql (tset_*) and monitor.sql (mon_*) are not yet
 * fully implemented in dasTelem and are out of scope. The merge_t /
 * merge_tbl_t tracking tables are also out of scope (populated by this
 * program, not synced by it).
 *
 * Excluded by category: views, functions, triggers, sequences. These
 * are dasTelem CODE rather than DATA, kept in version control and
 * loaded from the SQL files via the standard psql -f path.
 *
 * STAGE_MANIFEST_T (lives in TEMP_DB only, written by stage)
 * ---------------------------------------------------------
 * stage creates a stage_manifest_t table inside TEMP_DB's public
 * schema and writes a single row recording what was staged. This is
 * NOT a dasTelem-end-state table -- it does not appear in common.sql
 * and lives only in temp databases. Defined by STAGE_MANIFEST_SQL in
 * this source file.
 *
 * Columns:
 *   backup_dir   text not null       absolute path of the input dir
 *   source_tag   text                 optional --source TAG on stage
 *   target_hint  text                 optional --target-hint TARG_DB
 *   staged_at    timestamp            when stage finished (UTC)
 *
 * diff reads stage_manifest_t for forensic context (prints source_tag
 * and target_hint as part of its output header). merge reads it to
 * populate merge_t.src_db: if source_tag is set, that becomes src_db;
 * otherwise the fallback is 'pgrestore:' || backup_dir. merge also
 * compares its cmdline TARG_DB against target_hint and warns (but does
 * not refuse) if they disagree.
 *
 * SAFETY GATES (run by diff and merge, not by stage)
 * --------------------------------------------------
 * Two checks run before any merge writes target rows:
 *
 * 1. VERSION CHECK -- primary contract enforcement. Both sides have a
 *    version_t row for item='dasTelem'. Mismatch -> exit 4 with a
 *    short diagnostic:
 *      ERROR: dasTelem version mismatch
 *        source:  0.6.1   (in TEMP_DB tlm_scratch)
 *        target:  0.6.0   (in TARG_DB tracers_sci)
 *      Upgrade the lagging side and re-stage. Use --force to merge
 *      anyway (not recommended).
 *
 * 2. SCHEMA-EQUALITY CHECK -- belt-and-suspenders. Queries
 *    information_schema.columns on both sides for every in-scope
 *    table present in both. Any divergence in column names, types,
 *    or ordering is collected and reported. Non-empty diff fails the
 *    run with exit 4 unless --force.
 *
 * diff runs both gates, prints any report, then prints row-count
 * deltas for tables that still match -- it never refuses. merge
 * runs both gates and refuses on failure unless --force.
 *
 * MISMATCH REPORT FORMAT
 * ----------------------
 * On stderr (and optionally --report-out PATH), per-table sections
 * laying out target-missing columns, source-missing columns, and
 * type/order differences. Each finding is paired with a "Consider:"
 * line suggesting a plausible ALTER TABLE or SQL reload. We propose
 * remediation; we do not claim to know the correct one. The DBA
 * decides whether to ALTER, reload, or revert dasTelem. Type changes
 * flag widening vs narrowing data-loss risk.
 *
 * Example fragment:
 *   ds_var_t
 *     Target is missing columns present in source:
 *       use_cdf_id_format  varchar(32) not null
 *         Consider: ALTER TABLE ds_var_t ADD COLUMN use_cdf_id_format
 *                   varchar(32) NOT NULL DEFAULT '';
 *         Or reload deps/dastelem/sql/level1.sql via tagged migration.
 *     Type or ordering differences:
 *       enc:  source varchar(6), target varchar(8)
 *         Consider: ALTER TABLE ds_var_t ALTER COLUMN enc TYPE
 *                   varchar(8);
 *         (Widening only -- narrowing risks data loss.)
 *
 * BINARY COPY FORMAT NOTE
 * -----------------------
 * The byte stream produced by "COPY tbl TO STDOUT (FORMAT binary)" is
 * the standard PGCOPY binary wire format. It is exactly what dpq2's
 * putCopyData expects on the receiving "COPY tbl FROM STDIN (FORMAT
 * binary)" side. We splice the raw bytes through; we never decode
 * tuples. See telem_tis/source/tracers/telemdb.d:540-615 for a worked
 * example of synthesizing this format tuple-by-tuple. Binary requires
 * exact column-list and type agreement, which is why SAFETY GATE 2
 * exists.
 *
 * CLUSTER CONNECTION
 * ------------------
 * TEMP_DB and TARG_DB live on the same Postgres cluster (per the
 * pg_hba.conf rationale; cross-cluster sync is out of scope). Cluster
 * components come from:
 *
 *   $DASTELEM env var          libpq connection string (host, port,
 *                              user, password, optional dbname).
 *   -U USER                    override user.
 *   -H HOST                    override host. Uppercase -- lowercase
 *                              -h is help, deliberately differing
 *                              from psql.
 *   -p PORT                    override port.
 *
 * The dbname components of TEMP_DB and TARG_DB are always positional
 * args -- explicit beats implicit. If $DASTELEM carries a dbname it
 * is ignored for the purposes of TEMP_DB / TARG_DB resolution. The
 * password from $DASTELEM (if present) is passed via PGPASSWORD to
 * subprocesses.
 *
 * Password scrubbing: any password in $DASTELEM is stripped before
 * being written to merge_t.cmdline. The cmdline reconstructs the
 * invocation with any password replaced by '***'.
 *
 * EXECUTION OUTLINE (stage)
 * -------------------------
 *   1. Parse args (BACKUP_DIR, TEMP_DB positionals; --source TAG and
 *      --target-hint TARG_DB optional).
 *   2. Resolve cluster from $DASTELEM and -U/-H/-p overrides.
 *   3. createdb TEMP_DB on the cluster.
 *   4. pg_restore -Fd -j N (full restore, both sections) into TEMP_DB.
 *      Errors from pg_restore on missing roles / btree_gist / ACL
 *      grants are the known-harmless set; logged at warn but do not
 *      abort.
 *   5. Connect to TEMP_DB and issue the CREATE TABLE + INSERT for
 *      stage_manifest_t: backup_dir = abspath(BACKUP_DIR),
 *      source_tag = --source value or NULL,
 *      target_hint = --target-hint value or NULL,
 *      staged_at = now() at time zone 'utc'.
 *   6. Print TEMP_DB name and a one-line "ready for diff/merge" hint.
 *      Exit 0.
 *
 * Cleanup: TEMP_DB is operator-controlled. stage never drops it. The
 * operator runs 'dropdb TEMP_DB' (or 'merge --drop-stage') when done.
 *
 * EXECUTION OUTLINE (diff)
 * ------------------------
 *   1. Parse args (TEMP_DB, TARG_DB positionals).
 *   2. Resolve cluster.
 *   3. Connect to TEMP_DB and read stage_manifest_t (if present) for
 *      forensic context to print at the top of the report.
 *   4. Run VERSION CHECK and SCHEMA-EQUALITY CHECK. Print mismatch
 *      report if any (and --report-out PATH). diff does not refuse;
 *      it always reports what it can.
 *   5. For each in-scope table that exists on both sides and matches
 *      schemas, SELECT count(*) on both sides plus an anti-join count
 *      to estimate how many source rows a merge would actually insert.
 *   6. Print a tabular report:
 *        table     src_rows   tgt_rows   delta    would_insert
 *        l0...     12345      11000      +1345    1345
 *        ...
 *   7. Exit 0.
 *
 * diff is read-only on both DBs. No audit rows written.
 *
 * EXECUTION OUTLINE (merge)
 * -------------------------
 *   1. Parse args (TEMP_DB, TARG_DB positionals).
 *   2. Resolve cluster.
 *   3. Connect to TEMP_DB and read stage_manifest_t. If target_hint
 *      is set and disagrees with the cmdline TARG_DB, warn (but do
 *      not refuse). Compute src_db = source_tag if set, else
 *      'pgrestore:' || backup_dir.
 *   4. Connect to TARG_DB. CREATE TABLE IF NOT EXISTS merge_t,
 *      merge_tbl_t (so first-run is automatic on TARG_DBs loaded
 *      before these tables were defined).
 *   5. Run VERSION CHECK and SCHEMA-EQUALITY CHECK. Mismatch ->
 *      exit 4 unless --force.
 *   6. Resume check: SELECT the most-recent merge_t row with src_db
 *      matching the value computed in step 3. If it exists and
 *      status='started', reuse its run_id and treat its merge_tbl_t
 *      completed rows as already-done. Otherwise INSERT a fresh
 *      'started' merge_t row.
 *   7. Classify tables. For source-only in-scope tables: pg_dump
 *      --schema-only -t name from TEMP_DB, psql into TARG_DB, in FK
 *      order so referenced tables come first.
 *   8. For each in-scope table to merge (skipping ones already
 *      'completed' in the current run_id, per step 6), on a single
 *      TARG_DB connection, ONE TRANSACTION per table:
 *      BEGIN
 *      SET LOCAL synchronous_commit=off
 *      SET LOCAL maintenance_work_mem='2GB'
 *      INSERT a merge_tbl_t row with status='started' (FK to merge_t)
 *      CREATE TEMP TABLE stage (LIKE target_table INCLUDING DEFAULTS)
 *      Open psql subprocess on TEMP_DB:
 *        COPY public.tbl TO STDOUT WITH (FORMAT binary)
 *      Stream stdout into dpq2 putCopyData against:
 *        COPY pg_temp.stage FROM STDIN WITH (FORMAT binary)
 *      Class-specific INSERT ... SELECT FROM stage ON CONFLICT ...
 *      UPDATE merge_tbl_t row with counts + status='completed'
 *      COMMIT
 *   9. UPDATE merge_t: completed_at, status='completed' if all
 *      tables completed, 'failed' if any did.
 *  10. Print run summary from merge_tbl_t.
 *  11. If --drop-stage: dropdb TEMP_DB.
 *
 * Per-table failure: the data txn rolls back (rolling back the
 * 'started' merge_tbl_t row with it); the loop then INSERTs a fresh
 * 'failed' merge_tbl_t row with error_msg in a separate short
 * transaction so the failure is recorded in the audit history, and
 * continues with the next table.
 *
 * Resume after crash: re-run 'merge TEMP_DB TARG_DB' against the same
 * TEMP_DB. Step 6 reuses the prior run_id and step 8 skips tables
 * already 'completed'. No flag required; merge is restart-safe by
 * design.
 *
 * EXIT CODES
 * ----------
 *   0   success
 *   3   merge ran but at least one in-scope table failed; merge_t
 *       status='failed'; per-table status in merge_tbl_t
 *   4   safety gate refused (version or schema mismatch); use --force
 *       to override
 *  13   bad command-line arguments
 *
 * FUNCTION STUBS (filled in over subsequent revisions)
 * ----------------------------------------------------
 *   resolveCluster(u, h, p)            parse $DASTELEM + -U/-H/-p
 *   ensureMergeTables(target)          CREATE TABLE IF NOT EXISTS
 *   createTempDb(cluster, name)        createdb against cluster
 *   restoreFull(cluster, temp,         pg_restore (full) into TEMP_DB
 *               srcPath, nJobs)
 *   writeStageManifest(temp, dir,      INSERT into stage_manifest_t
 *                      sourceTag, hint)
 *   readStageManifest(temp)            SELECT from stage_manifest_t
 *   openConn(cluster, dbname)          dpq2 Connection
 *   checkVersions(temp, target)        gate 1; version_t comparison
 *   classifyTables(temp, target)       returns ClassifiedTables
 *   compareSchemas(temp, target,       gate 2; info_schema column diff
 *                  tables)
 *   reportMismatches(diffs, reportOut) pretty-print stderr + opt. file
 *   beginOrResumeRun(target, srcDb,    INSERT 'started' merge_t or
 *                    cmdline)          reuse existing one
 *   createMissingTables(cluster, temp, pg_dump --schema-only + psql
 *                       target, names)  for each source-only table
 *   mergeBulkTable(temp, target,       COPY-pipe + staging merge for
 *                  runId, table)        one l0_*_t table
 *   mergeMetaTable(temp, target,       same, but ON CONFLICT DO UPDATE
 *                  runId, table)
 *   countDeltas(temp, target, tables)  diff subcommand row-count report
 *   finishRun(target, runId, status)   UPDATE merge_t completed_at,...
 *   reportSummary(target, runId)       post-merge console report
 *   dropTempDb(cluster, temp)          merge --drop-stage helper
 * ************************************************************************* */

import core.stdc.stdlib:      exit;
import core.time:             MonoTime;
import std.algorithm:         canFind, endsWith, min, sort, startsWith;
import std.array:             array, join, replicate;
import std.conv:              to;
import std.datetime:          Clock, SysTime, UTC;
import std.file:              DirEntry, SpanMode, dirEntries, exists, isDir,
                              mkdirRecurse, tempDir;
import std.format:            format;
import std.json:              JSONOptions, JSONValue, parseJSON, toJSON;
import std.parallelism:       totalCPUs;
import std.path:              absolutePath, baseName, buildPath;
import std.process:           Config, Pid, Redirect, environment, pipeProcess,
                              spawnProcess, wait;
import std.stdio:             File, stderr, stdin, stdout, writef, writefln,
                              writeln;
import std.string:            empty, indexOf, split;

import das2.log:              loglevel, infof, warnf, errorf;
import das2.producer:         getCmdOpts;
import das2.time:             DasTime;

// Re-exports dpq2's Connection plus dasTelem-side helpers; matches the
// pattern used by the other dastlm_* scripts.
import dastelem.dbase:        Connection, as;

/* ************************************************************************* */
/* Constants and in-scope table definitions                                  */

private enum string DEF_CLUSTER_ENV = "DASTELEM";
private enum string PROG_NAME       = "dastlm_db_curate";

// pg_dump gzip's data so more cores will run faster with multiple
// tables.  Roughly 1/4'th CPU capacity respects other users, but
// may still saturate the disk, adjust based on observations over time.
private int defaultJobs(){
	auto n = totalCPUs;
	return n < 4 ? 1 : cast(int)(n / 4);
}

// Version of the dastlm.json save manifest format emitted by cmdSave.
// Bump to 0.2 when L2-table fields are added, 1.0 once the format
// stabilizes after first real-world iteration.
private enum string SAVE_FMT_VERSION = "0.1";

// Static in-scope tables, grouped by source SQL file. Order within a
// group MATTERS for the auto-create path: FK targets must be created
// before tables that reference them. The grouped order below mirrors
// the SQL file load order (common -> hardware -> level0 -> level1 ->
// quicklook), which is the safe direction for FK deps.

private enum string[] TABLES_COMMON = [
	"tt2k_seg_t",
	"version_t",
	"mis_prop_t",
];

private enum string[] TABLES_HARDWARE = [
	"asm_t",
	"asm_prop_t",
	"inst_t",
	"inst_prop_t",
	"inst_model_t",
	"inst_model_prop_t",
	"asm_member_t",
];

private enum string[] TABLES_LEVEL0 = [
	"pkt_base_t",
	"pkt_type_t",
	"pkt_type_prop_t",
	"pkt_hdr_t",
];

private enum string[] TABLES_LEVEL1 = [
	"ds_t",
	"ds_prop_t",
	"ds_dim_t",
	"ds_dim_prop_t",
	"ds_var_t",
	"ds_var_prop_t",
	"ds_var_chan_t",
	"pkt_subcom_t",
];

private enum string[] TABLES_QUICKLOOK = [
	"cal_frame_t",
	"cal_compsys_t",
	"cal_frame_prop_t",
	"cal_dim_prop_t",
	"cal_var_t",
	"cal_var_prop_t",
];

// Pattern (SQL LIKE) that identifies L0 bulk tables produced by
// l0table() in level0.sql. Tables matching this are dynamic and
// discovered at runtime by querying information_schema on both
// sides; they get the ON CONFLICT DO NOTHING policy on tt2k.
private enum string L0_BULK_LIKE = "l0%\\_t";

// dasTelem-managed sequences.  pg_dump reads sequence current-values
// via 'SELECT last_value, is_called FROM <seq>' which needs SELECT on
// the sequence -- distinct from SELECT on the parent table.  Whenever
// a new bigserial / serial column joins the dasTelem schema, append
// its auto-created sequence name here AND add a 'grant select on <seq>
// to tlm_read' in common.sql.
private enum string[] SEQUENCES_DASTELEM = [
	"merge_t_run_id_seq",  // bigserial backing merge_t.run_id
];

private string[] allStaticTables(){
	return TABLES_COMMON ~ TABLES_HARDWARE ~ TABLES_LEVEL0
	     ~ TABLES_LEVEL1 ~ TABLES_QUICKLOOK;
}

// SQL for the stage_manifest_t table in TEMP_DB. Lives only in temp
// databases; not part of common.sql / dasTelem end-state schema. The
// 'if not exists' guards re-staging cleanly even though the typical
// path is a fresh createdb. Single-row in practice.
private enum string STAGE_MANIFEST_SQL = `
create table if not exists stage_manifest_t (
	backup_dir  text not null,
	source_tag  text,
	target_hint text,
	staged_at   timestamp without time zone not null
	            default(now() at time zone 'utc') primary key
);

comment on table stage_manifest_t is
'Single-row manifest written by dastlm_db_curate stage in TEMP_DB.
Records the input backup directory, the optional --source tag
identifying the upstream database, and the optional --target-hint
naming the intended target DB. Read by diff and merge for forensic
context and (for merge) to populate merge_t.src_db. Lives only in
the staged temp DB; not part of dasTelem end-state schema.';
`;

/* ************************************************************************* */
/* Cluster connection info, shared by all DB-touching subcommands            */

private struct ClusterInfo {
	string host;
	string port;
	string user;
	string password;  // never logged; passed via PGPASSWORD to subprocesses
}

// Hand-rolled libpq URI parser.  Handles the postgresql:// (and
// postgres://) URL form documented at:
//   https://www.postgresql.org/docs/current/libpq-connect.html
// Limitations: does not URL-decode percent-encoded values, ignores
// the dbname (positional in our CLI) and any ?query-string options.
// Upgrade path: switch to libpq's PQconninfoParse via derelict-pq for
// full coverage if a real-world conn string ever exceeds this scope.
private ClusterInfo parseConnUri(string sUri){
	ClusterInfo ci;
	string s = sUri;

	if(s.startsWith("postgresql://"))    s = s["postgresql://".length .. $];
	else if(s.startsWith("postgres://")) s = s["postgres://".length    .. $];
	else throw new Exception(
		"Unsupported connection string: expected scheme postgresql:// "~
		"or postgres://, got: " ~ sUri
	);

	// Drop ?query-string and #fragment if present.
	auto qIdx = s.indexOf('?');
	if(qIdx >= 0) s = s[0 .. qIdx];
	auto hIdx = s.indexOf('#');
	if(hIdx >= 0) s = s[0 .. hIdx];

	// userinfo (user or user:password) appears before '@'.
	auto atIdx = s.indexOf('@');
	if(atIdx >= 0){
		string sUserInfo = s[0 .. atIdx];
		s = s[atIdx + 1 .. $];
		auto cIdx = sUserInfo.indexOf(':');
		if(cIdx >= 0){
			ci.user     = sUserInfo[0 .. cIdx];
			ci.password = sUserInfo[cIdx + 1 .. $];
		} else {
			ci.user = sUserInfo;
		}
	}

	// host[:port][/dbname].  dbname is ignored (positional on our CLI).
	auto slashIdx = s.indexOf('/');
	string sHostPort = slashIdx >= 0 ? s[0 .. slashIdx] : s;
	auto pIdx = sHostPort.indexOf(':');
	if(pIdx >= 0){
		ci.host = sHostPort[0 .. pIdx];
		ci.port = sHostPort[pIdx + 1 .. $];
	} else {
		ci.host = sHostPort;
	}

	return ci;
}

// Reads $DASTELEM, parses it, applies -U/-H/-p overrides, validates
// the result.  Returns ClusterInfo on success; throws with a -h-
// flavored message on missing required fields.  Port defaults to
// "5432" when unset on either side.
private ClusterInfo resolveCluster(string sUser, string sHost, string sPort){
	ClusterInfo ci;

	string sEnv = environment.get(DEF_CLUSTER_ENV, "");
	if(!sEnv.empty) ci = parseConnUri(sEnv);

	if(!sUser.empty) ci.user = sUser;
	if(!sHost.empty) ci.host = sHost;
	if(!sPort.empty) ci.port = sPort;

	if(ci.port.empty) ci.port = "5432";

	if(ci.host.empty) throw new Exception(
		"Cluster host not set.  Provide $"~DEF_CLUSTER_ENV~
		" (e.g. postgresql://user@host:port/...) or use -H HOST."
	);
	if(ci.user.empty) throw new Exception(
		"Cluster user not set.  Provide $"~DEF_CLUSTER_ENV~
		" (e.g. postgresql://user@host:port/...) or use -U USER."
	);

	return ci;
}

// Verifies the backup directory is shaped and accessible for pg_restore
// before we touch the cluster.  Catches the common operator-trip: dump
// directory present but files unreadable (wrong owner, restrictive perms,
// stale NFS mount, etc.).  Throws on any failure so cmdStage's outer
// try/catch surfaces a clean error without having already created the
// temp DB.
//
// Checks:
//   1. Path exists and is a directory.
//   2. toc.dat is present (the manifest pg_dump -Fd writes; absence
//      means this is either not a -Fd dump, or it is corrupt).
//   3. Every regular file in the directory yields at least one byte on
//      a sample read.  Slow on enormous backups would be a concern but
//      this is open()+read(1byte) per file, milliseconds for 100s of
//      files, well under the cost of even the createdb that follows.
private void preflightBackupDir(string sPath){
	if(!sPath.exists)
		throw new Exception("Backup directory does not exist: " ~ sPath);
	if(!sPath.isDir)
		throw new Exception(
			"Backup path is not a directory: " ~ sPath ~
			" (pg_dump -Fd produces a directory; the -Fc custom-format "~
			"single-file dump is not supported by this tool)"
		);

	string sToc = buildPath(sPath, "toc.dat");
	if(!sToc.exists)
		throw new Exception(
			"No toc.dat in " ~ sPath ~ " -- not a pg_dump -Fd directory?"
		);

	string[] aUnreadable;
	size_t nChecked = 0;
	foreach(DirEntry e; dirEntries(sPath, SpanMode.shallow)){
		if(!e.isFile) continue;
		nChecked++;
		try {
			auto f = File(e.name, "rb");
			scope(exit) f.close();
			ubyte[1] aBuf;
			f.rawRead(aBuf[]);
		} catch(Exception ex){
			aUnreadable ~= e.name;
		}
	}

	if(aUnreadable.length > 0){
		enum size_t MAX_LIST = 5;
		string sPreview;
		if(aUnreadable.length <= MAX_LIST){
			sPreview = aUnreadable.join("\n  ");
		} else {
			sPreview = aUnreadable[0 .. MAX_LIST].join("\n  ") ~
			           format("\n  ... and %d more", aUnreadable.length - MAX_LIST);
		}
		throw new Exception(format(
			"%d of %d file(s) in %s could not be read -- check ownership "~
			"and mode bits:\n  %s",
			aUnreadable.length, nChecked, sPath, sPreview
		));
	}

	infof("preflight: %s OK (toc.dat present, %d data file(s) readable)",
	      sPath, nChecked);
}

// Does the named database exist on the cluster?  Single SELECT against
// pg_database from sConnectDb -- doesn't connect to the target itself,
// so this works even if pg_hba denies the target.
private bool tempDbExists(ClusterInfo cluster, string sTempDb,
                          string sConnectDb){
	string sConn = sConnectDb.empty ? "postgres" : sConnectDb;

	string[string] params;
	params["host"]   = cluster.host;
	params["port"]   = cluster.port;
	params["user"]   = cluster.user;
	params["dbname"] = sConn;
	if(!cluster.password.empty) params["password"] = cluster.password;

	auto conn = new Connection(params);
	scope(exit) destroy(conn);

	auto res = conn.exec(format(
		"SELECT 1 FROM pg_database WHERE datname = %s",
		conn.escapeLiteral(sTempDb)
	));
	return res.length > 0;
}

// Does the named database have stage_manifest_t in its public schema?
// Connect to the target DB and check information_schema.tables.  The
// marker is sufficient: stage_manifest_t is created ONLY by cmdStage
// (it isn't defined in common.sql or any other SQL file), so its
// presence is a strong "this was a prior stage DB" signal.
//
// Returns false on connection failure -- a TEMP_DB we can't connect to
// is one we treat as "unknown, refuse to drop" rather than guessing.
private bool isStageDb(ClusterInfo cluster, string sTempDb){
	try {
		string[string] params;
		params["host"]   = cluster.host;
		params["port"]   = cluster.port;
		params["user"]   = cluster.user;
		params["dbname"] = sTempDb;
		if(!cluster.password.empty) params["password"] = cluster.password;

		auto conn = new Connection(params);
		scope(exit) destroy(conn);

		auto res = conn.exec(
			"SELECT 1 FROM information_schema.tables "~
			"WHERE table_schema='public' AND table_name='stage_manifest_t'"
		);
		return res.length > 0;
	} catch(Exception){
		return false;
	}
}

// Read the most recent stage_manifest_t row for forensic logging
// before we drop the DB.  Best-effort -- if the row is missing or
// unreadable we just return empty strings.
private void logPriorStage(ClusterInfo cluster, string sTempDb){
	try {
		string[string] params;
		params["host"]   = cluster.host;
		params["port"]   = cluster.port;
		params["user"]   = cluster.user;
		params["dbname"] = sTempDb;
		if(!cluster.password.empty) params["password"] = cluster.password;

		auto conn = new Connection(params);
		scope(exit) destroy(conn);

		auto res = conn.exec(
			"SELECT backup_dir, COALESCE(source_tag, ''), staged_at::text "~
			"FROM stage_manifest_t ORDER BY staged_at DESC LIMIT 1"
		);
		if(res.length > 0){
			infof("  prior stage was %s from %s%s",
			      res[0][2].as!string,
			      res[0][0].as!string,
			      res[0][1].as!string.empty
			          ? ""
			          : " (source_tag: " ~ res[0][1].as!string ~ ")");
		}
	} catch(Exception){ /* best-effort logging only */ }
}

// DROP DATABASE sTempDb from sConnectDb.  Mirrors createTempDb's
// connect-elsewhere-and-act-on-target pattern.  Fails loudly via libpq's
// own error if the role can't drop (not owner; IS_TEMPLATE protection;
// active connections; etc.) -- all of which are valid safety signals.
private void dropTempDb(ClusterInfo cluster, string sTempDb,
                        string sConnectDb){
	string sConn = sConnectDb.empty ? "postgres" : sConnectDb;

	string[string] params;
	params["host"]   = cluster.host;
	params["port"]   = cluster.port;
	params["user"]   = cluster.user;
	params["dbname"] = sConn;
	if(!cluster.password.empty) params["password"] = cluster.password;

	infof("dropping prior stage db: %s on %s:%s as %s",
	      sTempDb, cluster.host, cluster.port, cluster.user);

	auto conn = new Connection(params);
	scope(exit) destroy(conn);

	string sQuotedName = conn.escapeIdentifier(sTempDb);
	conn.exec(format("DROP DATABASE %s", sQuotedName));

	infof("dropped: %s", sTempDb);
}

// Issues 'CREATE DATABASE sTempDb WITH ENCODING UTF8 TEMPLATE template0'
// against the cluster via libpq (dpq2).  Connects to sConnectDb for
// the duration of the statement (defaults to "postgres" -- override with
// --connect-db when pg_hba blocks the curator on the system DBs and
// you'd rather route through a mission DB).  Identifier safety via
// PQescapeIdentifier.  Throws on connect or exec failure with libpq's
// structured error message.
//
// Note CREATE DATABASE cannot run inside a transaction; dpq2's exec()
// is in autocommit mode by default, which is exactly what we want.
private void createTempDb(ClusterInfo cluster, string sTempDb,
                          string sConnectDb){
	string sConn = sConnectDb.empty ? "postgres" : sConnectDb;

	string[string] params;
	params["host"]   = cluster.host;
	params["port"]   = cluster.port;
	params["user"]   = cluster.user;
	params["dbname"] = sConn;
	if(!cluster.password.empty) params["password"] = cluster.password;

	infof("createdb (via libpq): %s on %s:%s as %s -- connect db: %s",
	      sTempDb, cluster.host, cluster.port, cluster.user, sConn);

	auto conn = new Connection(params);
	scope(exit) destroy(conn);

	string sQuotedName = conn.escapeIdentifier(sTempDb);
	conn.exec(format(
		`CREATE DATABASE %s WITH ENCODING 'UTF8' TEMPLATE template0`,
		sQuotedName
	));

	infof("temp db ready: %s", sTempDb);
}

// Compose the per-stage log file path:
//   $TMPDIR/dastlm/<backup_leaf>.<temp_db>.stage.log
// Including TEMP_DB in the name makes two parallel stages of the same
// backup to different target DBs each write to their own file -- no
// race-clobber.  Reusing the same (source, target) pair on a later
// run overwrites the prior log, which is what an operator would expect.
private string stageLogPath(string sBackupDir, string sTempDb){
	string sBase = baseName(absolutePath(sBackupDir));
	return buildPath(tempDir(), "dastlm",
	                 sBase ~ "." ~ sTempDb ~ ".stage.log");
}

// Read the last nLines of a log file as a string[].  Best-effort: on
// read failure we just return an empty array so the caller's tail-on-
// error code degrades to "log path printed but no inline tail."
private string[] tailLogLines(string sLogPath, size_t nLines){
	import std.file: readText;
	import std.string: splitLines;
	try {
		auto aLines = readText(sLogPath).splitLines();
		if(aLines.length <= nLines) return aLines;
		return aLines[$ - nLines .. $];
	} catch(Exception){
		return [];
	}
}

// Spawns 'pg_restore -Fd -j N -d TEMP_DB -h H -p P -U U BACKUP_DIR'.
// This is one of the irreducible subprocess calls -- libpq has no API
// for restoring a custom-format dump.  PGPASSWORD is passed through
// the same way as for any other libpq subprocess.
//
// pg_restore is noisy even on the happy path -- every restored object
// gets a line, plus the known-harmless errors (missing roles, btree_gist
// extension not installed, ACL grants on btree_gist functions; see
// docs/tracers_sci_db_update.md).  We redirect both stdout and stderr to
// sLogPath so the operator's terminal stays readable; on a non-zero exit
// we tail the last 30 lines to stderr for immediate context and point
// the operator at the full file.  Even on success the log path is logged
// so the operator can review warnings if curious.
private void restoreFull(ClusterInfo cluster, string sTempDb,
                         string sSrcPath, int nJobs, string sLogPath){
	string[] aCmd = ["pg_restore",
	                 "-h", cluster.host,
	                 "-p", cluster.port,
	                 "-U", cluster.user,
	                 "-d", sTempDb,
	                 "-Fd",
	                 "-j", nJobs.to!string,
	                 sSrcPath];

	infof("pg_restore: %s -> %s (%d parallel jobs)",
	      sSrcPath, sTempDb, nJobs);
	infof("  log: %s", sLogPath);

	// Ensure the parent directory of the log exists.
	import std.path: dirName;
	string sLogDir = dirName(sLogPath);
	if(!sLogDir.exists){
		try { mkdirRecurse(sLogDir); }
		catch(Exception e){
			throw new Exception(format(
				"could not create log directory %s: %s", sLogDir, e.msg
			));
		}
	}

	int nRc;
	{
		auto fLog = File(sLogPath, "w");
		scope(exit) fLog.close();

		if(!cluster.password.empty){
			string[string] env;
			foreach(k, v; environment.toAA()) env[k] = v;
			env["PGPASSWORD"] = cluster.password;
			auto pid = spawnProcess(aCmd, stdin, fLog, fLog, env, Config.none);
			nRc = wait(pid);
		} else {
			auto pid = spawnProcess(aCmd, stdin, fLog, fLog);
			nRc = wait(pid);
		}
	}

	if(nRc != 0){
		auto aTail = tailLogLines(sLogPath, 30);

		// Heuristic: pg_restore exits non-zero whenever ANY error is
		// encountered, even ones it itself classified as "ignored" and
		// continued past.  Its own summary line "errors ignored on
		// restore: N" is the signal that the restore completed despite
		// some issues.  If that's present AND no "ERROR:" / "FATAL:"
		// shows up alongside it, we trust pg_restore's own assessment
		// and downgrade to INFO.  Otherwise -- catastrophic failure or
		// ambiguous output (SIGKILL etc.) -- keep the WARN + tail.
		bool bHasIgnoredSummary = false;
		bool bHasSeriousError   = false;
		string sIgnoredCount;
		foreach(line; aTail){
			auto idx = line.indexOf("errors ignored on restore: ");
			if(idx >= 0){
				bHasIgnoredSummary = true;
				sIgnoredCount = line[idx +
				    "errors ignored on restore: ".length .. $];
			}
			if(line.indexOf("ERROR:") >= 0 ||
			   line.indexOf("FATAL:") >= 0){
				bHasSeriousError = true;
			}
		}

		if(bHasIgnoredSummary && !bHasSeriousError){
			infof("pg_restore complete (exit %d; %s errors ignored -- "~
			      "the dasTelem known-harmless set: btree_gist ACL "~
			      "revokes, missing roles)", nRc, sIgnoredCount);
		} else {
			warnf("pg_restore exited %d (full log: %s)", nRc, sLogPath);
			if(aTail.length > 0){
				stderr.writefln("--- last %d lines of pg_restore log ---",
				                aTail.length);
				foreach(line; aTail) stderr.writeln(line);
				stderr.writeln("--- end of pg_restore log tail ---");
			}
			warnf("These do not all look like the known-harmless set.  "~
			      "Drop %s and investigate.", sTempDb);
		}
	} else {
		infof("pg_restore complete");
	}
}

// Connects to TEMP_DB as the curator, issues STAGE_MANIFEST_SQL to
// create the stage_manifest_t table (idempotent via IF NOT EXISTS),
// then INSERTs a single row recording the backup directory, optional
// upstream source tag, and optional intended-target hint.  All via
// dpq2; identifier safety via escapeLiteral.
//
// backup_dir is stored as an absolute path so the manifest stays
// interpretable when the curator is reading it from a different
// working directory weeks later.
private void writeStageManifest(ClusterInfo cluster, string sTempDb,
                                string sBackupDir, string sSource,
                                string sTargetHint){
	string[string] params;
	params["host"]   = cluster.host;
	params["port"]   = cluster.port;
	params["user"]   = cluster.user;
	params["dbname"] = sTempDb;
	if(!cluster.password.empty) params["password"] = cluster.password;

	auto conn = new Connection(params);
	scope(exit) destroy(conn);

	conn.exec(STAGE_MANIFEST_SQL);

	string sAbs = absolutePath(sBackupDir);
	conn.exec(format(
		"INSERT INTO stage_manifest_t (backup_dir, source_tag, target_hint) "~
		"VALUES (%s, %s, %s)",
		conn.escapeLiteral(sAbs),
		sSource.empty     ? "NULL" : conn.escapeLiteral(sSource),
		sTargetHint.empty ? "NULL" : conn.escapeLiteral(sTargetHint)
	));

	infof("stage_manifest_t written: backup_dir=%s, source=%s, target-hint=%s",
	      sAbs,
	      sSource.empty     ? "NULL" : "'" ~ sSource ~ "'",
	      sTargetHint.empty ? "NULL" : "'" ~ sTargetHint ~ "'");
}

/* ************************************************************************* */
/* Top-level help                                                             */

private void printTopHelp(){
	writefln("%s - dasTelem database curation tool", PROG_NAME);

	writef("
USAGE  "~PROG_NAME~" SUBCOMMAND [args...]

DESCRIPTION
   Use this program to replicate dasTelem data between uncommunicating
   PostgreSQL servers, or to add dasTelem-specific metadata to standard
   PostgreSQL dumps. The usual workflow is:

      1. 'save' a chunk of telemetry, or all telemetry and tables
      2. copy the save set to the desired location
      3. 'stage' the data into a temporary DB for fast live merging
      4. 'diff' the temp against the target to see what will happen
      5. 'merge' the rows in temp into the target
      6. drop the temporary database

   This is not a stand-alone program; pg_dump and pg_restore must be on
   your $PATH for it to work.

SUBCOMMANDS
   save SOURCE_DB
      Create a dasTelem save directory containing a full or partial
      database backup. The output is a superset of pg_dump -Fd format.
      Partial-mode backups need to be restored using "~PROG_NAME~" stage.

   stage BACKUP_DIR TEMP_DB
      Creates a temporary database and restores a pg_dump or dastlm save
      directory into it. Optionally tags the upstream source and the
      intended target database for later merges. Temporary DBs are
      necessary for performance and safety.

   diff TEMP_DB TARG_DB
      Compares a staged temporary database to a target database and
      reports on row-count differences. This is a read-only operation.

   merge TEMP_DB TARG_DB
      Copy rows from a temporary database into a target database. If
      there is a dasTelem schema version mismatch, merging terminates
      early. It's safe to restart a merge operation that was disrupted.

   scope
      A help command. It prints the tables handled by merge operations.
      In general a save directory may contain tables not handled by
      'merge'.

   help
      This command does what you think it does.

ENVIRONMENT
");
	writef("  $%s supplies the libpq cluster connection (host, port, user,", DEF_CLUSTER_ENV);
	writef("
  password). Override components with -U USER, -H HOST (note uppercase),
  -p PORT. TEMP_DB and TARG_DB are always positional dbname args. Any
  dbname inside $DASTELEM is ignored.

EXIT CODES
  0   success
  3   merge ran but at least one table failed
  4   safety check failed; use --force to override (not recommended)
  13  bad command-line arguments

AUTHOR
  Chris Piker <chris-piker@uiowa.edu> and Claude Opus 4.7
");
}

/* ************************************************************************* */
/* Connection helper                                                          */

private Connection openConn(ClusterInfo cluster, string sDbName){
	string[string] params;
	params["host"]   = cluster.host;
	params["port"]   = cluster.port;
	params["user"]   = cluster.user;
	params["dbname"] = sDbName;
	if(!cluster.password.empty) params["password"] = cluster.password;
	return new Connection(params);
}

// CREATE TABLE IF NOT EXISTS for merge_t and merge_tbl_t.  Mirrors
// the schemas in deps/dastelem/sql/common.sql -- keep in sync.  Called
// at the start of cmdMerge so databases loaded before these tracking
// tables were defined self-heal on first merge.
private enum string ENSURE_MERGE_TABLES_SQL = `
create table if not exists merge_t (
	run_id       bigserial primary key,
	src_db       text not null,
	mode         text not null
	             check(mode in ('merge')),
	started_at   timestamp without time zone not null
	             default(now() at time zone 'utc'),
	completed_at timestamp without time zone,
	status       text not null
	             check(status in ('started','completed','failed')),
	error_msg    text,
	cmdline      text
);

create table if not exists merge_tbl_t (
	run_id        bigint not null
	              references merge_t(run_id) on delete cascade,
	target_table  text not null,
	src_rows      bigint,
	tgt_rows_pre  bigint,
	rows_inserted bigint,
	rows_updated  bigint,
	rows_skipped  bigint,
	started_at    timestamp without time zone not null
	              default(now() at time zone 'utc'),
	completed_at  timestamp without time zone,
	status        text not null
	              check(status in ('started','completed','failed','skipped')),
	error_msg     text,
	primary key (run_id, target_table)
);

grant select on merge_t              to tlm_read;
grant select on merge_t_run_id_seq   to tlm_read;
grant select on merge_tbl_t          to tlm_read;
`;

private void ensureMergeTables(Connection target){
	target.exec(ENSURE_MERGE_TABLES_SQL);
}

private string readSrcDbFromManifest(Connection temp){
	auto res = temp.exec(
		"SELECT COALESCE(source_tag, 'pgrestore:' || backup_dir) "~
		"FROM stage_manifest_t ORDER BY staged_at DESC LIMIT 1"
	);
	if(res.length == 0) return "<no stage_manifest_t row>";
	return res[0][0].as!string;
}

/* ************************************************************************* */
/* Merge support: types, safety gates, table classification                  */

private struct VersionCheckResult {
	string sSrcVersion;
	string sTargetVersion;
	bool   bAgree;
}

private struct ClassifiedTables {
	string[] aInBothStatic;  // metadata tables present on both sides
	string[] aInBothBulk;    // l0_*_t tables present on both sides
	string[] aSourceOnly;    // in-scope, in TEMP_DB but not TARG_DB
	string[] aTargetOnly;    // in-scope, in TARG_DB but not TEMP_DB
}

private struct SchemaDiff {
	string sTable;
	string[] aTargetMissing;  // cols in source but not target
	string[] aSourceMissing;  // cols in target but not source
	string[] aTypeDiff;       // cols whose types or length differ
}

private struct MergeResult {
	long src_rows;
	long tgt_rows_pre;
	long rows_inserted;
	long rows_skipped;
}

// SAFETY GATE 1.  Compare version_t.version for item='dasTelem' on both
// sides.  Returns the two versions and whether they agree; caller decides
// whether to refuse the merge based on --force.
private VersionCheckResult checkVersions(Connection temp, Connection target){
	VersionCheckResult r;

	auto srcRes = temp.exec(
		"SELECT version FROM version_t WHERE item = 'dasTelem'"
	);
	if(srcRes.length == 0)
		throw new Exception(
			"No 'dasTelem' row in TEMP_DB.version_t -- is the staged dump "~
			"actually from a dasTelem-managed database?"
		);
	r.sSrcVersion = srcRes[0][0].as!string;

	auto tgtRes = target.exec(
		"SELECT version FROM version_t WHERE item = 'dasTelem'"
	);
	if(tgtRes.length == 0)
		throw new Exception(
			"No 'dasTelem' row in TARG_DB.version_t -- is the target a "~
			"dasTelem-managed database?"
		);
	r.sTargetVersion = tgtRes[0][0].as!string;

	r.bAgree = (r.sSrcVersion == r.sTargetVersion);
	return r;
}

// Enumerate public-schema base tables on both sides and partition them
// by the in-scope universe defined in TABLES_* / L0_BULK_LIKE.
private ClassifiedTables classifyTables(Connection temp, Connection target){
	ClassifiedTables ct;

	enum string sQuery =
		"SELECT table_name FROM information_schema.tables "~
		"WHERE table_schema = 'public' AND table_type = 'BASE TABLE'";

	bool[string] aSrc;
	auto srcRes = temp.exec(sQuery);
	foreach(i; 0 .. srcRes.length){
		aSrc[srcRes[i][0].as!string] = true;
	}

	bool[string] aTgt;
	auto tgtRes = target.exec(sQuery);
	foreach(i; 0 .. tgtRes.length){
		aTgt[tgtRes[i][0].as!string] = true;
	}

	auto aStatic = allStaticTables();
	bool isStatic(string s){ return aStatic.canFind(s); }
	bool isBulk(string s){
		// Mirror L0_BULK_LIKE -- table names beginning with "l0" and
		// ending with "_t", excluding the static metadata tables (which
		// don't match this pattern anyway, but defensive).
		return s.startsWith("l0") && s.endsWith("_t") && !isStatic(s);
	}

	bool[string] aAll;
	foreach(k, _; aSrc) aAll[k] = true;
	foreach(k, _; aTgt) aAll[k] = true;

	foreach(sName, _; aAll){
		bool inSrc = (sName in aSrc) !is null;
		bool inTgt = (sName in aTgt) !is null;
		bool bStatic = isStatic(sName);
		bool bBulk   = isBulk(sName);

		if(!bStatic && !bBulk) continue;  // out of scope; leave alone

		if(inSrc && inTgt){
			if(bBulk) ct.aInBothBulk   ~= sName;
			else      ct.aInBothStatic ~= sName;
		} else if(inSrc){
			ct.aSourceOnly ~= sName;
		} else {
			ct.aTargetOnly ~= sName;
		}
	}

	ct.aInBothStatic.sort;
	ct.aInBothBulk.sort;
	ct.aSourceOnly.sort;
	ct.aTargetOnly.sort;
	return ct;
}

// SAFETY GATE 2.  Per-table column equality via information_schema.
// Returns one SchemaDiff per table that has any divergence; empty
// return means everything matches.
private SchemaDiff[] compareSchemas(Connection temp, Connection target,
                                    string[] aTables){
	SchemaDiff[] aDiffs;

	struct Col {
		string sName;
		string sType;
		string sMaxLen;
	}

	foreach(sTable; aTables){
		string sQuery = format(
			"SELECT column_name, data_type, character_maximum_length "~
			"FROM information_schema.columns "~
			"WHERE table_schema = 'public' AND table_name = '%s' "~
			"ORDER BY ordinal_position",
			sTable  // table names come from TABLES_* and the l0_* pattern
			        // discovered by classifyTables -- not operator input
		);

		Col[] readCols(Connection c){
			Col[] aOut;
			auto res = c.exec(sQuery);
			foreach(i; 0 .. res.length){
				Col col;
				col.sName   = res[i][0].as!string;
				col.sType   = res[i][1].as!string;
				col.sMaxLen = res[i][2].isNull ? "" : res[i][2].as!string;
				aOut ~= col;
			}
			return aOut;
		}

		auto aSrcCols = readCols(temp);
		auto aTgtCols = readCols(target);

		bool[string] aSrcNames;
		foreach(c; aSrcCols) aSrcNames[c.sName] = true;
		bool[string] aTgtNames;
		foreach(c; aTgtCols) aTgtNames[c.sName] = true;

		SchemaDiff d;
		d.sTable = sTable;

		foreach(c; aSrcCols){
			if(!(c.sName in aTgtNames)){
				d.aTargetMissing ~= format(
					"%s  %s%s", c.sName, c.sType,
					c.sMaxLen.empty ? "" : "(" ~ c.sMaxLen ~ ")"
				);
			}
		}
		foreach(c; aTgtCols){
			if(!(c.sName in aSrcNames)){
				d.aSourceMissing ~= format(
					"%s  %s%s", c.sName, c.sType,
					c.sMaxLen.empty ? "" : "(" ~ c.sMaxLen ~ ")"
				);
			}
		}
		foreach(sc; aSrcCols){
			foreach(tc; aTgtCols){
				if(sc.sName == tc.sName){
					if(sc.sType != tc.sType || sc.sMaxLen != tc.sMaxLen){
						d.aTypeDiff ~= format(
							"%s:  source %s%s, target %s%s",
							sc.sName,
							sc.sType, sc.sMaxLen.empty ? "" : "(" ~ sc.sMaxLen ~ ")",
							tc.sType, tc.sMaxLen.empty ? "" : "(" ~ tc.sMaxLen ~ ")"
						);
					}
					break;
				}
			}
		}

		if(d.aTargetMissing.length > 0 || d.aSourceMissing.length > 0 ||
		   d.aTypeDiff.length > 0){
			aDiffs ~= d;
		}
	}

	return aDiffs;
}

// Pretty-print to stderr in the format documented in the MISMATCH
// REPORT FORMAT block.  Called by cmdMerge when gate 2 reports diffs
// and --force is not set.
private void reportMismatches(SchemaDiff[] aDiffs){
	stderr.writeln();
	stderr.writefln("ERROR: schema mismatch in %d in-scope table(s).",
	                aDiffs.length);
	stderr.writeln("Use --force to merge anyway (likely incorrect), or "~
	               "fix the schemas to match and re-run.");
	stderr.writeln();

	foreach(d; aDiffs){
		stderr.writefln("%s", d.sTable);
		if(d.aTargetMissing.length > 0){
			stderr.writeln("  Target is missing columns present in source:");
			foreach(c; d.aTargetMissing) stderr.writefln("    %s", c);
		}
		if(d.aSourceMissing.length > 0){
			stderr.writeln("  Source is missing columns present in target:");
			foreach(c; d.aSourceMissing) stderr.writefln("    %s", c);
		}
		if(d.aTypeDiff.length > 0){
			stderr.writeln("  Type or length differences:");
			foreach(c; d.aTypeDiff) stderr.writefln("    %s", c);
		}
		stderr.writeln();
	}
}

// Insert a 'started' merge_t row and return its run_id.  Resume support
// (reusing a prior 'started' row matching src_db) is documented as a
// design goal but deferred -- tonight a fresh run is always created.
// The cmdline is recorded with any password masked.
private long beginRun(Connection target, string sSrcDb, string sCmdline){
	auto res = target.exec(format(
		"INSERT INTO merge_t (src_db, mode, status, cmdline) "~
		"VALUES (%s, 'merge', 'started', %s) "~
		"RETURNING run_id",
		target.escapeLiteral(sSrcDb),
		target.escapeLiteral(sCmdline)
	));
	// exec() returns text-format values; .as!long only works on binary.
	return res[0][0].as!string.to!long;
}

// L0 bulk-table merge.  One transaction on the target connection:
//   BEGIN; SET LOCAL synchronous_commit/maintenance_work_mem;
//   INSERT 'started' merge_tbl_t row;
//   CREATE TEMP TABLE stage (LIKE target) ON COMMIT DROP;
//   COPY stage FROM STDIN binary <-- pipe in from psql COPY-OUT on temp;
//   INSERT INTO target SELECT * FROM stage ON CONFLICT (tt2k) DO NOTHING;
//   UPDATE merge_tbl_t with counts + status='completed';
//   COMMIT.
// Returns counts; throws on failure (caller writes 'failed' merge_tbl_t
// row in a separate short txn and continues with the next table).
private MergeResult mergeBulkTable(Connection temp, Connection target,
                                   ClusterInfo cluster, string sTempDb,
                                   long runId, string sTable){
	MergeResult r;

	// Pre-counts on both sides (outside the txn -- read-only)
	string sQuotedFull = target.escapeIdentifier(sTable);
	string sCountSql = format("SELECT count(*) FROM public.%s", sQuotedFull);
	r.src_rows     = temp.exec(sCountSql)[0][0].as!string.to!long;
	r.tgt_rows_pre = target.exec(sCountSql)[0][0].as!string.to!long;

	target.exec("BEGIN");
	scope(failure) target.exec("ROLLBACK");

	target.exec("SET LOCAL synchronous_commit = off");
	target.exec("SET LOCAL maintenance_work_mem = '2GB'");

	target.exec(format(
		"INSERT INTO merge_tbl_t "~
		"(run_id, target_table, src_rows, tgt_rows_pre, status) "~
		"VALUES (%d, %s, %d, %d, 'started')",
		runId, target.escapeLiteral(sTable), r.src_rows, r.tgt_rows_pre
	));

	target.exec(format(
		"CREATE TEMP TABLE stage (LIKE public.%s INCLUDING DEFAULTS) "~
		"ON COMMIT DROP",
		sQuotedFull
	));

	// Spawn psql for COPY TO STDOUT on TEMP_DB side.
	string[] aPsqlCmd = ["psql",
	                     "-X",  // skip ~/.psqlrc
	                     "-h", cluster.host,
	                     "-p", cluster.port,
	                     "-U", cluster.user,
	                     "-d", sTempDb,
	                     "-v", "ON_ERROR_STOP=on",
	                     "-c", format(
	                         "COPY public.%s TO STDOUT WITH (FORMAT binary)",
	                         sQuotedFull
	                     )];

	string[string] env;
	foreach(k, v; environment.toAA()) env[k] = v;
	if(!cluster.password.empty) env["PGPASSWORD"] = cluster.password;

	auto pipes = pipeProcess(aPsqlCmd, Redirect.stdout, env);

	// Enter COPY-FROM mode on target.
	target.exec(format(
		"COPY pg_temp.stage FROM STDIN WITH (FORMAT binary)"
	));

	// Pump bytes from psql stdout to target.putCopyData with periodic
	// progress logs (every ~10s of wall time, so a 10GB table doesn't
	// look hung waiting for its single per-table completion line).
	ubyte[65536] aBuf;
	ulong nBytes = 0;
	auto tStart      = MonoTime.currTime;
	auto tLastReport = tStart;
	while(true){
		ubyte[] chunk = pipes.stdout.rawRead(aBuf[]);
		if(chunk.length == 0) break;
		target.putCopyData(chunk);
		nBytes += chunk.length;

		auto tNow = MonoTime.currTime;
		if((tNow - tLastReport).total!"seconds" >= 10){
			auto nElapsed = (tNow - tStart).total!"seconds";
			double dMb    = nBytes / 1.0e6;
			double dRate  = dMb / (nElapsed > 0 ? nElapsed : 1);
			infof("    %s: %.1f MB pumped (%.1f MB/s)",
			      sTable, dMb, dRate);
			tLastReport = tNow;
		}
	}
	target.putCopyEnd();

	int nPsqlRc = wait(pipes.pid);
	if(nPsqlRc != 0){
		throw new Exception(format(
			"psql COPY TO STDOUT failed for table %s (exit %d)",
			sTable, nPsqlRc
		));
	}

	// Move from stage into the real table with conflict suppression.
	auto insRes = target.exec(format(
		"INSERT INTO public.%s SELECT * FROM stage "~
		"ON CONFLICT (tt2k) DO NOTHING",
		sQuotedFull
	));
	string sTuples = insRes.cmdTuples;
	r.rows_inserted = sTuples.empty ? 0 : sTuples.to!long;
	r.rows_skipped  = r.src_rows - r.rows_inserted;

	target.exec(format(
		"UPDATE merge_tbl_t SET "~
		"rows_inserted = %d, rows_skipped = %d, "~
		"completed_at = now() at time zone 'utc', status = 'completed' "~
		"WHERE run_id = %d AND target_table = %s",
		r.rows_inserted, r.rows_skipped,
		runId, target.escapeLiteral(sTable)
	));

	target.exec("COMMIT");

	// One-line per-table progress, padded so columns line up across
	// rows of typical telemetry counts (9-wide handles up to 999M --
	// fine for every spacecraft except possibly Parker Solar Probe).
	// INS is the rightmost column because that's the value an operator
	// watching merge tick by actually cares about (the rest is context).
	infof("  %-22s SRC %9d  DEST %9d  SKIP %9d  INS %9d",
	      sTable, r.src_rows, r.tgt_rows_pre,
	      r.rows_skipped, r.rows_inserted);
	return r;
}

// Record a per-table failure in merge_tbl_t in a fresh short transaction
// (the data txn rolled back, taking its 'started' row with it).
private void recordTableFailure(Connection target, long runId,
                                string sTable, string sErrMsg){
	try {
		target.exec(format(
			"INSERT INTO merge_tbl_t "~
			"(run_id, target_table, status, error_msg) "~
			"VALUES (%d, %s, 'failed', %s)",
			runId, target.escapeLiteral(sTable),
			target.escapeLiteral(sErrMsg)
		));
	} catch(Exception e){
		// We're already in a failure path; surface but do not throw.
		errorf("could not write 'failed' merge_tbl_t row for %s: %s",
		       sTable, e.msg);
	}
}

// Close out merge_t row at end of run.
private void finishRun(Connection target, long runId, string sStatus,
                       string sErrMsg = null){
	target.exec(format(
		"UPDATE merge_t SET "~
		"completed_at = now() at time zone 'utc', "~
		"status = %s, error_msg = %s "~
		"WHERE run_id = %d",
		target.escapeLiteral(sStatus),
		sErrMsg is null ? "NULL" : target.escapeLiteral(sErrMsg),
		runId
	));
}

// Post-run console summary.  Pulls authoritative data from merge_tbl_t
// so the report stays correct even after a crash-resume.  Goes to
// stdout (like diff's report) so a shell pipeline can capture and
// post-process it without INFO-prefix noise.  Column widths match the
// inline per-table progress (9-wide counts) so the summary is visually
// continuous with what scrolled past during the run.
private void reportSummary(Connection target, long runId){
	enum int TBL_W  = 22;
	enum int CNT_W  = 9;
	enum int STAT_W = 10;

	auto res = target.exec(format(
		"SELECT target_table, src_rows, rows_inserted, rows_skipped, status, "~
		"COALESCE(error_msg, '') "~
		"FROM merge_tbl_t WHERE run_id = %d ORDER BY target_table",
		runId
	));

	stdout.writeln();
	stdout.writefln("merge summary (run_id=%d):", runId);
	stdout.writefln("%-*s %*s %*s %*s  %-*s",
	                TBL_W,  "table",
	                CNT_W,  "src",
	                CNT_W,  "skipped",
	                CNT_W,  "inserted",
	                STAT_W, "status");
	stdout.writeln("-".replicate(
	    TBL_W + 1 + CNT_W + 1 + CNT_W + 1 + CNT_W + 2 + STAT_W));
	foreach(i; 0 .. res.length){
		string sTbl  = res[i][0].as!string;
		string sSrc  = res[i][1].isNull ? "-" : res[i][1].as!string;
		string sIns  = res[i][2].isNull ? "-" : res[i][2].as!string;
		string sSkp  = res[i][3].isNull ? "-" : res[i][3].as!string;
		string sStat = res[i][4].as!string;
		string sErr  = res[i][5].as!string;
		stdout.writefln("%-*s %*s %*s %*s  %-*s%s",
		                TBL_W,  sTbl,
		                CNT_W,  sSrc,
		                CNT_W,  sSkp,
		                CNT_W,  sIns,
		                STAT_W, sStat,
		                sErr.empty ? "" : "  err=" ~ sErr);
	}
}

/* ************************************************************************* */
/* save subcommand: types, support, command handler                          */

// dasTelem schema identity, read from version_t.  Carried into dastlm.json
// as a convenience for operators who want to know what schema they have
// without restoring the dump first.
private struct DasTelemSchema {
	string sVersion;  // version_t.version  for item='dasTelem'
	string sRevdate;  // version_t.revdate (text form, no tz)
}

// Per-L0-table newest-row info as observed during save.  bHasRows=false
// (with nTt2k=0) for empty tables; the manifest emits these as JSON null.
private struct L0HighWater {
	string sTable;
	bool   bHasRows;
	long   nTt2k;
	string sUtc;     // from_tt2k(max(tt2k))::text
	long   nRows;
}

// Stats for one L0 table in subset mode: count + tt2k bounds of the rows
// that landed in the partial COPY-out file.  bEmpty -> the file is a valid
// PGCOPY-binary stream with zero data tuples (header + trailer only).
private struct L0PartialStats {
	long   nRows;
	long   nMinTt2k;
	long   nMaxTt2k;
	string sMinUtc;
	string sMaxUtc;
	bool   bEmpty;
}

// One entry in dastlm.json's l0_partial[] array.
private struct L0PartialEntry {
	string sTable;
	string sRelFile;  // path relative to BACKUP_DIR root, e.g. "level0/foo.pgcopy"
	long   nBytes;
	L0PartialStats stats;
}

// Result of has_table_privilege() check for one in-scope table.
private struct PrivCheck {
	string sTable;
	bool   bCanRead;
}

// One anomaly entry in dastlm.json's anomalies[] array.  Aggregated
// per-table-and-type, not per-row -- the manifest stays small even when
// problems are widespread.  Currently only one type ("future_timestamps")
// is detected; extending requires a new check in discoverAnomalies plus
// a documented type string here.
private struct L0Anomaly {
	string sType;
	string sTable;
	long   nCount;
	long   nMinTt2k;
	string sMinUtc;
	long   nMaxTt2k;
	string sMaxUtc;
}

// Synthesize the auto-named save directory leaf:
//   {srcdb}_YYYY-MM-DD_HH-MM_{full,part}
// Timestamp is UTC so two operators in different zones running the same
// save on the same minute produce the same dir name (collision-then-refuse,
// not silent fork).  Minute granularity is fine -- "non-empty directory
// refused" guards the within-minute collision case.
private string saveLeafName(string sSrcDb, bool bFull){
	auto stNow = Clock.currTime(UTC());
	return format("%s_%04d-%02d-%02d_%02d-%02d_%s",
		sSrcDb,
		cast(int)stNow.year, cast(int)stNow.month, cast(int)stNow.day,
		cast(int)stNow.hour, cast(int)stNow.minute,
		bFull ? "full" : "part"
	);
}

// True if sPath is an empty directory.  Caller has already verified
// sPath.exists && sPath.isDir.
private bool isDirectoryEmpty(string sPath){
	foreach(DirEntry e; dirEntries(sPath, SpanMode.shallow)){
		return false;
	}
	return true;
}

// Discover the dynamic L0 bulk universe in the source DB.  Mirrors the
// L0_BULK_LIKE rule used elsewhere: public-schema base tables matching
// 'l0%_t' (SQL LIKE).  Returned sorted for stable output ordering.
private string[] discoverL0Tables(Connection conn){
	auto res = conn.exec(
		"SELECT table_name FROM information_schema.tables "~
		"WHERE table_schema='public' AND table_type='BASE TABLE' "~
		"AND table_name LIKE 'l0%\\_t' ESCAPE '\\' "~
		"ORDER BY table_name"
	);
	string[] aOut;
	foreach(i; 0 .. res.length){
		aOut ~= res[i][0].as!string;
	}
	return aOut;
}

// Read dasTelem schema version + revdate from version_t.  Refuses (throws)
// if the row is missing -- that's an early "this isn't a dasTelem DB"
// signal, better than letting pg_dump succeed and the operator notice
// the lack of the row weeks later.
private DasTelemSchema readSchemaInfo(Connection conn){
	auto res = conn.exec(
		"SELECT version, revdate::text "~
		"FROM version_t WHERE item='dasTelem'"
	);
	if(res.length == 0)
		throw new Exception(
			"No 'dasTelem' row in version_t -- is this DB dasTelem-managed?"
		);
	DasTelemSchema d;
	d.sVersion = res[0][0].as!string;
	d.sRevdate = res[0][1].as!string;
	return d;
}

// Preflight: ask the server which in-scope tables current_user can SELECT
// from.  One round-trip via unnest(); cheap even for ~50 tables.  Returns
// one PrivCheck per input table in the input order.
private PrivCheck[] checkTablePermsSelect(Connection conn, string[] aTables){
	if(aTables.length == 0) return [];

	// Build the IN-list as escaped literals.  Table names come from
	// allStaticTables() and discoverL0Tables() (server-returned), not from
	// operator input, so the escapeLiteral is defense-in-depth not strictly
	// required.
	string[] aLit;
	foreach(t; aTables) aLit ~= conn.escapeLiteral(t);
	string sArr = aLit.join(",");

	string sQuery = format(
		"WITH t(tbl) AS (SELECT unnest(ARRAY[%s])) "~
		"SELECT t.tbl, "~
		"       has_table_privilege(current_user, "~
		"           'public.' || quote_ident(t.tbl), 'SELECT') "~
		"FROM t",
		sArr
	);

	auto res = conn.exec(sQuery);
	bool[string] aResMap;
	foreach(i; 0 .. res.length){
		string sTbl = res[i][0].as!string;
		// Boolean comes back as 't'/'f' text on a non-binary exec result.
		string sVal = res[i][1].as!string;
		aResMap[sTbl] = (sVal == "t" || sVal == "true");
	}

	PrivCheck[] aOut;
	foreach(t; aTables){
		PrivCheck pc;
		pc.sTable = t;
		pc.bCanRead = (t in aResMap) !is null ? aResMap[t] : false;
		aOut ~= pc;
	}
	return aOut;
}

// Same shape as checkTablePermsSelect but against has_sequence_privilege.
// pg_dump tries to read each sequence's current value, which needs SELECT
// (or USAGE) on the sequence object -- distinct from SELECT on the parent
// table that owns the bigserial.
//
// SEQUENCES_DASTELEM lists every sequence the dasTelem schema MIGHT have,
// but not every sequence exists on every dasTelem DB.  Source-only DBs
// like tracers_tlm never received a merge and so never grew merge_t /
// merge_t_run_id_seq.  We LEFT JOIN information_schema.sequences so
// non-existent sequences come back NULL, and the caller treats those as
// "no check needed" (pg_dump won't try to read a sequence that isn't
// there, so there's nothing to preflight).
private PrivCheck[] checkSequencePermsSelect(Connection conn, string[] aSeqs){
	if(aSeqs.length == 0) return [];

	string[] aLit;
	foreach(s; aSeqs) aLit ~= conn.escapeLiteral(s);
	string sArr = aLit.join(",");

	string sQuery = format(
		"WITH s(seq) AS (SELECT unnest(ARRAY[%s])) "~
		"SELECT s.seq, "~
		"       CASE WHEN i.sequence_name IS NULL THEN NULL "~
		"            ELSE has_sequence_privilege(current_user, "~
		"                 'public.' || quote_ident(s.seq), 'SELECT') "~
		"       END "~
		"FROM s "~
		"LEFT JOIN information_schema.sequences i "~
		"  ON i.sequence_schema = 'public' AND i.sequence_name = s.seq",
		sArr
	);

	auto res = conn.exec(sQuery);
	PrivCheck[] aOut;
	bool[string] aPermMap;
	bool[string] aSeenMap;
	foreach(i; 0 .. res.length){
		string sName = res[i][0].as!string;
		aSeenMap[sName] = true;
		if(res[i][1].isNull){
			// Sequence not present on this DB -- treat as "not applicable
			// here, no preflight needed".
			aPermMap[sName] = true;
		} else {
			string sVal = res[i][1].as!string;
			aPermMap[sName] = (sVal == "t" || sVal == "true");
		}
	}
	foreach(s; aSeqs){
		PrivCheck pc;
		pc.sTable = s;
		pc.bCanRead = (s in aPermMap) !is null ? aPermMap[s] : false;
		aOut ~= pc;
	}
	return aOut;
}

// Per-L0-table max(tt2k) plus row count, with UTC render via from_tt2k().
// Cheap on an indexed tt2k column (the PK on dasTelem L0 tables).  Returns
// one entry per input table; an empty table gets bHasRows=false.
private L0HighWater[] discoverHighWater(Connection conn, string[] aL0Tables){
	L0HighWater[] aOut;
	foreach(sTable; aL0Tables){
		string sQ = conn.escapeIdentifier(sTable);
		L0HighWater hw;
		hw.sTable = sTable;

		// count(*) and max(tt2k) in one shot; from_tt2k() rendered as text
		// so the value carries no time-zone decoration.
		auto res = conn.exec(format(
			"SELECT count(*), max(tt2k), "~
			"       from_tt2k(max(tt2k))::text "~
			"FROM public.%s", sQ
		));
		hw.nRows = res[0][0].as!string.to!long;
		if(res[0][1].isNull){
			hw.bHasRows = false;
		} else {
			hw.bHasRows = true;
			hw.nTt2k = res[0][1].as!string.to!long;
			hw.sUtc  = res[0][2].as!string;
		}
		aOut ~= hw;
	}
	return aOut;
}

// Sweep L0 tables for anomalous data conditions worth surfacing in
// dastlm.json without dumping individual offending rows.  Today the
// single check is "tt2k newer than save-time UTC" -- legitimate only
// for ground tests with a deliberately-advanced clock, so a manifest
// flag lets the operator decide whether the upstream actually had a
// ground test or whether a sensor is reporting garbage.
//
// One query per L0 table, cheap with the tt2k PK index.  Returns one
// L0Anomaly per (table, type) only if the count is > 0; clean tables
// contribute nothing and the array stays empty in the common case.
private L0Anomaly[] discoverAnomalies(Connection conn, string[] aL0Tables){
	L0Anomaly[] aOut;
	foreach(sTable; aL0Tables){
		string sQ = conn.escapeIdentifier(sTable);
		auto res = conn.exec(format(
			"SELECT count(*), min(tt2k), max(tt2k), "~
			"       from_tt2k(min(tt2k))::text, "~
			"       from_tt2k(max(tt2k))::text "~
			"FROM public.%s "~
			"WHERE tt2k > to_tt2k(now() at time zone 'utc')",
			sQ
		));
		long n = res[0][0].as!string.to!long;
		if(n == 0) continue;
		L0Anomaly a;
		a.sType    = "future_timestamps";
		a.sTable   = sTable;
		a.nCount   = n;
		a.nMinTt2k = res[0][1].as!string.to!long;
		a.nMaxTt2k = res[0][2].as!string.to!long;
		a.sMinUtc  = res[0][3].as!string;
		a.sMaxUtc  = res[0][4].as!string;
		aOut ~= a;
	}
	return aOut;
}

// Per-L0-table stats for the rows that fall inside the [ttBeg, ttEnd]
// subset window.  Used to populate l0_partial[] entries.  Called BEFORE
// the actual COPY-out so the numbers reflect the same snapshot the COPY
// will observe (modulo any new inserts by an active logger -- documented
// limitation when the upstream is actively logging during save).
private L0PartialStats statL0Partial(Connection conn, string sTable,
                                     long ttBeg, long ttEnd,
                                     bool bHasBeg, bool bHasEnd){
	string sQ = conn.escapeIdentifier(sTable);
	string sWhere;
	if(bHasBeg && bHasEnd)
		sWhere = format("WHERE tt2k >= %d AND tt2k <= %d", ttBeg, ttEnd);
	else if(bHasBeg)
		sWhere = format("WHERE tt2k >= %d", ttBeg);
	else if(bHasEnd)
		sWhere = format("WHERE tt2k <= %d", ttEnd);
	else
		sWhere = "";

	auto res = conn.exec(format(
		"SELECT count(*), min(tt2k), max(tt2k), "~
		"       from_tt2k(min(tt2k))::text, "~
		"       from_tt2k(max(tt2k))::text "~
		"FROM public.%s %s", sQ, sWhere
	));
	L0PartialStats s;
	s.nRows = res[0][0].as!string.to!long;
	s.bEmpty = (s.nRows == 0);
	if(!s.bEmpty){
		s.nMinTt2k = res[0][1].as!string.to!long;
		s.nMaxTt2k = res[0][2].as!string.to!long;
		s.sMinUtc  = res[0][3].as!string;
		s.sMaxUtc  = res[0][4].as!string;
	}
	return s;
}

// Spawns 'pg_dump -Fd -j N -h H -p P -U U -d SRC -f OUTDIR [exclude]'.
// When bExcludeL0Data is true the L0 bulk tables get their DDL but no
// row data; the per-L0 partial files written by spawnCopyOutL0 fill in
// the filtered data on the side.  PGPASSWORD is passed via env when the
// cluster connection carries a password, matching restoreFull's pattern.
//
// pg_dump's --exclude-table-data uses psql-style glob patterns ('*'/'?'),
// not SQL LIKE.  'l0*_t' matches the dasTelem L0 naming convention without
// accidentally catching the static metadata tables (none of which start
// with 'l0').
private void runPgDumpForSave(ClusterInfo cluster, string sSrcDb,
                              string sOutDir, int nJobs, bool bExcludeL0Data){
	string[] aCmd = ["pg_dump",
	                 "-h", cluster.host,
	                 "-p", cluster.port,
	                 "-U", cluster.user,
	                 "-d", sSrcDb,
	                 "-Fd",
	                 "-j", nJobs.to!string,
	                 "-f", sOutDir];
	if(bExcludeL0Data){
		aCmd ~= "--exclude-table-data=l0*_t";
	}

	infof("pg_dump: %s -> %s (%d parallel jobs%s)",
	      sSrcDb, sOutDir, nJobs,
	      bExcludeL0Data ? ", L0 data excluded" : "");

	int nRc;
	if(!cluster.password.empty){
		string[string] env;
		foreach(k, v; environment.toAA()) env[k] = v;
		env["PGPASSWORD"] = cluster.password;
		auto pid = spawnProcess(aCmd, env, Config.none);
		nRc = wait(pid);
	} else {
		auto pid = spawnProcess(aCmd);
		nRc = wait(pid);
	}

	if(nRc != 0){
		throw new Exception(format(
			"pg_dump exited %d -- diagnostic messages above", nRc
		));
	}
	infof("pg_dump complete");
}

// Spawn one psql subprocess that runs:
//   COPY (SELECT * FROM public.tbl WHERE tt2k bounds...)
//        TO STDOUT WITH (FORMAT binary)
// and writes the resulting PGCOPY-binary stream to sOutFile.  Returns the
// Pid; caller uses wait() to drive completion.  Designed for fan-out by
// copyOutAllL0Partials.
//
// Identifier safety: sTable comes from discoverL0Tables() (server-side
// information_schema) not from operator input.  The COPY command itself
// is sent via psql -c and isn't routed through dpq2.escapeIdentifier; we
// quote-ident around the table name in case a future dasTelem table name
// contains an identifier-significant character.
private Pid spawnCopyOutL0(ClusterInfo cluster, string sSrcDb, string sTable,
                           string sOutFile, long ttBeg, long ttEnd,
                           bool bHasBeg, bool bHasEnd){
	string sWhere;
	if(bHasBeg && bHasEnd)
		sWhere = format("WHERE tt2k >= %d AND tt2k <= %d", ttBeg, ttEnd);
	else if(bHasBeg)
		sWhere = format("WHERE tt2k >= %d", ttBeg);
	else if(bHasEnd)
		sWhere = format("WHERE tt2k <= %d", ttEnd);
	else
		sWhere = "";

	string sCopy = format(
		"COPY (SELECT * FROM public.\"%s\" %s) TO STDOUT WITH (FORMAT binary)",
		sTable, sWhere
	);

	string[] aCmd = ["psql",
	                 "-X",
	                 "-h", cluster.host,
	                 "-p", cluster.port,
	                 "-U", cluster.user,
	                 "-d", sSrcDb,
	                 "-v", "ON_ERROR_STOP=on",
	                 "-c", sCopy];

	string[string] env;
	foreach(k, v; environment.toAA()) env[k] = v;
	if(!cluster.password.empty) env["PGPASSWORD"] = cluster.password;

	auto fOut = File(sOutFile, "wb");
	// stdin from /dev/null-ish (we never write to psql); stdout to file;
	// stderr inherited from parent so psql errors surface in the operator's
	// terminal.
	return spawnProcess(aCmd, stdin, fOut, stderr, env);
}

// Run COPY-out on every L0 table in batches of nJobs at a time.  Within a
// batch, all psql subprocesses run concurrently; we wait for the whole
// batch before starting the next.  Simpler than poll-tryWait and the
// "slow tail of a batch" inefficiency is acceptable given roughly uniform
// per-table work in typical telemetry windows.
//
// Returns one L0PartialEntry per table (empty tables included; their
// .pgcopy file contains just the PGCOPY header + trailer and the
// stats.bEmpty flag tells stage not to bother loading them).
private L0PartialEntry[] copyOutAllL0Partials(
	Connection conn, ClusterInfo cluster, string sSrcDb,
	string[] aTables, string sLevel0Dir,
	long ttBeg, long ttEnd, bool bHasBeg, bool bHasEnd, int nJobs
){
	L0PartialEntry[] aOut;

	// Per-table stats computed up front -- single connection, sequential,
	// cheap.  Order matches aTables.
	infof("  computing partial stats on %d table(s)...", aTables.length);
	L0PartialStats[] aStats;
	foreach(sTable; aTables){
		aStats ~= statL0Partial(conn, sTable, ttBeg, ttEnd, bHasBeg, bHasEnd);
	}

	// Drive psql COPY-out in batches of nJobs.
	for(size_t nIdx = 0; nIdx < aTables.length; ){
		size_t nEnd = min(nIdx + nJobs, aTables.length);

		Pid[]    aBatchPids;
		string[] aBatchTables;
		string[] aBatchFiles;

		foreach(i; nIdx .. nEnd){
			string sTable = aTables[i];
			string sFile  = buildPath(sLevel0Dir, sTable ~ ".pgcopy");
			infof("  COPY-out: %s -> %s", sTable, sFile);
			auto pid = spawnCopyOutL0(cluster, sSrcDb, sTable, sFile,
			                          ttBeg, ttEnd, bHasBeg, bHasEnd);
			aBatchPids   ~= pid;
			aBatchTables ~= sTable;
			aBatchFiles  ~= sFile;
		}

		foreach(j, pid; aBatchPids){
			int nRc = wait(pid);
			if(nRc != 0){
				throw new Exception(format(
					"psql COPY-out failed for table %s (exit %d)",
					aBatchTables[j], nRc
				));
			}
		}

		foreach(j; 0 .. aBatchPids.length){
			L0PartialEntry e;
			e.sTable   = aBatchTables[j];
			e.sRelFile = "level0/" ~ aBatchTables[j] ~ ".pgcopy";
			e.nBytes   = DirEntry(aBatchFiles[j]).size;
			e.stats    = aStats[nIdx + j];
			aOut ~= e;
		}

		nIdx = nEnd;
	}

	return aOut;
}

// Render a SysTime as a PG 'timestamp without time zone' text -- shared
// formatter used by both the stub-failure and full-success manifests.
private string fmtPgTimestamp(SysTime st){
	return format("%04d-%02d-%02d %02d:%02d:%02d",
		cast(int)st.year, cast(int)st.month,   cast(int)st.day,
		cast(int)st.hour, cast(int)st.minute, cast(int)st.second);
}

// Initial dastlm.json written immediately after the save directory is
// created.  Carries status='failed' from the start so that any crash,
// Ctrl-C, or hard error between this write and successful completion
// leaves the directory marked as a failed save.  On successful save
// completion the file is overwritten by buildSaveManifest's output with
// status='completed'.
//
// Fields included: provenance we already have at start time (saved_at,
// saved_by, dastelem_schema), the bounds the operator passed, and a
// short error_msg pointing the operator at the explanation.  Omitted:
// high-water marks and l0_partial (we may not have completed those yet).
private JSONValue buildStubFailureManifest(
	bool bPartial, SysTime stSavedAt, string sCmdline,
	DasTelemSchema schemaInfo,
	L0Anomaly[] aAnomalies,
	string sBeginIn, string sEndIn,
	long ttBeg, long ttEnd, bool bHasBeg, bool bHasEnd,
	string sErrMsg = "",
	SysTime stFailedAt = SysTime.init
){
	JSONValue root = JSONValue.emptyObject;
	root["dastlm_save_fmt"] = SAVE_FMT_VERSION;
	root["status"]          = "failed";
	root["save_scope"]      = bPartial ? "subset" : "full";

	// Two callers: initial pre-pg_dump write (no error captured yet) uses
	// the generic message; catch-block update writes the specific error
	// from the caught exception plus a failed_at timestamp.
	if(sErrMsg.empty){
		root["error_msg"] =
			"Save is in progress or was interrupted before completion. "~
			"This stub manifest is overwritten by a status='completed' "~
			"manifest only when save finishes cleanly.";
	} else {
		root["error_msg"] = sErrMsg;
	}

	JSONValue jSavedAt = JSONValue.emptyObject;
	jSavedAt["utc"]   = fmtPgTimestamp(stSavedAt.toUTC());
	jSavedAt["local"] = fmtPgTimestamp(stSavedAt.toLocalTime());
	root["saved_at"] = jSavedAt;

	if(stFailedAt != SysTime.init){
		JSONValue jFailedAt = JSONValue.emptyObject;
		jFailedAt["utc"]   = fmtPgTimestamp(stFailedAt.toUTC());
		jFailedAt["local"] = fmtPgTimestamp(stFailedAt.toLocalTime());
		root["failed_at"] = jFailedAt;
	}

	JSONValue jBy = JSONValue.emptyObject;
	jBy["program"] = PROG_NAME ~ " " ~ SAVE_FMT_VERSION;
	jBy["cmdline"] = sCmdline;
	root["saved_by"] = jBy;

	JSONValue jSchema = JSONValue.emptyObject;
	jSchema["version"] = schemaInfo.sVersion;
	jSchema["revdate"] = schemaInfo.sRevdate;
	root["dastelem_schema"] = jSchema;

	// Echo the bounds even in the stub, since the operator may want to
	// see what window was being attempted when the save failed.
	JSONValue jBounds = JSONValue.emptyObject;
	if(bHasBeg){
		JSONValue jB = JSONValue.emptyObject;
		jB["input"] = sBeginIn;
		jB["tt2k"]  = JSONValue(ttBeg);
		jBounds["begin"] = jB;
	} else {
		jBounds["begin"] = JSONValue(null);
	}
	if(bHasEnd){
		JSONValue jE = JSONValue.emptyObject;
		jE["input"] = sEndIn;
		jE["tt2k"]  = JSONValue(ttEnd);
		jBounds["end"] = jE;
	} else {
		jBounds["end"] = JSONValue(null);
	}
	root["l0_bounds"] = jBounds;

	root["anomalies"] = anomaliesToJson(aAnomalies);

	return root;
}

// Shared emitter for the anomalies[] array.  Used by both the stub-
// failure and full-success manifests; aggregated per (table, type),
// includes both the tt2k integer and the UTC text for each timestamp
// so an operator can paste either form into a follow-up psql query.
private JSONValue anomaliesToJson(L0Anomaly[] aAnomalies){
	JSONValue ja = JSONValue.emptyArray;
	foreach(a; aAnomalies){
		JSONValue je = JSONValue.emptyObject;
		je["type"]     = a.sType;
		je["table"]    = a.sTable;
		je["count"]    = JSONValue(a.nCount);
		je["min_tt2k"] = JSONValue(a.nMinTt2k);
		je["min_utc"]  = a.sMinUtc;
		je["max_tt2k"] = JSONValue(a.nMaxTt2k);
		je["max_utc"]  = a.sMaxUtc;
		ja.array ~= je;
	}
	return ja;
}

// Construct the JSONValue tree for dastlm.json.  All field naming and
// shape matches the format documented in the merge_cookbook / file-header
// comments; SAVE_FMT_VERSION gates future evolutions.  Always emits
// status='completed' -- buildStubFailureManifest writes the failed
// variant at save start, and this overwrites only on success.
private JSONValue buildSaveManifest(
	bool bFull, SysTime stSavedAt, string sCmdline,
	DasTelemSchema schemaInfo,
	L0HighWater[] aHighWater,
	L0PartialEntry[] aPartial,
	L0Anomaly[] aAnomalies,
	string sBeginIn, string sEndIn,
	long ttBeg, long ttEnd, bool bHasBeg, bool bHasEnd
){
	JSONValue root = JSONValue.emptyObject;
	root["dastlm_save_fmt"] = SAVE_FMT_VERSION;
	root["status"]          = "completed";
	root["save_scope"]      = bFull ? "full" : "subset";

	// saved_at.utc / .local in PG 'timestamp without time zone' text form
	// (space separator, no zone decoration).  utc is authoritative; local
	// is for tired-admin convenience and follows host TZ at save time.
	JSONValue jSavedAt = JSONValue.emptyObject;
	jSavedAt["utc"]   = fmtPgTimestamp(stSavedAt.toUTC());
	jSavedAt["local"] = fmtPgTimestamp(stSavedAt.toLocalTime());
	root["saved_at"] = jSavedAt;

	// saved_by: program identity + cmdline.  Host and OS user deliberately
	// omitted -- system identity is not needed in the manifest and would
	// only leak operator-environment detail.
	JSONValue jBy = JSONValue.emptyObject;
	jBy["program"] = PROG_NAME ~ " " ~ SAVE_FMT_VERSION;
	jBy["cmdline"] = sCmdline;
	root["saved_by"] = jBy;

	JSONValue jSchema = JSONValue.emptyObject;
	jSchema["version"] = schemaInfo.sVersion;
	jSchema["revdate"] = schemaInfo.sRevdate;
	root["dastelem_schema"] = jSchema;

	// Global high-water = the highest tt2k across all L0 tables, plus the
	// table it came from.  null when no L0 table has any rows.
	JSONValue jHw = JSONValue.emptyObject;
	{
		bool bAny = false;
		long nGlobalTt2k = 0;
		string sGlobalUtc;
		string sGlobalTbl;
		foreach(hw; aHighWater){
			if(!hw.bHasRows) continue;
			if(!bAny || hw.nTt2k > nGlobalTt2k){
				bAny = true;
				nGlobalTt2k = hw.nTt2k;
				sGlobalUtc  = hw.sUtc;
				sGlobalTbl  = hw.sTable;
			}
		}
		if(bAny){
			jHw["tt2k"]       = JSONValue(nGlobalTt2k);
			jHw["utc"]        = sGlobalUtc;
			jHw["from_table"] = sGlobalTbl;
		} else {
			jHw["tt2k"]       = JSONValue(null);
			jHw["utc"]        = JSONValue(null);
			jHw["from_table"] = JSONValue(null);
		}
	}
	root["l0_high_water"] = jHw;

	// Per-table high-water array.  Empty tables get tt2k=null/utc=null.
	JSONValue jTblHw = JSONValue.emptyArray;
	foreach(hw; aHighWater){
		JSONValue je = JSONValue.emptyObject;
		je["table"] = hw.sTable;
		if(hw.bHasRows){
			je["tt2k"] = JSONValue(hw.nTt2k);
			je["utc"]  = hw.sUtc;
		} else {
			je["tt2k"] = JSONValue(null);
			je["utc"]  = JSONValue(null);
		}
		je["rows"] = JSONValue(hw.nRows);
		jTblHw.array ~= je;
	}
	root["l0_tbl_high_water"] = jTblHw;

	// Subset bounds (when in subset mode).  Echoes what the operator typed
	// plus the resolved tt2k integers.  Full-dump mode emits null bounds
	// for symmetry of consumers.
	JSONValue jBounds = JSONValue.emptyObject;
	if(bHasBeg){
		JSONValue jB = JSONValue.emptyObject;
		jB["input"] = sBeginIn;
		jB["tt2k"]  = JSONValue(ttBeg);
		jBounds["begin"] = jB;
	} else {
		jBounds["begin"] = JSONValue(null);
	}
	if(bHasEnd){
		JSONValue jE = JSONValue.emptyObject;
		jE["input"] = sEndIn;
		jE["tt2k"]  = JSONValue(ttEnd);
		jBounds["end"] = jE;
	} else {
		jBounds["end"] = JSONValue(null);
	}
	root["l0_bounds"] = jBounds;

	// l0_partial[].  Empty in full-dump mode (no L0 was filtered, so no
	// extras files exist alongside the pg_dump output).
	JSONValue jPart = JSONValue.emptyArray;
	foreach(e; aPartial){
		JSONValue jp = JSONValue.emptyObject;
		jp["table"] = e.sTable;
		jp["file"]  = e.sRelFile;
		jp["bytes"] = JSONValue(e.nBytes);
		jp["rows"]  = JSONValue(e.stats.nRows);
		if(e.stats.bEmpty){
			jp["min_tt2k"] = JSONValue(null);
			jp["max_tt2k"] = JSONValue(null);
			jp["min_utc"]  = JSONValue(null);
			jp["max_utc"]  = JSONValue(null);
		} else {
			jp["min_tt2k"] = JSONValue(e.stats.nMinTt2k);
			jp["max_tt2k"] = JSONValue(e.stats.nMaxTt2k);
			jp["min_utc"]  = e.stats.sMinUtc;
			jp["max_utc"]  = e.stats.sMaxUtc;
		}
		jPart.array ~= jp;
	}
	root["l0_partial"] = jPart;

	root["anomalies"] = anomaliesToJson(aAnomalies);

	return root;
}

// Write a manifest JSON to a specific file path.  Path-based rather
// than directory-based so the same routine handles both the in-dir
// dastlm.json and the pre-pg_dump sibling stub.
//
// Write goes to <path>.tmp first, then rename() swaps it into place.
// rename() within a single directory on POSIX is atomic -- a reader
// sees either the prior file or the new one, never a half-written
// file even if the process is SIGKILL'd mid-write.
private void writeManifest(string sFilePath, JSONValue manifest){
	import std.file: rename;
	string sTmpPath = sFilePath ~ ".tmp";
	{
		auto f = File(sTmpPath, "w");
		scope(exit) f.close();
		// doNotEscapeSlashes suppresses the default '/' -> '\/' rendering,
		// which is valid JSON but visually noisy for file paths in our
		// manifest.  std.json picks the HTML-safe form by default; we
		// don't embed the file in script tags so it isn't useful here.
		f.writeln(toJSON(manifest, true, JSONOptions.doNotEscapeSlashes));
	}
	rename(sTmpPath, sFilePath);
}

// Total bytes of a directory tree (recursive).  Used in the post-save
// summary line; not part of the manifest.  Quiet about errors -- if a
// stat fails for some weird reason we just under-report the size.
private ulong totalDirSize(string sPath){
	ulong nTotal = 0;
	try {
		foreach(DirEntry e; dirEntries(sPath, SpanMode.depth)){
			if(e.isFile){
				try { nTotal += e.size; }
				catch(Exception){ /* ignore */ }
			}
		}
	} catch(Exception){ /* ignore */ }
	return nTotal;
}

private int cmdSave(string[] pArgs){
	string sLevel  = "info";
	string sUser   = "";
	string sHost   = "";
	string sPort   = "";
	string sBegin  = "";
	string sEnd    = "";
	int    nJobs   = defaultJobs();
	string sOutDir = "";

	// Snapshot the invocation BEFORE getCmdOpts consumes flags from pArgs.
	// main() strips the subcommand token from pArgs before dispatch, so we
	// re-prepend "save" to reconstruct what the operator actually typed.
	string sCmdline = pArgs[0] ~ " save"
	    ~ (pArgs.length > 1 ? " " ~ pArgs[1 .. $].join(" ") : "");

	if(!getCmdOpts(pArgs,
		PROG_NAME ~ " save",

		"Produce a pg_dump -Fd backup of SRC_DB, optionally subset by tt2k",

		PROG_NAME ~ " save [options] SRC_DB",

		// Description
		"Wraps pg_dump -Fd to produce a backup directory of SRC_DB, with
		an optional tt2k window restricting which L0 bulk rows are dumped.
		Metadata tables (version_t, inst_t, ds_*_t, cal_*_t, etc.) are
		always dumped in full -- they are small and version-locked by the
		dasTelem schema, so subsetting them buys nothing.\v
		\v
		With no -b/-e bound, save is purely a pg_dump wrapper: the output
		directory is a standard pg_dump -Fd directory plus a sidecar
		dastlm.json manifest describing the source's L0 high-water marks
		and save provenance.  Any standard pg_restore (or dastlm_db_curate
		stage) consumes it unchanged.\v
		\v
		With -b and/or -e set, save_scope='subset': L0 bulk rows outside
		[begin, end] are excluded from the pg_dump output (via
		--exclude-table-data) and the in-window rows are written as
		PGCOPY-binary files under <BACKUP_DIR>/level0/, one per L0
		table.  dastlm.json lists them with row/byte counts and tt2k
		bounds so the downstream stage step can load them.  The pg_dump
		output remains a valid -Fd directory -- pg_restore on it will
		simply produce empty L0 tables (which stage then fills in).\v
		\v
		Required privileges on SRC_DB: SELECT on every in-scope table
		(static metadata + dynamic l0_*_t).  Membership in tlm_read is
		sufficient; no write privileges are needed.  Save preflights the
		permission check and refuses with a listing of missing grants
		before creating any output directory or touching disk.\v
		\v
		Output directory is auto-named as
		'{SRC_DB}_YYYY-MM-DD_HH-MM_{full,part}' in UTC, created under
		--out-dir (default: CWD).  Refuses on existing non-empty target.",

		// Footer
		"EXAMPLES\v
		\fRoutine full dump to CWD:\v
		\v
		\f    "~PROG_NAME~" save tracers_tlm\v
		\v
		\fFull dump to a specific backup volume:\v
		\v
		\f    "~PROG_NAME~" save -o /backups tracers_tlm\v
		\v
		\fSubset: last month of L0 data:\v
		\v
		\f    "~PROG_NAME~" save -b '2026-04-20 00:00:00' tracers_tlm\v
		\v
		\fWindowed subset (re-saving April):\v
		\v
		\f    "~PROG_NAME~" save -b '2026-04-01' -e '2026-04-30 23:59:59' tracers_tlm\v
		\v
		\fRemote cluster, read-only role, explicit backup volume:\v
		\v
		\f    "~PROG_NAME~" save -U tlm_reader -H harlak.priv -p 5433 \\\v
		\f                       -o /backups tracers_tlm\v
		\v
		ENVIRONMENT\v
		\f$DASTELEM - libpq cluster connection string (user, host, port,\v
		\fpassword). -U/-H/-p override individual components.  Password\v
		\flookup also honors ~/.pgpass via libpq defaults.\v
		\v
		AUTHOR\v
		\fChris Piker <chris-piker@uiowa.edu> and Claude Opus 4.7",

		// Args
		"user|u|U",
		"Override the cluster user from $DASTELEM.",
		&sUser,

		"host|H",
		"Override the cluster host from $DASTELEM. Uppercase -- lowercase
		-h is always help.",
		&sHost,

		"port|p",
		"Override the cluster port from $DASTELEM.",
		&sPort,

		"begin|b",
		"Lower bound on tt2k for L0 rows, inclusive.  Accepts the flexible
		DasTime string forms: 'YYYY-MM-DD HH:MM:SS', 'YYYY-DDD' day-of-year,
		'YYYY-MM-DDTHH:MM', etc.  Omit for 'from the beginning of data'.
		Sets save_scope=subset when present alone or with --end.",
		&sBegin,

		"end|e",
		"Upper bound on tt2k for L0 rows, inclusive.  Same flexible string
		forms as --begin.  Omit for 'through the end of data'.  Sets
		save_scope=subset when present alone or with --begin.",
		&sEnd,

		"jobs|j",
		format("pg_dump parallelism AND L0 COPY-out fan-out.  Defaults to
		1/4 of host CPU cores (currently %d on this %d-core host).  Same
		knob covers the data-section workers in pg_dump's dump phase and
		our parallel psql COPY-out subprocess pool.", defaultJobs(), totalCPUs),
		&nJobs,

		"out-dir|o",
		"Parent directory under which the auto-named save directory is
		created.  Default: current working directory.  The leaf name is
		always synthesized; this flag only chooses where to put it.",
		&sOutDir,

		"level|l",
		"Log level: trace, info, warn, err. Defaults to info.",
		&sLevel,
	)) return 13;

	if(pArgs.length < 2){
		errorf("save requires one positional arg: SRC_DB. See -h.");
		return 13;
	}
	string sSrcDb = pArgs[1];

	if(nJobs < 1){
		errorf("--jobs must be >= 1 (got %d).", nJobs);
		return 13;
	}

	loglevel(sLevel);

	// Parse --begin / --end via DasTime; either side optional.
	long ttBeg = 0, ttEnd = 0;
	bool bHasBeg = !sBegin.empty;
	bool bHasEnd = !sEnd.empty;
	if(bHasBeg){
		try { ttBeg = DasTime(sBegin).toTt2k(); }
		catch(Exception e){
			errorf("could not parse --begin '%s': %s", sBegin, e.msg);
			return 13;
		}
	}
	if(bHasEnd){
		try { ttEnd = DasTime(sEnd).toTt2k(); }
		catch(Exception e){
			errorf("could not parse --end '%s': %s", sEnd, e.msg);
			return 13;
		}
	}
	if(bHasBeg && bHasEnd && ttBeg > ttEnd){
		errorf("--begin (%s, tt2k=%d) must precede --end (%s, tt2k=%d)",
		       sBegin, ttBeg, sEnd, ttEnd);
		return 13;
	}
	bool bPartial = bHasBeg || bHasEnd;

	ClusterInfo cluster;
	try { cluster = resolveCluster(sUser, sHost, sPort); }
	catch(Exception e){ errorf("%s", e.msg); return 13; }

	infof("save plan:");
	infof("  src_db    : %s", sSrcDb);
	infof("  cluster   : %s@%s:%s", cluster.user, cluster.host, cluster.port);
	infof("  begin     : %s",
	      bHasBeg ? sBegin ~ format(" (tt2k=%d)", ttBeg) : "(none)");
	infof("  end       : %s",
	      bHasEnd ? sEnd   ~ format(" (tt2k=%d)", ttEnd) : "(none)");
	infof("  scope     : %s", bPartial ? "subset" : "full");
	infof("  out_dir   : %s", sOutDir.empty ? "(CWD)" : sOutDir);
	infof("  jobs      : %d", nJobs);
	infof("  log level : %s", sLevel);

	// Open connection for preflight, discovery, high-water.
	Connection conn = null;
	scope(exit) if(conn !is null) destroy(conn);
	try { conn = openConn(cluster, sSrcDb); }
	catch(Exception e){
		errorf("connection to %s failed: %s", sSrcDb, e.msg);
		return 3;
	}

	// Refuses early if version_t lacks the dasTelem row.
	DasTelemSchema schemaInfo;
	try { schemaInfo = readSchemaInfo(conn); }
	catch(Exception e){ errorf("%s", e.msg); return 3; }
	infof("dasTelem schema: %s (revdate %s)",
	      schemaInfo.sVersion, schemaInfo.sRevdate);

	// Dynamic L0 table set.
	string[] aL0Tables;
	try { aL0Tables = discoverL0Tables(conn); }
	catch(Exception e){
		errorf("could not enumerate L0 tables: %s", e.msg);
		return 3;
	}
	infof("source has %d L0 bulk table(s)", aL0Tables.length);

	// Preflight: SELECT privilege on every in-scope table AND on every
	// dasTelem-managed sequence (pg_dump reads sequence current-values
	// separately; SELECT on the parent table doesn't cascade).  Collect
	// ALL failures across both checks so the operator can fix the grants
	// in one pass.
	string[] aAllInScope = allStaticTables() ~ aL0Tables;
	PrivCheck[] aTblPriv;
	PrivCheck[] aSeqPriv;
	try {
		aTblPriv = checkTablePermsSelect(conn, aAllInScope);
		aSeqPriv = checkSequencePermsSelect(conn, SEQUENCES_DASTELEM.dup);
	} catch(Exception e){
		errorf("preflight permission check failed: %s", e.msg);
		return 3;
	}
	string[] aDeniedTables;
	string[] aDeniedSeqs;
	foreach(pc; aTblPriv) if(!pc.bCanRead) aDeniedTables ~= pc.sTable;
	foreach(pc; aSeqPriv) if(!pc.bCanRead) aDeniedSeqs   ~= pc.sTable;
	if(aDeniedTables.length > 0 || aDeniedSeqs.length > 0){
		errorf("role %s lacks SELECT on %d in-scope object(s):",
		       cluster.user,
		       aDeniedTables.length + aDeniedSeqs.length);
		foreach(t; aDeniedTables) errorf("  table:    public.%s", t);
		foreach(s; aDeniedSeqs)   errorf("  sequence: public.%s", s);
		errorf("Grant with: GRANT SELECT ON public.<name> TO tlm_read;");
		errorf("(or have %s inherit through tlm_read membership)",
		       cluster.user);
		return 3;
	}
	infof("preflight: %d table(s) + %d sequence(s) all readable by %s",
	      aAllInScope.length, SEQUENCES_DASTELEM.length, cluster.user);

	// High-water marks: cheap (max on indexed tt2k), always computed
	// because they're useful operator info regardless of save_scope.
	L0HighWater[] aHighWater;
	try { aHighWater = discoverHighWater(conn, aL0Tables); }
	catch(Exception e){
		errorf("could not compute L0 high-water marks: %s", e.msg);
		return 3;
	}

	// Anomaly sweep: same cost class as high-water (one cheap query per
	// L0 table).  Surfaces conditions like future-dated tt2k in the
	// manifest so the operator can audit upstream data quality at-a-
	// glance without ad-hoc SQL.
	L0Anomaly[] aAnomalies;
	try { aAnomalies = discoverAnomalies(conn, aL0Tables); }
	catch(Exception e){
		errorf("could not compute L0 anomalies: %s", e.msg);
		return 3;
	}
	if(aAnomalies.length > 0){
		warnf("anomalies detected in %d L0 table(s) -- see anomalies[] in dastlm.json",
		      aAnomalies.length);
	}

	// Compute output paths.  pg_dump -Fd creates the leaf directory
	// itself and refuses any existing directory that isn't empty, so we
	// can't pre-create the leaf and drop dastlm.json in before pg_dump
	// runs.  Solution: write the pre-pg_dump stub manifest to a SIBLING
	// file at <outdir>/<leaf>.json (the parent dir is necessarily
	// writable since the operator picked it), then after pg_dump creates
	// the leaf we rename the sibling into place as <leaf>/dastlm.json.
	string sLeaf       = saveLeafName(sSrcDb, !bPartial);
	string sOutBase    = sOutDir.empty ? "." : sOutDir;
	string sOutPath    = buildPath(sOutBase, sLeaf);
	string sSiblingMfst = buildPath(sOutBase, sLeaf ~ ".json");
	string sFinalMfst   = buildPath(sOutPath, "dastlm.json");

	if(sOutPath.exists){
		if(!sOutPath.isDir){
			errorf("output path exists and is not a directory: %s", sOutPath);
			return 3;
		}
		if(!isDirectoryEmpty(sOutPath)){
			errorf("output directory exists and is not empty: %s", sOutPath);
			errorf("Refusing to overwrite; rm -rf the dir if you mean to "~
			       "replace it.");
			return 3;
		}
		// Empty existing dir is fine -- pg_dump accepts that case.
	}
	if(sSiblingMfst.exists){
		errorf("sibling manifest from a prior failed save is present: %s",
		       sSiblingMfst);
		errorf("Refusing to overwrite; remove it if you mean to replace it.");
		return 3;
	}
	if(!sOutDir.empty && !sOutDir.exists){
		try { mkdirRecurse(sOutDir); }
		catch(Exception e){
			errorf("could not create parent directory %s: %s",
			       sOutDir, e.msg);
			return 3;
		}
	}
	infof("output directory: %s", sOutPath);

	auto stSavedAt = Clock.currTime();

	// Write the pre-pg_dump stub to the sibling location.  Any failure
	// from here until the pivot leaves this sibling .json on disk as the
	// forensic record of the attempt.
	try {
		JSONValue stub = buildStubFailureManifest(
			bPartial, stSavedAt, sCmdline, schemaInfo, aAnomalies,
			sBegin, sEnd, ttBeg, ttEnd, bHasBeg, bHasEnd
		);
		writeManifest(sSiblingMfst, stub);
	} catch(Exception e){
		errorf("could not write sibling stub manifest %s: %s",
		       sSiblingMfst, e.msg);
		return 3;
	}

	// pg_dump + pivot + L0 partials.  pg_dump creates sOutPath; once it
	// returns we rename the sibling into the dir as dastlm.json (the
	// "pivot").  Any subsequent failure overwrites that dastlm.json with
	// the specific error_msg.  A pg_dump failure BEFORE the dir was
	// created leaves the sibling in place, which we update with the
	// specific error so the operator can see what happened.
	L0PartialEntry[] aPartial;
	try {
		runPgDumpForSave(cluster, sSrcDb, sOutPath, nJobs, bPartial);

		// Pivot: atomic rename of sibling .json into the freshly-created
		// dir as dastlm.json.  POSIX rename is atomic within one
		// filesystem; sibling and dir live in the same parent so this
		// always holds.
		import std.file: rename;
		rename(sSiblingMfst, sFinalMfst);
		infof("manifest pivoted: %s -> %s", sSiblingMfst, sFinalMfst);

		if(bPartial){
			string sLevel0Dir = buildPath(sOutPath, "level0");
			mkdirRecurse(sLevel0Dir);
			aPartial = copyOutAllL0Partials(conn, cluster, sSrcDb, aL0Tables,
			                                sLevel0Dir, ttBeg, ttEnd,
			                                bHasBeg, bHasEnd, nJobs);
		}
	} catch(Exception e){
		errorf("save failed: %s", e.msg);
		// Decide where to land the specific-error manifest.  If pg_dump
		// got far enough to create the dir we may have pivoted already
		// (or be in the awkward middle where pivot itself failed).
		// Prefer dir/dastlm.json when the dir exists; rescue the sibling
		// into the dir first if the pivot didn't complete.
		try {
			if(sOutPath.exists && sOutPath.isDir){
				// If a stray sibling is still here, move it into the dir
				// best-effort before we overwrite.
				if(sSiblingMfst.exists){
					import std.file: rename;
					try { rename(sSiblingMfst, sFinalMfst); }
					catch(Exception){ /* best-effort; we overwrite below */ }
				}
				JSONValue failed = buildStubFailureManifest(
					bPartial, stSavedAt, sCmdline, schemaInfo, aAnomalies,
					sBegin, sEnd, ttBeg, ttEnd, bHasBeg, bHasEnd,
					e.msg, Clock.currTime()
				);
				writeManifest(sFinalMfst, failed);
				warnf("%s written with error_msg + failed_at", sFinalMfst);
			} else if(sSiblingMfst.exists){
				JSONValue failed = buildStubFailureManifest(
					bPartial, stSavedAt, sCmdline, schemaInfo, aAnomalies,
					sBegin, sEnd, ttBeg, ttEnd, bHasBeg, bHasEnd,
					e.msg, Clock.currTime()
				);
				writeManifest(sSiblingMfst, failed);
				warnf("%s updated with error_msg + failed_at", sSiblingMfst);
			} else {
				warnf("no manifest location available to record failure");
			}
		} catch(Exception e2){
			warnf("could not record failure to manifest: %s", e2.msg);
		}
		return 3;
	}

	// Success: overwrite dastlm.json with the full status='completed'
	// manifest carrying high-water marks, l0_partial entries, and the
	// rest of the provenance.
	JSONValue manifest = buildSaveManifest(
		!bPartial, stSavedAt, sCmdline, schemaInfo, aHighWater, aPartial,
		aAnomalies, sBegin, sEnd, ttBeg, ttEnd, bHasBeg, bHasEnd
	);
	try { writeManifest(sFinalMfst, manifest); }
	catch(Exception e){
		errorf("could not write success manifest %s: %s", sFinalMfst, e.msg);
		warnf("dump succeeded but manifest is stale; treat %s as failed",
		      sOutPath);
		return 3;
	}

	ulong nTotalBytes = totalDirSize(sOutPath);
	double dGb = nTotalBytes / 1.0e9;
	infof("");
	infof("save complete:");
	infof("  directory : %s", sOutPath);
	infof("  size      : %.2f GB", dGb);
	infof("  scope     : %s", bPartial ? "subset" : "full");
	if(bPartial){
		long nRowsInWindow = 0;
		foreach(e; aPartial) nRowsInWindow += e.stats.nRows;
		infof("  L0 rows   : %d in window across %d table(s)",
		      nRowsInWindow, aPartial.length);
	}
	if(aAnomalies.length > 0){
		infof("  anomalies : %d L0 table(s) -- see anomalies[] in dastlm.json",
		      aAnomalies.length);
	}
	return 0;
}

/* ************************************************************************* */
/* scope subcommand                                                           */

private int cmdScope(string[] pArgs){
	if(!getCmdOpts(pArgs,
		PROG_NAME ~ " scope",

		"Print the in-scope dasTelem table universe and exit",

		PROG_NAME ~ " scope",

		"Lists the dasTelem-managed tables this program considers fair
		game to merge. Useful for confirming that a particular table is
		or is not managed by dastlm_db_curate. Tables in 'public' that
		are not listed are left untouched by stage, diff, and merge.",

		// Footer
		"\v"
	)) return 13;

	writeln(PROG_NAME ~ " in-scope table universe");
	writeln("=======================================");
	writeln();
	writeln("Static metadata (grouped by source SQL file):");
	writeln();
	writeln("  common.sql:");
	foreach(s; TABLES_COMMON)    writefln("    %s", s);
	writeln("  hardware.sql:");
	foreach(s; TABLES_HARDWARE)  writefln("    %s", s);
	writeln("  level0.sql:");
	foreach(s; TABLES_LEVEL0)    writefln("    %s", s);
	writeln("  level1.sql:");
	foreach(s; TABLES_LEVEL1)    writefln("    %s", s);
	writeln("  quicklook.sql:");
	foreach(s; TABLES_QUICKLOOK) writefln("    %s", s);
	writeln();
	writefln("Dynamic L0 bulk: any table in 'public' matching SQL LIKE '%s'", L0_BULK_LIKE);
	writeln("  (the naming pattern produced by l0table() in level0.sql)");
	writeln();
	writeln("Excluded: level2.sql (tset_*), monitor.sql (mon_*).");
	writeln("Untouched: any other table in public not listed above.");
	return 0;
}

/* ************************************************************************* */
/* stage subcommand: dastlm.json + level0/ extras support                    */

// Spawns:  psql -c "\copy public.<tbl> FROM '<file>' WITH (FORMAT binary)"
// psql's client-side \copy meta-command streams the local PGCOPY-binary
// file into a server-side COPY FROM STDIN on TEMP_DB.  Symmetric with
// save's spawnCopyOutL0 -- same wire format, opposite direction.
//
// Identifier safety: sTable is read from BACKUP_DIR/dastlm.json (which
// we control via save) not from operator input; sFilePath is a buildPath
// of BACKUP_DIR + the manifest's relative file entry.
private Pid spawnPsqlCopyIn(ClusterInfo cluster, string sDbName,
                            string sTable, string sFilePath){
	string sCopy = format(
		"\\copy public.\"%s\" FROM '%s' WITH (FORMAT binary)",
		sTable, sFilePath
	);
	string[] aCmd = ["psql",
	                 "-X",
	                 "-q",  // suppress 'COPY N' echo on success
	                 "-h", cluster.host,
	                 "-p", cluster.port,
	                 "-U", cluster.user,
	                 "-d", sDbName,
	                 "-v", "ON_ERROR_STOP=on",
	                 "-c", sCopy];

	string[string] env;
	foreach(k, v; environment.toAA()) env[k] = v;
	if(!cluster.password.empty) env["PGPASSWORD"] = cluster.password;

	return spawnProcess(aCmd, env);
}

// After pg_restore finishes, look for dastlm.json in BACKUP_DIR.  If
// absent, treat the backup as a plain pg_dump -Fd directory (preserving
// the original stage behavior).  If present:
//   - refuse if status != 'completed' (a failed-save dir is an operator
//     footgun to stage)
//   - if save_scope == 'subset', iterate l0_partial[] and COPY-FROM
//     each level0/<table>.pgcopy file into the matching public.<table>
//     on TEMP_DB
//
// Parallelism uses the same nJobs knob as pg_restore -- batched psql
// subprocesses, up to N concurrent, wait for whole batch before next.
private void loadDastlmExtras(ClusterInfo cluster, string sTempDb,
                              string sBackupDir, int nJobs){
	import std.file: readText;

	string sManifestPath = buildPath(sBackupDir, "dastlm.json");
	if(!sManifestPath.exists){
		infof("no dastlm.json in %s -- treating as plain pg_dump backup",
		      sBackupDir);
		return;
	}

	infof("found dastlm.json -- parsing manifest");
	JSONValue manifest;
	try {
		manifest = parseJSON(readText(sManifestPath));
	} catch(Exception e){
		throw new Exception(format(
			"could not parse %s: %s", sManifestPath, e.msg
		));
	}

	// Optional fields, with defaults for forward-compat with future
	// dastlm_save_fmt versions that might omit some keys.
	string sFmt    = ("dastlm_save_fmt" in manifest.object)
	                ? manifest["dastlm_save_fmt"].str : "unknown";
	string sStatus = ("status" in manifest.object)
	                ? manifest["status"].str : "unknown";
	string sScope  = ("save_scope" in manifest.object)
	                ? manifest["save_scope"].str : "unknown";

	infof("manifest: dastlm_save_fmt=%s, status=%s, save_scope=%s",
	      sFmt, sStatus, sScope);

	if(sStatus != "completed"){
		string sErr = ("error_msg" in manifest.object)
		             ? manifest["error_msg"].str : "(none)";
		throw new Exception(format(
			"refuse to stage: dastlm.json status='%s'.  error_msg: %s",
			sStatus, sErr
		));
	}

	if(sScope != "subset"){
		infof("save_scope=%s -- no L0 partial files to load", sScope);
		return;
	}

	if(!("l0_partial" in manifest.object)){
		warnf("subset save but no l0_partial[] in manifest -- nothing to load");
		return;
	}

	auto aPartial = manifest["l0_partial"].array;
	if(aPartial.length == 0){
		infof("l0_partial[] is empty -- nothing to load");
		return;
	}

	infof("loading %d L0 partial file(s) into %s (%d parallel)",
	      aPartial.length, sTempDb, nJobs);

	// Batched parallel psql COPY-FROMs.  Skips zero-row entries (a
	// .pgcopy file with header+trailer but no tuples is valid; loading
	// it is just no-op work).
	for(size_t nIdx = 0; nIdx < aPartial.length; ){
		size_t nEnd = min(nIdx + nJobs, aPartial.length);

		Pid[]    aPids;
		string[] aTables;

		foreach(i; nIdx .. nEnd){
			auto entry = aPartial[i];
			string sTable   = entry["table"].str;
			string sRelFile = entry["file"].str;
			long nRows = 0;
			if("rows" in entry.object){
				nRows = entry["rows"].integer;
			}

			if(nRows == 0){
				infof("  %s 0 rows in window", sTable);
				continue;
			}

			string sFile = buildPath(sBackupDir, sRelFile);
			if(!sFile.exists){
				throw new Exception(format(
					"manifest references %s but file is missing",
					sFile
				));
			}

			infof("  %s %d rows -> public.%s", sTable, nRows, sTable);
			auto pid = spawnPsqlCopyIn(cluster, sTempDb, sTable, sFile);
			aPids   ~= pid;
			aTables ~= sTable;
		}

		foreach(j, pid; aPids){
			int rc = wait(pid);
			if(rc != 0){
				throw new Exception(format(
					"psql COPY-FROM failed for table %s (exit %d)",
					aTables[j], rc
				));
			}
		}

		nIdx = nEnd;
	}

	infof("L0 partial load complete");
}

/* ************************************************************************* */
/* stage subcommand                                                           */

private int cmdStage(string[] pArgs){
	string sLevel         = "info";
	string sUser          = "";
	string sHost          = "";
	string sPort          = "";
	int    nJobs          = defaultJobs();
	string sSource        = "";
	string sTargetHint    = "";
	string sConnectDb     = "";
	bool   bRestage         = false;

	if(!getCmdOpts(pArgs,
		PROG_NAME ~ " stage",

		"Create TEMP_DB and restore a pg_dump directory backup into it",

		PROG_NAME ~ " stage [options] BACKUP_DIR TEMP_DB",

		// Description
		"Creates a fresh database TEMP_DB on the cluster, then runs
		pg_restore -Fd against BACKUP_DIR to load all schema and data.
		Writes a single-row stage_manifest_t inside TEMP_DB recording
		the input directory and any --source / --target-hint tags
		supplied; subsequent diff and merge subcommands read it.\v
		\v
		stage does NOT run safety gates -- it is a general dasTelem-
		shaped restore primitive. The dasTelem version and per-table
		column-equality checks fire at diff time (informational) and
		merge time (refusal, unless --force). Run 'diff' immediately
		after stage to verify the staged DB is mergeable.\v
		\v
		pg_restore is noisy by design; its full output is redirected to
		$TMPDIR/dastlm/<backup_leaf>.<temp_db>.stage.log .  On a non-zero
		pg_restore exit, the last 30 lines are tailed to stderr for
		immediate context and the full log path is printed.  Logs
		accumulate across runs; clean up with
		'find $TMPDIR/dastlm -mtime +14 -delete' at cron-time hygiene.\v
		\v
		Cleanup: TEMP_DB stays alive when stage finishes. Drop it
		manually with 'dropdb TEMP_DB' or let 'merge --drop-stage'
		take care of it on a successful merge.",

		// Footer
		"EXAMPLES\v
		\fStage a backup into a temp DB named tlm_scratch, tagging the\v
		\fupstream identity and intended merge target:\v
		\v
		\f    "~PROG_NAME~" stage --source 'tracers_tlm@sandwich.priv:5433' \\\v
		\f                       --target-hint tracers_sci \\\v
		\f                       ./bak_dir tlm_scratch\v
		\v
		\fStage to a remote cluster with credential overrides:\v
		\v
		\f    "~PROG_NAME~" stage -U postgres -H harlak.priv -p 5433 \\\v
		\f                       ./bak_dir tlm_scratch\v
		\v
		ENVIRONMENT\v
		\f$DASTELEM - libpq cluster connection string (user, host, port,\v
		\fpassword). -U/-H/-p override individual components.\v
		\v",

		// Args
		"user|u|U",
		"Override the cluster user from $DASTELEM.",
		&sUser,

		"host|H",
		"Override the cluster host from $DASTELEM. Uppercase -- lowercase
		-h is always help.",
		&sHost,

		"port|p",
		"Override the cluster port from $DASTELEM.",
		&sPort,

		"jobs|j",
		format("pg_restore parallelism.  Defaults to 1/4 of host CPU
		cores (currently %d on this %d-core host).",
		defaultJobs(), totalCPUs),
		&nJobs,

		"source|s",
		"Free-form tag identifying the upstream database the backup came
		from (e.g. 'tracers_tlm@sandwich.priv:5433'). Recorded in
		stage_manifest_t.source_tag and copied to merge_t.src_db when a
		later merge consumes this stage. Optional but recommended for
		durable audit history.",
		&sSource,

		"target-hint|t",
		"Free-form tag naming the intended merge target. Recorded in
		stage_manifest_t.target_hint; merge warns (but does not refuse)
		if the cmdline TARG_DB disagrees. Optional.",
		&sTargetHint,

		"connect-db|c",
		"Database to connect to when issuing 'CREATE DATABASE TEMP_DB'.
		TEMP_DB does not exist yet, so libpq has to authenticate against
		some other database first.  Defaults to 'postgres'.  Override
		when pg_hba.conf does not let the curator into 'postgres' --
		typically you point at a mission DB the curator IS allowed on
		(e.g. tracers_sci).",
		&sConnectDb,

		"restage",
		"Drop and recreate TEMP_DB if it already exists.  Required to
		re-stage into a name that's already been used; the typical cron
		use case where pg_hba.conf has a single fixed TEMP_DB name.
		For safety, even with this flag we refuse to drop a database
		that doesn't carry public.stage_manifest_t (the marker created
		only by this subcommand), so a typo'd TEMP_DB name pointing at
		a real mission DB is still rejected.",
		&bRestage,

		"level|l",
		"Log level: trace, info, warn, err. Defaults to info.",
		&sLevel,
	)) return 13;

	if(pArgs.length < 3){
		errorf("stage requires two positional args: BACKUP_DIR TEMP_DB. See -h.");
		return 13;
	}
	string sBackupDir = pArgs[1];
	string sTempDb    = pArgs[2];

	if(nJobs < 1){
		errorf("--jobs must be >= 1 (got %d).", nJobs);
		return 13;
	}

	loglevel(sLevel);

	ClusterInfo cluster;
	try {
		cluster = resolveCluster(sUser, sHost, sPort);
	} catch(Exception e){
		errorf("%s", e.msg);
		return 13;
	}

	infof("stage plan:");
	infof("  backup_dir  : %s", sBackupDir);
	infof("  temp_db     : %s", sTempDb);
	infof("  source      : %s", sSource.empty ? "(none)" : sSource);
	infof("  target-hint : %s", sTargetHint.empty ? "(none)" : sTargetHint);
	infof("  connect-db  : %s", sConnectDb.empty ? "postgres" : sConnectDb);
	infof("  cluster     : %s@%s:%s",
	      cluster.user, cluster.host, cluster.port);
	infof("  jobs        : %d", nJobs);
	infof("  log level   : %s", sLevel);

	try {
		preflightBackupDir(sBackupDir);

		// TEMP_DB reuse: cron-driven stagings against a single named
		// TEMP_DB are the normal deployment pattern, but DROP DATABASE
		// is destructive enough that the operator must opt in via
		// --restage.  Marker-based safety remains in effect even with the
		// flag: we won't drop a DB that lacks public.stage_manifest_t.
		if(tempDbExists(cluster, sTempDb, sConnectDb)){
			if(!bRestage){
				if(isStageDb(cluster, sTempDb)){
					errorf("database %s exists and looks like a prior stage "~
					       "DB.  Re-run with --restage to drop and recreate.",
					       sTempDb);
				} else {
					errorf("database %s exists but does not carry "~
					       "public.stage_manifest_t (the dastlm stage "~
					       "marker).", sTempDb);
					errorf("Refusing to touch an unfamiliar database.");
				}
				return 3;
			}
			// --restage set; marker check still required.
			if(!isStageDb(cluster, sTempDb)){
				errorf("database %s exists but does not carry "~
				       "public.stage_manifest_t.", sTempDb);
				errorf("--restage refuses to drop a database that lacks the "~
				       "dastlm stage marker -- belt-and-suspenders against "~
				       "a typo'd TEMP_DB name.  Drop manually if intended.");
				return 3;
			}
			infof("--restage: dropping prior stage db %s", sTempDb);
			logPriorStage(cluster, sTempDb);
			dropTempDb(cluster, sTempDb, sConnectDb);
		}

		createTempDb(cluster, sTempDb, sConnectDb);
		string sLogPath = stageLogPath(sBackupDir, sTempDb);
		restoreFull(cluster, sTempDb, sBackupDir, nJobs, sLogPath);
		loadDastlmExtras(cluster, sTempDb, sBackupDir, nJobs);
		writeStageManifest(cluster, sTempDb, sBackupDir, sSource, sTargetHint);
	} catch(Exception e){
		errorf("%s", e.msg);
		return 3;
	}

	infof("stage complete: %s ready for 'diff' or 'merge'", sTempDb);
	return 0;
}

/* ************************************************************************* */
/* diff subcommand                                                            */

private int cmdDiff(string[] pArgs){
	string sLevel     = "info";
	string sUser      = "";
	string sHost      = "";
	string sPort      = "";
	string sReportOut = "";

	if(!getCmdOpts(pArgs,
		PROG_NAME ~ " diff",

		"Compare a staged TEMP_DB against a live TARG_DB",

		PROG_NAME ~ " diff [options] TEMP_DB TARG_DB",

		// Description
		"Read-only comparison. Reads stage_manifest_t from TEMP_DB for
		forensic context, then runs the dasTelem version check and the
		per-table column-equality check against TARG_DB and prints any
		mismatches. For each in-scope table whose columns still match
		on both sides, queries row counts and a lower-bound count of
		source rows the destination is missing.\v
		\v
		diff never refuses and never modifies either database. If gates
		fail it prints the report and still attempts row counts on the
		subset of tables that are comparable.",

		// Footer
		"EXAMPLES\v
		\fDiff a staged TEMP_DB against tracers_sci:\v
		\v
		\f    "~PROG_NAME~" diff tlm_scratch tracers_sci\v
		\v
		ENVIRONMENT\v
		\f$DASTELEM - libpq cluster connection string. -U/-H/-p override.\v
		\v",

		// Args
		"user|u|U",
		"Override the cluster user from $DASTELEM.",
		&sUser,

		"host|H",
		"Override the cluster host from $DASTELEM. Uppercase -- lowercase
		-h is always help.",
		&sHost,

		"port|p",
		"Override the cluster port from $DASTELEM.",
		&sPort,

		"report-out|r",
		"Write the mismatch report to PATH in addition to stderr if any
		safety gate fails.",
		&sReportOut,

		"level|l",
		"Log level: trace, info, warn, err. Defaults to info.",
		&sLevel,
	)) return 13;

	if(pArgs.length < 3){
		errorf("diff requires two positional args: TEMP_DB TARG_DB. See -h.");
		return 13;
	}
	string sTempDb = pArgs[1];
	string sTargDb = pArgs[2];

	loglevel(sLevel);

	ClusterInfo cluster;
	try {
		cluster = resolveCluster(sUser, sHost, sPort);
	} catch(Exception e){
		errorf("%s", e.msg);
		return 13;
	}

	infof("diff plan:");
	infof("  temp_db    : %s", sTempDb);
	infof("  targ_db    : %s", sTargDb);
	infof("  cluster    : %s@%s:%s", cluster.user, cluster.host, cluster.port);
	infof("  report-out : %s", sReportOut.empty ? "(none)" : sReportOut);
	infof("  log level  : %s", sLevel);

	Connection temp   = null;
	Connection target = null;
	scope(exit){
		if(temp   !is null) destroy(temp);
		if(target !is null) destroy(target);
	}

	try {
		temp   = openConn(cluster, sTempDb);
		target = openConn(cluster, sTargDb);
	} catch(Exception e){
		errorf("connection failed: %s", e.msg);
		return 13;
	}

	// Forensic context from the staged DB's manifest
	try {
		auto res = temp.exec(
			"SELECT backup_dir, source_tag, target_hint, staged_at "~
			"FROM stage_manifest_t ORDER BY staged_at DESC LIMIT 1"
		);
		if(res.length > 0){
			string sBak = res[0][0].as!string;
			string sSrc = res[0][1].isNull ? "(none)" : res[0][1].as!string;
			string sHnt = res[0][2].isNull ? "(none)" : res[0][2].as!string;
			string sAt  = res[0][3].as!string;
			infof("stage_manifest_t in %s:", sTempDb);
			infof("  staged_at   : %s", sAt);
			infof("  backup_dir  : %s", sBak);
			infof("  source_tag  : %s", sSrc);
			infof("  target_hint : %s", sHnt);
		}
	} catch(Exception e){
		warnf("could not read stage_manifest_t (%s) -- continuing", e.msg);
	}

	// Safety gates (report only -- diff never refuses)
	try {
		auto vc = checkVersions(temp, target);
		if(vc.bAgree){
			infof("version check: both sides on dasTelem %s -- OK", vc.sSrcVersion);
		} else {
			warnf("dasTelem version mismatch:");
			warnf("  source: %s (TEMP_DB %s)", vc.sSrcVersion, sTempDb);
			warnf("  target: %s (TARG_DB %s)", vc.sTargetVersion, sTargDb);
		}
	} catch(Exception e){
		warnf("version check could not run: %s", e.msg);
	}

	ClassifiedTables ct;
	try {
		ct = classifyTables(temp, target);
	} catch(Exception e){
		errorf("%s", e.msg);
		return 3;
	}

	try {
		auto aDiffs = compareSchemas(temp, target,
		                             ct.aInBothStatic ~ ct.aInBothBulk);
		if(aDiffs.length > 0){
			reportMismatches(aDiffs);
		} else {
			infof("schema check: %d table(s) match -- OK",
			      ct.aInBothStatic.length + ct.aInBothBulk.length);
		}
	} catch(Exception e){
		warnf("schema check could not run: %s", e.msg);
	}

	if(ct.aSourceOnly.length > 0){
		warnf("Source-only in-scope tables (would be created by merge, "~
		      "not counted below):");
		foreach(t; ct.aSourceOnly) warnf("  %s", t);
	}

	// Row-count report for L0 bulk tables present on both sides.
	// "min_new_rows" counts source rows with tt2k > target's max(tt2k).
	// This is exact for typical append-only telemetry and a lower bound
	// otherwise (source rows whose tt2k is below target's max but absent
	// from target -- late arrivals, manual gap fills -- aren't counted).
	// A future 'dastlm_db_curate diff --audit' flag would run a full
	// cross-DB anti-join for the exact count; not yet implemented.
	//
	// Report goes to stdout rather than the INFO logger.  It's the
	// command's actual output (pipeable, parseable) -- INFO-prefixing
	// would corrupt downstream tools.  Status events around the report
	// (plan, version check, schema check) stay on INFO/stderr.
	enum int TBL_W = 22;
	enum int CNT_W = 14;
	stdout.writeln();
	stdout.writeln("L0 bulk row-count delta (target vs source -> merge):");
	stdout.writeln();
	stdout.writefln("%-*s %*s %*s %*s",
	                TBL_W, "table",
	                CNT_W, "cur_tgt_rows",
	                CNT_W, "src_rows",
	                CNT_W, "min_new_rows*");
	stdout.writeln("-".replicate(TBL_W + 1 + CNT_W + 1 + CNT_W + 1 + CNT_W));

	long nTgtTotal = 0;
	long nSrcTotal = 0;
	long nNewTotal = 0;

	foreach(sTable; ct.aInBothBulk){
		try {
			string sQuoted = target.escapeIdentifier(sTable);

			long nTgt = target.exec(format(
				"SELECT count(*) FROM public.%s", sQuoted
			))[0][0].as!string.to!long;

			long nSrc = temp.exec(format(
				"SELECT count(*) FROM public.%s", sQuoted
			))[0][0].as!string.to!long;

			// Compute a lower bound on the number of source rows that
			// target is missing.  Two cheap estimates, take the max:
			//   A) count of source rows with tt2k > target.max(tt2k)
			//      -- rows demonstrably past target's high-water mark
			//   B) count(source) - count(target), clamped to >= 0
			//      -- captures the mid-window gap-fill case (source has
			//      more rows than target, the difference must be missing
			//      from target regardless of where in tt2k space)
			// Both are valid lower bounds; max(A, B) is the tighter
			// bound we can compute without an anti-join.
			auto maxRes = target.exec(format(
				"SELECT max(tt2k) FROM public.%s", sQuoted
			));
			long nNewByTime;
			if(maxRes[0][0].isNull){
				nNewByTime = nSrc;  // target empty -> everything is new
			} else {
				long nMaxTgt = maxRes[0][0].as!string.to!long;
				nNewByTime = temp.exec(format(
					"SELECT count(*) FROM public.%s WHERE tt2k > %d",
					sQuoted, nMaxTgt
				))[0][0].as!string.to!long;
			}
			long nNewBySize = nSrc - nTgt;  // negative when src smaller
			long nNew = nNewByTime;
			if(nNewBySize > nNew) nNew = nNewBySize;
			if(nNew < 0) nNew = 0;

			nTgtTotal += nTgt;
			nSrcTotal += nSrc;
			nNewTotal += nNew;

			stdout.writefln("%-*s %*d %*d %*d",
			                TBL_W, sTable,
			                CNT_W, nTgt,
			                CNT_W, nSrc,
			                CNT_W, nNew);
		} catch(Exception e){
			warnf("%-*s could not count: %s", TBL_W, sTable, e.msg);
		}
	}

	stdout.writeln("-".replicate(TBL_W + 1 + CNT_W + 1 + CNT_W + 1 + CNT_W));
	stdout.writefln("%-*s %*d %*d %*d",
	                TBL_W, "TOTAL",
	                CNT_W, nTgtTotal,
	                CNT_W, nSrcTotal,
	                CNT_W, nNewTotal);
	stdout.writeln();
	stdout.writeln("* Minimum count of source pkts the destination is missing.");

	return 0;
}

/* ************************************************************************* */
/* merge subcommand                                                           */

private int cmdMerge(string[] pArgs){
	string sLevel     = "info";
	string sUser      = "";
	string sHost      = "";
	string sPort      = "";
	bool   bForce     = false;
	bool   bDropStage = false;

	if(!getCmdOpts(pArgs,
		PROG_NAME ~ " merge",

		"Merge rows from a staged TEMP_DB into TARG_DB",

		PROG_NAME ~ " merge [options] TEMP_DB TARG_DB",

		// Description
		"Reads stage_manifest_t from TEMP_DB to determine the upstream
		identity (merge_t.src_db). Re-runs both safety gates (dasTelem
		version + per-table column equality), refusing on failure with
		exit 4 unless --force.\v
		\v
		For each in-scope table merge uses ONE TRANSACTION on TARG_DB
		that contains both the data COPY and the merge_tbl_t bookkeeping
		row -- failed tables roll back cleanly with no half-states.
		Auto-creates any in-scope tables that exist in TEMP_DB but not
		yet in TARG_DB (in FK-dependency order).\v
		\v
		merge is RESUME-SAFE: re-running 'merge TEMP_DB TARG_DB' against
		the same TEMP_DB picks up where a crashed earlier run left off
		(skips tables already 'completed' under the prior run_id). No
		flag required.\v
		\v
		Conflict policy: L0 bulk tables use ON CONFLICT (tt2k) DO
		NOTHING; metadata tables use ON CONFLICT (pk) DO UPDATE.
		Target-only rows are never deleted.",

		// Footer
		"EXAMPLES\v
		\fMerge a staged tlm_scratch into tracers_sci and drop the stage\v
		\fafterward:\v
		\v
		\f    "~PROG_NAME~" merge --drop-stage tlm_scratch tracers_sci\v
		\v
		\fResume after a crash -- same command, same TEMP_DB:\v
		\v
		\f    "~PROG_NAME~" merge tlm_scratch tracers_sci\v
		\v
		ENVIRONMENT\v
		\f$DASTELEM - libpq cluster connection string. -U/-H/-p override.\v
		\v",

		// Args
		"user|u|U",
		"Override the cluster user from $DASTELEM.",
		&sUser,

		"host|H",
		"Override the cluster host from $DASTELEM. Uppercase -- lowercase
		-h is always help.",
		&sHost,

		"port|p",
		"Override the cluster port from $DASTELEM.",
		&sPort,

		"force|f",
		"Merge despite a safety gate failure. Rarely correct; binary
		COPY may fail or corrupt per-table.",
		&bForce,

		"drop-stage",
		"After a successful merge, drop TEMP_DB. Default is to leave it
		in place so the operator can re-run, diff, or inspect.",
		&bDropStage,

		"level|l",
		"Log level: trace, info, warn, err. Defaults to info.",
		&sLevel,
	)) return 13;

	if(pArgs.length < 3){
		errorf("merge requires two positional args: TEMP_DB TARG_DB. See -h.");
		return 13;
	}
	string sTempDb = pArgs[1];
	string sTargDb = pArgs[2];

	loglevel(sLevel);

	ClusterInfo cluster;
	try {
		cluster = resolveCluster(sUser, sHost, sPort);
	} catch(Exception e){
		errorf("%s", e.msg);
		return 13;
	}

	infof("merge plan:");
	infof("  temp_db    : %s", sTempDb);
	infof("  targ_db    : %s", sTargDb);
	infof("  cluster    : %s@%s:%s", cluster.user, cluster.host, cluster.port);
	infof("  force      : %s", bForce);
	infof("  drop-stage : %s", bDropStage);
	infof("  log level  : %s", sLevel);

	Connection temp   = null;
	Connection target = null;
	scope(exit){
		if(temp   !is null) destroy(temp);
		if(target !is null) destroy(target);
	}

	try {
		temp   = openConn(cluster, sTempDb);
		target = openConn(cluster, sTargDb);
	} catch(Exception e){
		errorf("connection failed: %s", e.msg);
		return 13;
	}

	// Self-heal: ensure merge_t / merge_tbl_t exist on the target.
	try {
		ensureMergeTables(target);
	} catch(Exception e){
		errorf("could not create/verify merge_t / merge_tbl_t: %s", e.msg);
		return 3;
	}

	// SAFETY GATE 1: dasTelem version match
	VersionCheckResult vc;
	try {
		vc = checkVersions(temp, target);
	} catch(Exception e){
		errorf("%s", e.msg);
		return 3;
	}
	if(!vc.bAgree){
		errorf("dasTelem version mismatch:");
		errorf("  source:  %s   (in TEMP_DB %s)", vc.sSrcVersion, sTempDb);
		errorf("  target:  %s   (in TARG_DB %s)", vc.sTargetVersion, sTargDb);
		if(!bForce){
			errorf("Upgrade the lagging side and re-stage.  --force overrides.");
			return 4;
		}
		warnf("--force in effect; proceeding past version mismatch");
	} else {
		infof("version check: both sides on dasTelem %s -- OK", vc.sSrcVersion);
	}

	// Classify in-scope tables
	ClassifiedTables ct;
	try {
		ct = classifyTables(temp, target);
	} catch(Exception e){
		errorf("%s", e.msg);
		return 3;
	}
	infof("tables: %d in_both_static, %d in_both_bulk, "~
	      "%d source_only, %d target_only",
	      ct.aInBothStatic.length, ct.aInBothBulk.length,
	      ct.aSourceOnly.length,   ct.aTargetOnly.length);

	// SAFETY GATE 2: per-table column equality
	SchemaDiff[] aDiffs;
	try {
		aDiffs = compareSchemas(temp, target,
		                        ct.aInBothStatic ~ ct.aInBothBulk);
	} catch(Exception e){
		errorf("%s", e.msg);
		return 3;
	}
	if(aDiffs.length > 0){
		reportMismatches(aDiffs);
		if(!bForce) return 4;
		warnf("--force in effect; proceeding past %d schema mismatch(es)",
		      aDiffs.length);
	} else {
		infof("schema check: %d table(s) match -- OK",
		      ct.aInBothStatic.length + ct.aInBothBulk.length);
	}

	// Banner: metadata merge deferred for now
	warnf("----------------------------------------------");
	warnf("     metadata merge not yet implemented");
	warnf("----------------------------------------------");
	if(ct.aInBothStatic.length > 0)
		warnf("  %d in-scope metadata tables present on both sides will "~
		      "NOT be merged this run.", ct.aInBothStatic.length);
	if(ct.aSourceOnly.length > 0){
		warnf("  Source-only in-scope tables (also skipped this run):");
		foreach(t; ct.aSourceOnly) warnf("    %s", t);
	}

	// Open the run in merge_t
	string sSrcDb;
	try {
		sSrcDb = readSrcDbFromManifest(temp);
	} catch(Exception){
		sSrcDb = "<no stage_manifest_t in TEMP_DB>";
	}
	string sCmdline = pArgs.join(" ");
	long runId;
	try {
		runId = beginRun(target, sSrcDb, sCmdline);
	} catch(Exception e){
		errorf("could not write 'started' merge_t row: %s", e.msg);
		return 3;
	}
	infof("merge run_id=%d  src_db=%s", runId, sSrcDb);

	// L0 bulk merge loop
	infof("merging %d L0 bulk table(s)...", ct.aInBothBulk.length);
	int nFailed = 0;
	foreach(sTable; ct.aInBothBulk){
		try {
			mergeBulkTable(temp, target, cluster, sTempDb, runId, sTable);
		} catch(Exception e){
			errorf("table %s failed: %s", sTable, e.msg);
			recordTableFailure(target, runId, sTable, e.msg);
			nFailed++;
		}
	}

	// Close out the run
	string sFinalStatus = nFailed > 0 ? "failed" : "completed";
	string sFinalErr    = nFailed > 0
		? format("%d table(s) failed during L0 bulk merge", nFailed)
		: null;
	try {
		finishRun(target, runId, sFinalStatus, sFinalErr);
		reportSummary(target, runId);
	} catch(Exception e){
		warnf("could not finalize merge_t / write summary: %s", e.msg);
	}

	if(bDropStage){
		if(nFailed == 0){
			warnf("--drop-stage requested but not yet wired; drop manually:");
			warnf("  dropdb -U %s -h %s -p %s %s",
			      cluster.user, cluster.host, cluster.port, sTempDb);
		} else {
			warnf("--drop-stage skipped because %d table(s) failed", nFailed);
		}
	}

	return nFailed > 0 ? 3 : 0;
}

/* ************************************************************************* */
/* main: subcommand dispatcher                                                */

int main(string[] pArgs){
	if(pArgs.length < 2){
		printTopHelp();
		return 13;
	}
	string sCmd = pArgs[1];
	// Pass the remaining args (program name + non-subcommand args) to
	// the subcommand handler so getCmdOpts sees the expected argv shape.
	string[] pSubArgs = pArgs[0..1] ~ pArgs[2..$];
	switch(sCmd){
		case "save":  return cmdSave(pSubArgs);
		case "stage": return cmdStage(pSubArgs);
		case "diff":  return cmdDiff(pSubArgs);
		case "merge": return cmdMerge(pSubArgs);
		case "scope": return cmdScope(pSubArgs);
		case "help":
		case "-h":
		case "--help":
			printTopHelp();
			return 0;
		default:
			errorf("Unknown subcommand: '%s'. Try '%s help'.", sCmd, PROG_NAME);
			return 13;
	}
}

/* ************************************************************************* */
/* Function stubs -- block-comment specifications, to be implemented in     */
/* subsequent revisions and replaced by real D code as each lands.          */

/* void ensureMergeTables(Connection target)
 *
 * Issues CREATE TABLE IF NOT EXISTS for public.merge_t and
 * public.merge_tbl_t in TARG_DB using the same column definitions as
 * deps/dastelem/sql/common.sql. Called unconditionally at the start
 * of merge after the TARG_DB connection is open. Idempotent. Throws
 * on connection or permission error.
 */

/* void createTempDb(ClusterInfo cluster, string sTempDb)
 *
 * Runs createdb against the cluster to create sTempDb. Caller is
 * responsible for cleanup (operator-controlled; stage never drops).
 * Throws on createdb failure (already exists, permissions, etc.) with
 * the underlying error surfaced.
 */

/* void restoreFull(ClusterInfo cluster, string sTempDb,
 *                  string sSrcPath, int nJobs)
 *
 * Runs pg_restore -Fd -j N -d sTempDb sSrcPath (full restore --
 * schema and data, both sections in one pass). Errors from pg_restore
 * on missing roles / btree_gist / ACL grants are the known-harmless
 * set documented in docs/tracers_sci_db_update.md; logged at warn but
 * do not abort.
 */

/* void writeStageManifest(Connection temp, string sBackupDir,
 *                         string sSourceTag, string sTargetHint)
 *
 * Issues the STAGE_MANIFEST_SQL CREATE TABLE in TEMP_DB and INSERTs a
 * single row with backup_dir = abspath(sBackupDir), source_tag = (NULL
 * if empty), target_hint = (NULL if empty), staged_at default to now()
 * UTC. Called at the end of stage.
 */

/* StageManifest readStageManifest(Connection temp)
 *
 * SELECTs the single stage_manifest_t row from TEMP_DB. Returns a
 * StageManifest struct (backup_dir, source_tag, target_hint, staged_at).
 * Throws if the table is missing (TEMP_DB was not produced by this
 * program's stage subcommand). Used by diff for context and by merge
 * to populate merge_t.src_db.
 */

/* Connection openConn(ClusterInfo cluster, string sDbname)
 *
 * Constructs a libpq connection string from cluster + dbname and
 * returns a new dpq2 Connection. Caller is responsible for
 * 'scope(exit) destroy(conn)'. Password from cluster.password is
 * spliced in without ever being written to a log line.
 */

/* VersionCheckResult checkVersions(Connection temp, Connection target)
 *
 * SAFETY GATE 1. SELECTs the version_t row for item='dasTelem' on both
 * sides. Returns a struct with both versions and a bool agree=. Caller
 * formats the diagnostic and decides whether to abort based on the
 * result and --force. Read-only; never modifies either side.
 */

/* ClassifiedTables classifyTables(Connection temp, Connection target)
 *
 * Returns a struct partitioning public-schema tables into:
 *   - in_both_static[]  metadata tables present in both
 *   - in_both_bulk[]    l0_*_t tables present in both
 *   - source_only[]     in-scope, present in temp but not target
 *   - target_only[]     in-scope, present in target but not temp
 *   - out_of_scope[]    present in one or both but not dasTelem-managed
 * Queried via information_schema.tables on both sides. Out-of-scope
 * tables get logged at debug for postmortem visibility.
 */

/* SchemaDiff[] compareSchemas(Connection temp, Connection target,
 *                             string[] tables)
 *
 * SAFETY GATE 2. For each named table pulls (column_name, data_type,
 * character_maximum_length, ordinal_position) from
 * information_schema.columns on both sides and emits a SchemaDiff for
 * any divergence. Empty return = all good, OK to proceed. Each
 * SchemaDiff carries enough structure for reportMismatches to
 * categorize as "target-missing", "source-missing", or "type-or-order".
 */

/* void reportMismatches(SchemaDiff[] diffs, string sReportOut)
 *
 * Pretty-prints to stderr in the format documented in the MISMATCH
 * REPORT FORMAT block above. If sReportOut is non-empty, also writes
 * the same content to that path. Caller is responsible for sequencing
 * (this function does not exit; it just emits the report). The
 * "Consider:" lines are synthesized per-finding by small helpers
 * inside this routine.
 */

/* long beginOrResumeRun(Connection target, string sSrcDb,
 *                       string sCmdline)
 *
 * Looks for the most-recent merge_t row with src_db matching sSrcDb.
 * If one exists with status='started', returns its run_id (resume
 * path). Otherwise INSERTs a fresh merge_t row with status='started',
 * mode='merge', src_db=sSrcDb, cmdline=sCmdline (with any password
 * redacted to '***'), and returns the new run_id. Wraps the INSERT in
 * its own short transaction so the row is visible to operators
 * watching from a separate psql session.
 */

/* void createMissingTables(ClusterInfo cluster, string sTempDb,
 *                          Connection target, string[] sources)
 *
 * For each source-only in-scope table, pg_dump --schema-only -t name
 * from sTempDb and pipes the output through psql against target.
 * Uses psql -1 so a parse error on any one table aborts the lot.
 * Iteration order is the static FK-safe order from allStaticTables().
 */

/* MergeResult mergeBulkTable(Connection temp, Connection target,
 *                            ClusterInfo cluster, string sTempDb,
 *                            long runId, string sTable)
 *
 * Per-l0_*_t table merge, single transaction containing both the data
 * COPY and the merge_tbl_t bookkeeping:
 *   BEGIN
 *   SET LOCAL synchronous_commit = off
 *   SET LOCAL maintenance_work_mem = '2GB'
 *   INSERT INTO merge_tbl_t (run_id, target_table, started_at, status)
 *     VALUES (runId, sTable, now(), 'started')
 *   CREATE TEMP TABLE stage (LIKE sTable INCLUDING DEFAULTS)
 *   spawn psql -h <cluster> -d sTempDb -c
 *     "COPY public.sTable TO STDOUT WITH (FORMAT binary)"
 *   target.exec("COPY pg_temp.stage FROM STDIN WITH (FORMAT binary)")
 *   pipe: read source stdout in 64K chunks, target.putCopyData(chunk)
 *   target.putCopyEnd()
 *   INSERT INTO public.sTable SELECT * FROM stage
 *     ON CONFLICT (tt2k) DO NOTHING
 *   capture rowcount via GET DIAGNOSTICS
 *   UPDATE merge_tbl_t SET rows_inserted=..., rows_skipped=...,
 *     completed_at=now(), status='completed'
 *     WHERE run_id = runId AND target_table = sTable
 *   COMMIT
 * Returns counts for the run-level summary. On failure the data txn
 * rolls back (along with the 'started' merge_tbl_t row); caller then
 * INSERTs a fresh 'failed' merge_tbl_t row in a separate short
 * transaction so the failure stays in the audit history, and
 * continues with the next table.
 */

/* MergeResult mergeMetaTable(Connection temp, Connection target,
 *                            ClusterInfo cluster, string sTempDb,
 *                            long runId, string sTable)
 *
 * Same shape as mergeBulkTable but with two differences:
 *   - the ON CONFLICT clause is DO UPDATE SET (every non-PK column
 *     gets EXCLUDED.col) -- requires reading the PK definition from
 *     pg_constraint at runtime to build the SET list
 *   - rows_updated is captured separately from rows_inserted (Postgres
 *     returns the combined count from INSERT ... ON CONFLICT DO UPDATE,
 *     so we get rows_updated by a pre-SELECT count of overlap)
 */

/* void countDeltas(Connection temp, Connection target, string[] tables)
 *
 * For each in-scope table on both sides with matching schemas, SELECT
 * count(*) on both sides plus an anti-join estimate of source rows a
 * merge would insert. Prints a tabular report to stdout. Used by the
 * diff subcommand. Does not write to either DB.
 */

/* void finishRun(Connection target, long runId, string sStatus,
 *                string sErrorMsg = null)
 *
 * UPDATE merge_t SET completed_at = now() at time zone 'utc',
 *                    status = sStatus, error_msg = sErrorMsg
 * WHERE run_id = runId.
 */

/* void reportSummary(Connection target, long runId)
 *
 * Console summary at the end of a merge run. Pulls all merge_tbl_t
 * rows for runId, sorts by target_table, prints columns: table,
 * src_rows, inserted, updated, skipped, status. Reads from the DB
 * rather than carrying counts in memory so the report is authoritative
 * even after a crash + resume.
 */

/* void dropTempDb(ClusterInfo cluster, string sTempDb)
 *
 * dropdb sTempDb against the cluster. Called by merge if --drop-stage
 * was set and the run completed successfully. Logs the drop at info
 * level so the operator sees the cleanup happened.
 */
