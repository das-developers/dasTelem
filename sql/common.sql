-- Copyright (C) 2024 Chris Piker <chris-piker@uiowa.edu>
--
-- This file is part of dasTelem, a space mission telemetry handling system
-- 
-- Licensed under the Apache License, Version 2.0 (the "License");
-- you may not use this file except in compliance with the License.
-- You may obtain a copy of the License at
-- 
--    http://www.apache.org/licenses/LICENSE-2.0
-- 
-- Unless required by applicable law or agreed to in writing, software
-- distributed under the License is distributed on an "AS IS" BASIS,
-- WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
-- See the License for the specific language governing permissions and
-- limitations under the License.

-- ------------------------------------------------------------------------ --
--                                                                          --
--                     DO NOT DROP YOUR DATABASE!                           --
--                                                                          --
--       The dasTelem schema is split into bulk storage tables and          --
--       decision tables. You do NOT need to drop your bulk storage         --
--       for most updates. Merely re-running this import and then           --
--       reloading your mission definition tables is usually good           --
--       enough.  If it's not, reads will fail but no other damage          --
--       is done.                                                           --
--                                                                          --
-- ------------------------------------------------------------------------ --

-- To load these files:
--
-- 1) If you don't have a databse yet, define one with 
-- 
--       create database [YOUR_DB] with encoding='UTF8';   
--
--    or the command line:
--
--        createdb -U postgres -h localhost -E UTF8 [YOUR_DB]
--
-- 2) Install, or reinstall the decision tree tables and functions
--
--    psql -U postgres -d [YOUR_DB] -h localhost -1 \
--      -f common.sql -f hardware.sql -f level0.sql -f level2.sql -f quicklook.sql
--
--    * The file load order is important.
--    * The "-1" above as it make everything load or rollback as a single transaction
--
-- 3) Load (or relead) your mission specific decision tree data.  Typically
--    this works the same as the statement above, other then the filenames.

-- Merge Operations Tables (no dependencies, dropped first)
drop table if exists merge_tbl_t;
drop table if exists merge_t;

-- L2: System, table datasets (data not from binary packets)
drop table if exists cat_ds_var_prop_t;
drop table if exists cat_ds_var_t;
drop table if exists cat_ds_dim_prop_t;
drop table if exists cat_ds_dim_t;
drop table if exists cat_ds_prop_t;
drop table if exists cat_ds_t;
drop table if exists cat_prop_t;
drop table if exists cat_t;


drop table if exists tset_ds_var_prop_t;
drop table if exists tset_ds_var_t;

drop table if exists tset_ds_dim_prop_t;
drop table if exists tset_ds_dim_t;

drop table if exists tset_ds_inst_t;
drop table if exists tset_ds_prop_t;
drop table if exists tset_ds_t;

drop table if exists tset_inst_prop_t;
drop table if exists tset_inst_t;

drop table if exists tset_prop_t;
drop table if exists tset_t;

-- QL: Calibration Tables
drop table if exists cal_var_t;
drop table if exists cal_var_prop_t;
drop table if exists cal_dim_prop_t;

drop table if exists cal_frame_prop_t;
drop table if exists cal_frame_t;
drop table if exists cal_compsys_t;

-- L1: Dataset Definition Tables
drop table if exists ds_var_chan_t;
drop table if exists ds_var_prop_t;
drop table if exists ds_var_t;

drop table if exists ds_dim_prop_t;
drop table if exists ds_dim_t;

drop table if exists ds_prop_t;
drop table if exists ds_t;

-- L0 Packet Header Tables
drop table if exists pkt_subcom_t;
drop table if exists pkt_hdr_t;
drop table if exists pkt_type_prop_t;
drop table if exists pkt_type_t;
drop table if exists pkt_base_t;

-- Hardware Tables
drop table if exists asm_member_t;

drop table if exists inst_model_prop_t;
drop table if exists inst_model_t;

drop table if exists inst_prop_t;
drop table if exists inst_t;

drop table if exists asm_prop_t;
drop table if exists asm_t;

drop table if exists tt2k_seg_t;
drop table if exists version_t;
drop table if exists mis_prop_t;  -- program or mission level properites

-- ------------------------------------------------------------------------- --
-- Common Infastructure                                                      --
-- ------------------------------------------------------------------------- --

-- Permissions and Roles ------------------------------------------------------

-- There are basically two levels of access/permissions
--
--  1. DB admin (postgres) can create structure
--  2. tlm_write can write to input tables (and create tables)
--  3. tlm_read can select from tables
--  4. public can't do anything.
--
do $do$
begin
	if not exists (
		select from pg_catalog.pg_roles where rolname = 'tlm_write'
	) then
		create role tlm_write;  -- not a login role
	end if;
end
$do$;

do $do$
begin
	if not exists (
		select from pg_catalog.pg_roles where rolname = 'tlm_read'
	) then
		create role tlm_read;  -- not a login role
	end if;
end
$do$;

do $do$
begin
	if not exists (
		select from pg_catalog.pg_roles where rolname = 'tlm_logger'
	) then
		create user tlm_logger;  -- This *is* a login role
	end if;
end
$do$;

do $do$
begin
	if not exists (
		select from pg_catalog.pg_roles where rolname = 'tlm_reader'
	) then
		create user tlm_reader;  -- This *is* a login role
	end if;
end
$do$;


grant tlm_read to tlm_logger;
grant tlm_read to tlm_reader;

grant tlm_write to tlm_logger;

-- Shutdown other postgres accounts on this server that are not in the telemetry
-- read or write group
revoke all on schema public from public;
alter default privileges revoke create on schemas from public;
alter default privileges revoke execute on functions from public;

-- Grant tlm_read group the ability to list tables, functions, etc in the public schema
grant usage on schema public to tlm_read;

-- Grant RO role the ability to select data from all existing public tables
grant select on all tables in schema public to tlm_read;

-- Grant the RO role the ability to select data from any new tables that may
-- be created (and new tables will be created)
alter default privileges in schema public grant select on tables to tlm_read;

-- Curator Role --------------------------------------------------------------
--
-- tlm_curator is the login role dastlm_db_curate connects as for stage /
-- diff / merge operations.  It needs more than tlm_write (must be able to
-- CREATE DATABASE for scratch staging, and CREATE on the public schema
-- for auto-creating in-scope source-only tables during merge), but is
-- DELIBERATELY:
--
--   * NOT a superuser
--   * NOT the owner of any mission database
--
-- A casual 'drop database THE_GOOD_ONE' issued by this role therefore
-- fails with
--   ERROR:  must be owner of database THE_GOOD_ONE
-- which is a small but real safety net for tired admins.  Pair with
-- 'ALTER DATABASE <mission_db> WITH IS_TEMPLATE true' on the target side
-- for layered protection (the template flag makes DROP DATABASE refuse
-- even from a superuser until the flag is cleared).

do $do$
begin
	if not exists (
		select from pg_catalog.pg_roles where rolname = 'tlm_curator'
	) then
		create user tlm_curator createdb;  -- login role with CREATEDB
	end if;
end
$do$;

grant tlm_read  to tlm_curator;
grant tlm_write to tlm_curator;

-- tlm_curator needs CREATE on public so dastlm_db_curate can auto-create
-- in-scope source-only tables during merge.  tlm_write already covers
-- INSERT/UPDATE/DELETE on existing tables; this adds the CREATE TABLE
-- right (which tlm_write does not grant on its own).
grant create on schema public to tlm_curator;

-- IMPORTANT:
--   RW user role is defined below, *after* support tables are created

-- Grant the RO role the ability to create temporary tables for intermediate
-- query results
do
$$
begin
  execute format('grant temporary on database %I to tlm_read;', current_database());
end;
$$;

--alter default privileges grant usage on types to tlm_read;

--NOTE: Example of Setting usage for user defined datatypes, if ever needed
--alter default privileges grant usage on types to tlm_read;

-- Get the current roles for a user (why is this not already in PostgreSQL?)
create or replace function roles(suser name default '') 
	returns table(rolname name) 
as $do$
begin
	if length(suser) = 0 then
	   return query select pg_roles.rolname as rolname from pg_roles
		       where pg_has_role(current_user,oid,'member');
	else
		return query select pg_roles.rolname as rolname from pg_roles
		       where pg_has_role(suser,oid,'member');
	end if;
end;
$do$ language plpgsql;

-- anyone can see thier own roles, but can't view others (aka no-arg version grant)
grant execute on function roles(name) to tlm_read;

-- Asychronous Notifications ---------------------------------------------- --

create or replace function trig_notify() returns trigger 
as $do$
begin
	execute format('notify %I;', TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME);
	-- the return value of AFTER triggers is ignored, just use null
	return null;  
end;
$do$ language plpgsql;

drop procedure if exists notifyInsert(text);  -- upgraded version below

create or replace procedure notifyInsert(sSchema text, sTable text)
language plpgsql
as $do$
begin
	execute format(
		'create trigger %I after insert on %I.%I '
		'for each statement execute function trig_notify();', 
		'notify_' || sSchema || '_' || sTable, sSchema, sTable
	);
end;
$do$;

-- TT2K Handling ---------------------------------------------------------- --

-- TODO: Add Handling for JPL's ephemeris time base in some future version

create table tt2k_seg_t (
	posix_0 int not null primary key,
	tt2k_0  bigint not null,
	utc_0 text not null
);

comment on table tt2k_seg_t is 
'Piecewise linear tanslation of POSIX seconds to TT2000 nanoseconds with assumed
constant slope.  Does not work well for times before 1972-01-01 since the TT to
UTC mapping did not use discrete leap seconds before that time.';

grant select on tt2k_seg_t to tlm_read;

create or replace function from_tt2k(tt2k bigint) returns timestamp as
$do$
declare
	dBillion double precision;
	nBillion bigint;
	dUnix double precision;
	rec record;
	tt_first bigint;
	ts timestamp;
begin
	dBillion = 1e9::double precision;
	nBillion = 1e9::bigint;
	for rec in
		-- Last item in table is NOT a leapsecond don't consult it
		select * from tt2k_seg_t where posix_0 != 0 order by posix_0 desc
	loop
		if tt2k >= rec.tt2k_0 then
			dUnix = ((tt2k - rec.tt2k_0)/dBillion) + rec.posix_0;
			ts = to_timestamp(dUnix) at time zone 'utc';
			return ts;
		-- Less then the base time, make sure it's not the previous leapsecond
		elsif tt2k >= (rec.tt2k_0 - nBillion) then
			raise exception 'No corresponding timestamp value for leapsecond at TT2000 %', tt2k;
		end if;
	end loop;

	select into tt_first min(tt2k_0) from tt2k_seg_t;
	dUnix =  (tt2k - tt_first)/dBillion;
	ts = to_timestamp(dUnix) at time zone 'utc';
	return ts;
end;
$do$ language plpgsql;

grant execute on function from_tt2k(bigint) to tlm_read;

comment on function from_tt2k(bigint) is 
'Convert from TT2000 nanoseconds since the epoch to a timestamp.  Note
that the actual leapsecond themselves have no representation in a 
timestamp and so since 1970-01-01 there are 29 individual seconds that
will not convert, though the vast majority of times are representable
as a timestamp.';

create or replace function to_tt2k(ts timestamp) returns bigint stable as
$do$
declare
	rec record;
	dUnix double precision;
	dBillion double precision;
	tt_first bigint;
	tt2k bigint;
begin
	dUnix = extract (epoch from ts);
	dBillion = 1e9::double precision;

	for rec in 
		select * from tt2k_seg_t order by posix_0 desc
	loop
		if dUnix >= rec.posix_0 then
			tt2k = ((dUnix - rec.posix_0)*dBillion)::bigint + rec.tt2k_0;
			return tt2k;
		end if;
	end loop;

	select into tt_first min(tt2k_0) from tt2k_seg_t;
	tt2k = dUnix*dBil::bigint + tt_first;
	return tt2k;
end;
$do$ language plpgsql;

comment on function to_tt2k(timestamp) is 
	'Given a timestamp without a time zone, convert to nanoseconds since
	2000-01-01 11:58:55.816.  Note that timestamps in PostgreSQL are only
	have microseconds precision so the resulting tt2k has an uncertianty
	of +/- 500 nanoseconds.';

grant execute on function to_tt2k(timestamp) to tlm_read;

-- TT2000 Conversions ----------------------------------------------------- --

insert into tt2k_seg_t (posix_0, tt2k_0, utc_0) values 
	(1483228800,  536500869184000000, '2017-01-01'),
	(1435708800,  488980868184000000, '2015-07-01'),
	(1341100800,  394372867184000000, '2012-07-01'),
	(1230768000,  284040066184000000, '2009-01-01'),
	(1136073600,  189345665184000000, '2006-01-01'),
	( 915148800,  -31579135816000000, '1999-01-01'),
	( 867715200,  -79012736816000000, '1997-07-01'),
	( 820454400, -126273537816000000, '1996-01-01'),
	( 773020800, -173707138816000000, '1994-07-01'),
	( 741484800, -205243139816000000, '1993-07-01'),
	( 709948800, -236779140816000000, '1992-07-01'),
	( 662688000, -284039941816000000, '1991-01-01'),
	( 631152000, -315575942816000000, '1990-01-01'),
	( 567993600, -378734343816000000, '1988-01-01'),
	( 489024000, -457703944816000000, '1985-07-01'),
	( 425865600, -520862345816000000, '1983-07-01'),
	( 394329600, -552398346816000000, '1982-07-01'),
	( 362793600, -583934347816000000, '1981-07-01'),
	( 315532800, -631195148816000000, '1980-01-01'),
	( 283996800, -662731149816000000, '1979-01-01'),
	( 252460800, -694267150816000000, '1978-01-01'),
	( 220924800, -725803151816000000, '1977-01-01'),
	( 189302400, -757425552816000000, '1976-01-01'),
	( 157766400, -788961553816000000, '1975-01-01'),
	( 126230400, -820497554816000000, '1974-01-01'),
	(  94694400, -852033555816000000, '1973-01-01'),
	(  78796800, -867931156816000000, '1972-07-01'),
	(  63072000, -883655957816000000, '1972-01-01'),
	
	-- Warning: Mapping is not linear for dates below Jan. 1st, 1972. but we're
	-- pretending it is. The actual TT2000 value for 1970-01-01 is listed here, 
	-- but those seconds don't have a slope of 1e9 with tt2000 seconds, so we're
	-- going to patch in a linear version since there are no mission times
	-- during 1970-01-01 but we do need to be able to handle that date due to
	-- errors in the posix time field for some I&T packets.
	--(       0, -946727959814622001, '1970-01-01')

	(         0, -946727958816000000, '1970-01-01')
;

-- ------------------------------------------------------------------------- --
-- Overall Properties                                                        --
-- ------------------------------------------------------------------------- --

-- Make the base schema info queriable ------------------------------------- --

create table version_t (
	item varchar(32) not null,
	applies varchar(32),
	version varchar(16) not null,
	revdate timestamp without time zone not null,

	unique(item,applies)
);

comment on table version_t is 
'Holds version numbers of components within the
database.  There is usually one entry for the 
base schema, and then others for instrument 
configurations';

-- Update the schema version each time it changes so folks have an idea what is loaded
insert into version_t (item,applies,version,revdate)
	values ('dasTelem',null,'0.7.0','2026-06-08');


create table mis_prop_t (
	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',
	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[ -{}~]$' or psep in (E'\n', E'\t', E'\r') ),

	unique(pname)
);

comment on table mis_prop_t is
'Properties to attach to all streams for the mission '
'project if the stream can transmit properties';

-- ------------------------------------------------------------------------- --
-- Merge Operations                                                          --
-- ------------------------------------------------------------------------- --

-- Tracking tables for the dastlm_db_curate program's merge subcommand,
-- which merges a pg_restore directory-format backup into a live
-- dasTelem database.
-- The general use case is downstream databases that build on dasTelem
-- (adding their own non-dasTelem tables) and need to absorb new bulk
-- data from an upstream backup without losing their own additions.
--
-- Policy: upstream source wins on row-overlap for dasTelem-managed
-- metadata tables; L0 bulk rows are never overwritten (TT2000 PK,
-- ON CONFLICT DO NOTHING).  Target-only rows are never deleted.
-- Tables in the public schema that dastlm_db_curate does not recognize
-- (e.g. sci.* extras living in public, or non-dasTelem mission tables)
-- are not touched.

create table merge_t (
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

comment on table merge_t is
'One row per dastlm_db_curate merge invocation.  src_db identifies the
source database the merged rows came from -- typically a tag of the form
''tracers_tlm@sandwich.priv:5433'' supplied via --source on stage and
read from the staged DB''s stage_manifest_t at merge time, or the fallback
''pgrestore:/absolute/path/to/dir/'' when no tag was supplied.  The row
lives in the target database, so the target identity is implicit: which
DB you queried to see this row IS the target.  mode is ''merge'' for now;
the check is in place so future verbs (e.g. cleanup) can extend it via
ALTER TABLE.  cmdline holds the full argv (with any password redacted to
''***'') for postmortem.';

grant select on merge_t            to tlm_read;
grant select on merge_t_run_id_seq to tlm_read;  -- bigserial under run_id


create table merge_tbl_t (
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

comment on table merge_tbl_t is
'One row per table touched per merge run.  Conflict policy varies by
table class: for L0 bulk tables (matching ''l0%_t''), the merge uses
INSERT ... ON CONFLICT(tt2k) DO NOTHING -- TT2000 is the bulk PK and
source rows that already exist in the target are counted in rows_skipped.
For dasTelem metadata tables (everything else in the in-scope universe
named by common/hardware/level0/level1/quicklook.sql), the merge uses
INSERT ... ON CONFLICT(pk) DO UPDATE -- source wins on overlap, counted
in rows_updated.  Target-only rows are never deleted, so downstream
databases keep their own additions across merges.  status=''skipped''
indicates the table was in-scope but not merged this run, typically due
to schema mismatch between source and target (use --force to merge anyway).';

grant select on merge_tbl_t to tlm_read;


-- ------------------------------------------------------------------------- --
-- User Interface strings                                                    --
-- ------------------------------------------------------------------------- --

-- User interface text by language.  Tools such as dastlm_admin read this
-- to label columns and tables for non-programmers.  Data rows live in
-- sql/ui_LANG.sql (ui_en.sql to start); this file only defines the table.
create table ui_t (
	class varchar(32) not null,  -- 'column', 'table'; others as tools need them
	item   varchar(64) not null,  -- a column name, a table name, ...
	lang  char(2) not null,      -- ISO 639-1 code
	label text not null,         -- short, for column headers and tight spaces
	title text,                  -- longer, for headings and record views
	tip   text,                  -- hover help
	primary key (class, item, lang)
);
