-- Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
--
-- This file is part of dasTelem, a space mission telemetry handling system
--
-- Permission is hereby granted, free of charge, to any person obtaining a
-- copy of this software and associated documentation files (the
-- "Software"), to deal in the Software without restriction, including
-- without limitation the rights to use, copy, modify, merge, publish,
-- distribute, sublicense, and/or sell copies of the Software, and to
-- permit persons to whom the Software is furnished to do so, subject to
-- the following conditions:
--
-- The above copyright notice and this permission notice shall be included
-- in all copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
-- OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
-- MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
-- IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
-- CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
-- TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
-- SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
--
-- SPDX-License-Identifier: MIT

-- v0.6.1_to_v0.7.0.sql
--
-- This script attaches the triggers v0.7.0 needs on your BULK data tables -- and
-- only that.  Everything else in v0.7.0 (the psep property column, the
-- tlm_curator role, the merge tables, the notify/mtime helper functions, the
-- version stamp) lives in the regular schema files and is put in place by the
-- normal `make init_db`, which drops and reloads the metadata tables from git.
--
-- But `make init_db` deliberately NEVER touches your bulk data tables (the
-- public l0*_t tables and the L2 data tables) -- they hold irreplaceable
-- measurements.  So the one thing it cannot do is add a trigger to an existing
-- bulk table.  That is this script's job: it backfills the mtime and insert-
-- NOTIFY triggers onto bulk tables that predate those features.  New bulk tables
-- get their triggers when they are created, so this only matters for older ones.
--
-- Run it as a superuser (creating triggers is a superuser job).  It is safe to
-- re-run -- each trigger is dropped-if-exists then recreated.
--
--     psql -U <superuser> -h <host> -p <port> -d <db> -f v0.6.1_to_v0.7.0.sql

\set ON_ERROR_STOP on

-- mtime bump function (also defined in level0.sql; repeated here so the backfill
-- works even on a database that has not reloaded the new schema yet).
create or replace function trig_l0_mtime() returns trigger
as $do$
begin
	new.mtime := now() at time zone 'utc';
	return new;
end;
$do$ language plpgsql;

-- L0 bulk tables (public.l0..._t): backfill the mtime (before-update) trigger.
do $do$
declare
	r record;
begin
	for r in
		select tablename from pg_tables
		where schemaname = 'public' and tablename ~ '^l0.+_x[0-9a-f]+_t$'
	loop
		execute format('drop trigger if exists mtime_%s on %I', r.tablename, r.tablename);
		execute format(
			'create trigger mtime_%s before update on %I '
			'for each row execute function trig_l0_mtime();',
			r.tablename, r.tablename
		);
		raise notice 'mtime trigger ensured on %', r.tablename;
	end loop;
end
$do$;

-- L0 bulk tables: backfill the insert-NOTIFY trigger the realtime (-w) readers
-- wait on.  trig_notify() predates v0.6.1 and is assumed present.  The trigger
-- name matches notifyInsert's convention: notify_<schema>_<table>.
do $do$
declare
	r record;
begin
	for r in
		select tablename from pg_tables
		where schemaname = 'public' and tablename ~ '^l0.+_x[0-9a-f]+_t$'
	loop
		execute format('drop trigger if exists notify_public_%s on %I', r.tablename, r.tablename);
		execute format(
			'create trigger notify_public_%s after insert on %I '
			'for each statement execute function trig_notify();',
			r.tablename, r.tablename
		);
		raise notice 'notify trigger ensured on %', r.tablename;
	end loop;
end
$do$;

-- L2 (table-set) bulk data tables also feed the realtime L2 reader, but they
-- live in each collection's own schema (tset_t.dbschema), named in
-- tset_ds_inst_t.datable -- not the public l0*_t pattern -- so find them through
-- the metadata.  Backfill the after-insert NOTIFY trigger; skip any table not
-- present in this database.
do $do$
declare
	r record;
begin
	for r in
		select distinct t.dbschema as sch, di.datable as tbl
		from tset_ds_inst_t di
		join tset_t t using (collection)
	loop
		if to_regclass(format('%I.%I', r.sch, r.tbl)) is null then
			raise notice 'L2 table %.% not present, skipped', r.sch, r.tbl;
			continue;
		end if;
		execute format('drop trigger if exists notify_%s_%s on %I.%I',
			r.sch, r.tbl, r.sch, r.tbl);
		execute format(
			'create trigger notify_%s_%s after insert on %I.%I '
			'for each statement execute function trig_notify();',
			r.sch, r.tbl, r.sch, r.tbl
		);
		raise notice 'notify trigger ensured on %.%', r.sch, r.tbl;
	end loop;
end
$do$;
