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
import std.algorithm:         canFind, endsWith, sort, startsWith;
import std.array:             array, join, replicate;
import std.conv:              to;
import std.file:              DirEntry, SpanMode, dirEntries, exists, isDir;
import std.format:            format;
import std.path:              absolutePath, buildPath;
import std.process:           Config, Redirect, environment, pipeProcess,
                              spawnProcess, wait;
import std.stdio:             File, stderr, stdout, writefln, writeln;
import std.string:            empty, indexOf, split;

import das2.log:              loglevel, infof, warnf, errorf;
import das2.producer:         getCmdOpts;

// Re-exports dpq2's Connection plus dasTelem-side helpers; matches the
// pattern used by the other dastlm_* scripts.
import dastelem.dbase:        Connection, as;

/* ************************************************************************* */
/* Constants and in-scope table definitions                                  */

private enum string DEF_CLUSTER_ENV = "DASTELEM";
private enum string PROG_NAME       = "dastlm_db_curate";
private enum int    DEF_JOBS        = 4;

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

// Spawns 'pg_restore -Fd -j N -d TEMP_DB -h H -p P -U U BACKUP_DIR'.
// This is one of the irreducible subprocess calls -- libpq has no API
// for restoring a custom-format dump.  PGPASSWORD is passed through
// the same way as for any other libpq subprocess.
//
// pg_restore returns non-zero for a handful of known-harmless errors
// (missing roles, btree_gist extension not installed, ACL grants on
// btree_gist functions -- documented in docs/tracers_sci_db_update.md).
// We log the non-zero exit at WARN and continue; the operator runs
// diff next to verify the data actually landed.  A real corrupt-dump
// failure will surface clearly in pg_restore's stderr above the warn.
private void restoreFull(ClusterInfo cluster, string sTempDb,
                         string sSrcPath, int nJobs){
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
		warnf("pg_restore exited %d.  If the errors above are the known-"~
		      "harmless set (missing roles, btree_gist, ACL grants), "~
		      "proceed to diff/merge.  Otherwise drop %s and investigate.",
		      nRc, sTempDb);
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
	writeln();
	writeln("USAGE");
	writefln("  %s SUBCOMMAND [args...]", PROG_NAME);
	writeln();
	writeln("SUBCOMMANDS");
	writeln("  stage  BACKUP_DIR TEMP_DB     Create TEMP_DB and restore the");
	writeln("                                pg_dump directory backup into it.");
	writeln("                                Optionally tags the upstream and");
	writeln("                                intended target for later merges.");
	writeln("  diff   TEMP_DB TARG_DB        Compare a staged TEMP_DB to");
	writeln("                                TARG_DB: gates plus per-table");
	writeln("                                row-count deltas. Read-only.");
	writeln("  merge  TEMP_DB TARG_DB        Merge rows from TEMP_DB into");
	writeln("                                TARG_DB. Writes audit rows.");
	writeln("                                Refuses on gate failure unless");
	writeln("                                --force. Resume-safe.");
	writeln("  scope                         Print the in-scope dasTelem");
	writeln("                                table universe and exit.");
	writeln("  help                          Print this help and exit.");
	writeln();
	writefln("Use '%s SUBCOMMAND -h' for help on a specific subcommand.", PROG_NAME);
	writeln();
	writeln("CLUSTER CONNECTION");
	writefln("  $%s supplies the libpq cluster connection (host, port, user,", DEF_CLUSTER_ENV);
	writeln("  password). Override components with -U USER, -H HOST (uppercase --");
	writeln("  lowercase -h is help), -p PORT. TEMP_DB and TARG_DB are always");
	writeln("  positional dbname args; any dbname inside $DASTELEM is ignored.");
	writeln();
	writeln("EXIT CODES");
	writeln("  0   success");
	writeln("  3   merge ran but at least one table failed");
	writeln("  4   safety gate refused; use --force to override");
	writeln("  13  bad command-line arguments");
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

grant select on merge_t     to tlm_read;
grant select on merge_tbl_t to tlm_read;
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

	infof("  %s: src=%d, tgt_pre=%d", sTable, r.src_rows, r.tgt_rows_pre);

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
	// look hung between its "src=N, tgt_pre=M" and "inserted=X" lines).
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

	infof("  %s: inserted=%d, skipped=%d",
	      sTable, r.rows_inserted, r.rows_skipped);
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
// so the report stays correct even after a crash-resume.
private void reportSummary(Connection target, long runId){
	auto res = target.exec(format(
		"SELECT target_table, src_rows, rows_inserted, rows_skipped, status, "~
		"COALESCE(error_msg, '') "~
		"FROM merge_tbl_t WHERE run_id = %d ORDER BY target_table",
		runId
	));

	infof("");
	infof("merge summary (run_id=%d):", runId);
	infof("  %-32s %12s %12s %12s  %-10s",
	      "table", "src_rows", "inserted", "skipped", "status");
	infof("  %s", "-".replicate(32+1+12+1+12+1+12+2+10));
	foreach(i; 0 .. res.length){
		string  sTbl  = res[i][0].as!string;
		string  sSrc  = res[i][1].isNull ? "-" : res[i][1].as!string;
		string  sIns  = res[i][2].isNull ? "-" : res[i][2].as!string;
		string  sSkp  = res[i][3].isNull ? "-" : res[i][3].as!string;
		string  sStat = res[i][4].as!string;
		string  sErr  = res[i][5].as!string;
		infof("  %-32s %12s %12s %12s  %-10s%s",
		      sTbl, sSrc, sIns, sSkp, sStat,
		      sErr.empty ? "" : "  err=" ~ sErr);
	}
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
		"AUTHOR\v
		\fChris Piker <chris-piker@uiowa.edu> via Claude Opus 4.7",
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
/* stage subcommand                                                           */

private int cmdStage(string[] pArgs){
	string sLevel         = "info";
	string sUser          = "";
	string sHost          = "";
	string sPort          = "";
	int    nJobs          = DEF_JOBS;
	string sSource        = "";
	string sTargetHint    = "";
	string sConnectDb = "";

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
		\v
		AUTHOR\v
		\fChris Piker <chris-piker@uiowa.edu> via Claude Opus 4.7",

		// Args
		"user|U",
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
		"pg_restore parallelism. Defaults to 4.",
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
		createTempDb(cluster, sTempDb, sConnectDb);
		restoreFull(cluster, sTempDb, sBackupDir, nJobs);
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
		on both sides, queries row counts and an anti-join estimate of
		source rows a merge would actually insert.\v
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
		\v
		AUTHOR\v
		\fChris Piker <chris-piker@uiowa.edu> via Claude Opus 4.7",

		// Args
		"user|U",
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
	// "merge_to_tgt" approximates how many rows merge would actually
	// INSERT by counting source rows whose tt2k exceeds target's max.
	// This is exact for append-only telemetry (TRACERS's common case)
	// and a lower bound otherwise.  Exact cross-DB anti-join is v1.1.
	infof("");
	infof("L0 bulk row-count delta (target vs source -> merge):");
	infof("");
	infof("  %-32s %14s %14s %14s",
	      "table", "cur_tgt_rows", "src_rows", "merge_to_tgt*");
	infof("  %s", "-".replicate(32 + 1 + 14 + 1 + 14 + 1 + 14));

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

			// target's max(tt2k); NULL if target table is empty
			auto maxRes = target.exec(format(
				"SELECT max(tt2k) FROM public.%s", sQuoted
			));
			long nNew;
			if(maxRes[0][0].isNull){
				nNew = nSrc;  // target empty -> every source row would land
			} else {
				long nMaxTgt = maxRes[0][0].as!string.to!long;
				nNew = temp.exec(format(
					"SELECT count(*) FROM public.%s WHERE tt2k > %d",
					sQuoted, nMaxTgt
				))[0][0].as!string.to!long;
			}

			nTgtTotal += nTgt;
			nSrcTotal += nSrc;
			nNewTotal += nNew;

			infof("  %-32s %14d %14d %14d", sTable, nTgt, nSrc, nNew);
		} catch(Exception e){
			warnf("  %-32s could not count: %s", sTable, e.msg);
		}
	}

	infof("  %s", "-".replicate(32 + 1 + 14 + 1 + 14 + 1 + 14));
	infof("  %-32s %14d %14d %14d",
	      "TOTAL", nTgtTotal, nSrcTotal, nNewTotal);
	infof("");
	infof("* New rows estimated from table row counts.  A \"0\" here may");
	infof("  still insert new data if the target contains rows not found");
	infof("  upstream.");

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
		\v
		AUTHOR\v
		\fChris Piker <chris-piker@uiowa.edu> via Claude Opus 4.7",

		// Args
		"user|U",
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
