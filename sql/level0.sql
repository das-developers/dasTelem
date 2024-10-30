-- Basic packet telemetry database structure.  Run this as the postgres user.
-- 
-- Create with the SQL statement: 
--
--   create database [YOUR_DB] with encoding='UTF8';   
--
-- or the command line:
--
--   createdb -U postgres -h localhost -E UTF8 [YOUR_DB]
--
-- Then load via: 
--
--   psql -U postgres -d [YOUR_DB] -h localhost -1 -f level0.sql
--
-- The -1 is important as it makes the load a single transaction
--
-- This file provides basic user roles, time and model number handling, and a
-- listing of Level 0 packet IDs (called APIDS in CCSDS). The companion file,
-- level1.sql, provides higher level concepts such as data streams and channels.

-- Drop any software operations tables that exist but *DO NOT* drop any 
-- telemetry data tables!!

drop table if exists cal_t;
drop table if exists cprop_t;

drop table if exists subcom_t;
drop table if exists chan_t;
drop table if exists var_t;
drop table if exists pprop_t;
drop table if exists param_t;
drop table if exists dprop_t;
drop table if exists dataset_t;
drop table if exists time_seg_t;
drop table if exists aprop_t;
drop table if exists member_t;
drop table if exists assembly_t;
drop table if exists mprop_t;
drop table if exists model_t;
drop table if exists packet_t;
drop table if exists iprop_t;
drop table if exists apid_t;
drop table if exists inst_t;
drop table if exists prop_t;
drop table if exists header_t;
drop table if exists conv_t;
drop table if exists version_t;

-- Permissions and Roles ------------------------------------------------------
-- There are basically to levels of access/permissions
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

-- IMPORTANT:  
--   RW user role is defined below, *after* support tables are created

-- Grant the RO role the ability to create temporary tables for intermediate
-- query results
grant temporary on database tracers_tlm to tlm_read;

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


-- Instrument Types ------------------------------------------------------- --
create table inst_t(
	instrument varchar(16) not null primary key,
	label text not null,
	institution text,
	tech_name text,   -- All these
	tech_email text,  -- should be
	sci_name text,    -- in a property
	sci_email text    -- instead
);

-- Make the base schema queriable ----------------------------------------- --
create table version_t (
	item varchar(32) not null primary key,
	applies varchar(32) default null,
	version varchar(16) not null,
	revdate timestamp without time zone not null
);

-- Telemetry Headers ----------------------------------------------------- --

create table conv_t(
	convention varchar(16) not null,
	base varchar(16) check(base in ('ccsds')), -- only understands one base convention for now
	info text not null,
	primary key (convention)
);

comment on table conv_t is 
'Defines an L0 packet header convention so that fields
for a particular header type may be grouped together';

-- For level 0 operations we need to know the following things about packets
--
-- 1. How big are they?               (ccsds)
-- 2. What order do they go in?       (ccsds, partial) 
-- 3. What time were they collected?  
-- 4. Are they segmented?             (ccsds)
-- 5. Are they compressed?            (ccsds,)
-- 6. What observatory are they from? (ccsds, partial)
-- 7. What instrument are they from?  (ccsds, partial)   
--
-- The CCSDS standard takes almost takes care of this, but it punts the 
-- time code to a secondary field.  CCSDS does provide a packet ID, and
-- from this tables can be generated which (maybe?) define the instrument
-- and observatory (or maybe not.)  The following table defines where
-- to find critical items needed for L0 operations.  It adds to the
-- basic convention above.  
--
-- The Important fields are:
-- 
-- SCLK -> Defines the partition and units for the SCLK
-- ASSEMBLY -> Defines the observing platform
-- SYNC -> Defines any sync bytes that proceed packets
-- CRC -> Defines any trailing bytes that contain a encoding check

create table header_t(
	convention varchar(16) not null,
	field varchar(16) not null, -- the name of a header field
	info text not null,

	-- Starting bit number
	start smallint,
	bits  smallint,
	enc varchar(6) not null check (enc in (
		'byte','ubyte','BEint','BEuint','BEreal','LEint','LEuint','LEreal'
	)),
	units varchar(32),

	-- Expected value (for fixed regions)

	foreign key (convention) references conv_t(convention),
	primary key (convention, field)
);

comment on table header_t is 
'Extra header fields critical to Level 0 handling not defined by
the base specification';

comment on column header_t.field is 
'The name of this field defined by this row, unlike most names,
these have special meanings and are thus CAPITOLs.  Currently
understood ones are ASSEMBLY, CRC, SCLK_*, and SYNC';


-- Telemetry Packets ------------------------------------------------------ --

create table packet_t(
	-- Instead of using fields from the header_t to define the packet ID etc, use
	-- one of the compiled in defaults.
	convention varchar(16) not null references conv_t(convention) on update cascade,

	l0id smallint not null primary key,
	instrument varchar(16) not null references inst_t (instrument) on update cascade,
	
	-- TODO: Remove this column
	label text,  -- Title for this data (should be in a property)

	max_bytes int not null, -- Size of the buffer to allocate for dealing with 1 of these packets

	segments smallint default 1,    -- max number of segments needed to make a set, 
	                               -- 0 = variable. 1 = not segmented
	                               -- It is assumed that header_t an field_t handle the
	                               -- segmentation convention
	compressed bool default false,
	dcmp_iface  varchar(32),-- A short exact string denoting the interface standard
	dcmp_plugin text,       -- The plugin decompressor lib for this packet 
	dcmp_extra  text[][3]   -- optional keyword-type-value triplets containing extra
	                        -- information depending on the value in dcmp_iface
);

comment on table packet_t is 
'Lists the defined packets for the mission, with details
on low-level binary processing prior to conversion to 
level 1 values.';

comment on column packet_t.l0id is 
'The Level-0 packet ID for this packet type';

comment on column packet_t.instrument is
'The instrument within an assembly that produces these packets';

comment on column packet_t.max_bytes is
'Size of internal buffer to allocate for processing these packets
exact packet size is determined from reading the size bytes';

comment on column packet_t.segments is 
'Number of segments needed to make a set, 0 = variable';

comment on column packet_t.compressed is 
'If true, this packet type must be run through a decompression stage before its
channels are parsable by rules in table chan_t.';

comment on column packet_t.dcmp_plugin is 
'The filesystem path to a plugin that handles decompression for this packet type.';

comment on column packet_t.dcmp_iface is 
'The inteface standard used by the plugin, right now only "dastelem-v0.1"
is supported.  This standard is defined in docs/decomp_plugins.md';

comment on column packet_t.dcmp_extra is
'Extra keyword value pairs.  The meaning of these depends on the value in
dcmp_iface';


-- Packet tables ---------------------------------------------------------- --

create table model_t ( 
	instrument varchar(16) not null,
	model      varchar(3) not null,
	mid        smallint not null check (mid > -1 and mid <= 63),
	label      text not null,
	info text not null,
	
	foreign key(instrument) references inst_t(instrument),
	primary key (instrument, model)

);

comment on table model_t is
'Relates embeddable instrument serial numbers to human readable mnemonics.';

-- Assemblies ------------------------------------------------------------- --

-- Often you want to know what sets of instruments were connected at the
-- same time.  That is the purpose of the assembly table.  It relates 
-- groups of instruments and a CDPU to a platform.

create table assembly_t (
	assembly varchar(16) not null primary key,  -- a short token
	l0id smallint,                              -- an ID that may appear in packets
	notes text
);

comment on table assembly_t is 
'A collection of instrument models, such as a spacecraft or
instrument suite.  In this version of the dastelem schema,
assemblies are not nestable.';

create table member_t (
	assembly   varchar(16) not null references assembly_t(assembly),
	instrument varchar(16) not null,
	model      varchar(3) not null,
	-- When model became a member of an assembly in tt2k units
	ttbeg      bigint not null, 
	 -- When model was removed from an assembly, if it was removed
	ttend      bigint not null default 2951350269184000000  -- A 90th birthday
);

comment on table member_t is 
'A member of an assembly over a defined time range.
Instrument models may move among assemblies during the
build phase of a mission.
';

create or replace function trig_member() returns trigger 
as $do$
declare
	rtup RECORD;
	old_end bigint;
	new_end bigint;
begin
	for rtup in
		select assembly,ttbeg,ttend from member_t where
			instrument = NEW.instrument and model = NEW.model and
			assembly <> NEW.assembly
		order by ttbeg
	loop
		-- check for null begin times
		if NEW.ttbeg is null then
			raise exception 'NEW ttbeg can not be null';
		end if;

		old_end = rtup.ttend;
		
		if NEW.ttend is null then
			new_end = 2951350269184000000;  -- A 90th birthday
		else
			new_end = NEW.ttend;
		end if;

		-- Check for overlaps
		--raise notice 'new time (%,%) old time (%,%)', NEW.ttbeg, NEW.ttend, rtup.ttbeg, rtup.ttend;
		
		if NEW.ttBeg < old_end and new_end > rtup.ttbeg then
			raise exception 
				'An instrument model is already part of assembly % starting at % (%)',
				rtup.assembly, rtup.ttbeg, from_tt2k(rtup.ttbeg);
			return null;
		end if;
	end loop;

	return NEW;
end;
$do$ language plpgsql;

create trigger trig_member before insert or update on member_t
	for each row execute function trig_member();

-- Here is an example L0 instrument data table. These are created, typically
-- by the tlm_logger using the "security definer" function makel0table().
--
-- create table l0msc_sim_x242_t (
--   tt2k bigint not null primary key,
--   slew bigint not null default 0,
--   segno smallint default null,
--   mtime timestamp without time zone default( now() at time zone(''utc'')),
--   crc int not null,
--   source text check(char_length(source) < 48) not null,
--   packet bytea not null
-- );

-- Determine the name of any L0 table ----------------------------------------
--
-- This version expects an explicit model token, the other version can determine
-- the model token from the model id.

drop function if exists l0table(int, text);

create function l0table(nL0Id int, sModel text) 
	returns text 
as $do$
declare
	sInst  text;
	nModel smallint;
begin
	select instrument into sInst from packet_t where packet_t.l0id = nL0Id;
	if not found then 
		raise exception 'Packet ID 0x% not found in packet_t', to_hex(nL0Id);
	end if;

	select mid into nModel from model_t where 
		model_t.instrument = sInst and model_t.model = lower(sModel);
	if not found then
		raise exception 'Model % is not defined for instrument % ', sModel, sInst;
	end if;

	return 'l0'||lower(sInst)||'_'||lower(sModel)||'_x'||to_hex(nL0Id)||'_t';
end;
$do$ language plpgsql;

grant execute on function l0table(int, text) to tlm_read;

-- Determine the name of a flight or flatsat L0 table ------------------------
--
-- For data after a particular date (aka satellite assembly), the model becames
-- locked to the platform ID.  Get the table name for that model.  Also tell me
-- How long this table is good for.

drop function if exists l0table(int, int);

create function l0table(nL0Id int, nModel int)
	returns text
as $do$
declare
	sInst text;
	sModel text;
	sTable text;
begin
	select instrument into sInst from packet_t where packet_t.l0id = nL0Id;
	if not found then 
		raise exception 'Packet ID 0x% not found in packet_t', to_hex(nL0Id);
	end if;

	select model into sModel from model_t where
		model_t.instrument = sInst and model_t.mid = nModel::smallint;
	if not found then
		raise exception 'Model ID % is not defined for instrument % ', sModel, sInst;
	end if;

	return 'l0'||lower(sInst)||'_'||lower(sModel)||'_x'||to_hex(nL0Id)||'_t';
end;
$do$ language plpgsql;

grant execute on function l0table(int, int) to tlm_read;

-- Get an L0 table name, only if it exists -----------------------------------
--
-- These are identical to l0table but returns null if table does not exist
--
drop function if exists getl0table(int, text);

create function getl0table(nL0Id int, sModel text)
	returns text
as $do$
declare
	sTable text;
	nCount int;
begin
	select into sTable l0table(nL0Id, sModel);
	select into nCount count(*) from information_schema.tables 
	   where table_schema = 'public' and table_name = sTable;

	if nCount != 1 then
		return null;
	else
		return sTable;
	end if;
end;	   
$do$ language plpgsql;

grant execute on function getl0table(int, text) to tlm_read;

-- Get an L0 table Name, creating it if does not exist -----------------------
--
-- This is a major security aspect of the database.  RW users can create
-- l0 tables, but only via this function.
--

drop function if exists makel0table(int, text);

create function makel0table(nL0Id int, sModel text) 
	returns text 
	security definer
as $do$
declare
	sTable text;
	sCheck text;
begin

	select l0table into sTable from l0table(nL0Id, sModel);
	if not found then
		raise exception 
			'Could not determine L0 table for Packet % and Model %s',
			nL0Id, sModel;
	end if;

	-- Now create the table if it doesn't exist
	select table_name into sCheck from information_schema.tables 
		where table_schema = 'public' and table_name = sTable limit 1;

	if not found then
		execute format(
'create table %I ('
'  tt2k bigint not null primary key,'
'  slew bigint not null default 0,'
'  segno smallint default null,'
'  mtime timestamp without time zone default( now() at time zone(''utc'')),'
'  crc int not null,'
'  source text check(char_length(source) < 48) not null,'
'  packet bytea not null'
')', sTable);

		-- Allow the read-write role to insert and update these data, but not
		-- delete them.
		execute format('grant insert,update on %I to tlm_write;', sTable);
		
	end if;

	return sTable;
end;
$do$ language plpgsql;

grant execute on function makel0table(int, text) to tlm_write;

drop function if exists makel0table(int, int);

create function makel0table(nL0Id int, nModel int)
	returns text
	security definer
as $do$
declare
	sInst text;
	sModel text;
	sTable text;
begin
	select instrument into sInst from packet_t where packet_t.l0id = nL0Id;
	if not found then 
		raise exception 'Packet ID 0x% not found in packet_t', to_hex(nL0Id);
	end if;

	select model into sModel from model_t where
		model_t.instrument = sInst and model_t.mid = nModel::smallint;
	if not found then
		raise exception 'Model ID % is not defined for instrument % ', sModel, sInst;
	end if;

	-- Redirect to the other version
	sTable = makel0table(nL0Id, sModel);

	return sTable;
end;
$do$ language plpgsql;

grant execute on function makel0table(int, int) to tlm_write;

-- Asychronous Notifications ---------------------------------------------- --

create or replace function trig_notify() returns trigger 
as $do$
begin
	execute format('notify %s;', TG_TABLE_NAME);
	-- the return value of AFTER triggers is ignored, just use null
	return null;  
end;
$do$ language plpgsql;


create or replace procedure notifyInsert(sTable text)
language plpgsql
as $do$
begin
	execute format(
		'create trigger notify_%s after insert on %I '
		'for each statement execute function trig_notify();', 
		sTable, sTable
	);
end;
$do$;


-- Time Handling ---------------------------------------------------------- --

create table time_seg_t (
	posix_0 int not null primary key,
	tt2k_0  bigint not null,
	utc_0 text not null
);

comment on table time_seg_t is 
'Piecewise linear tanslation of POSIX seconds to TT2000 nanoseconds with assumed
constant slope.  Does not work well for times before 1972-01-01 since the TT to
UTC mapping did not use discrete leap seconds before that time.';

grant select on time_seg_t to tlm_read;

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
		select * from time_seg_t where posix_0 != 0 order by posix_0 desc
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

	select into tt_first min(tt2k_0) from time_seg_t;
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
		select * from time_seg_t order by posix_0 desc
	loop
		if dUnix >= rec.posix_0 then
			tt2k = ((dUnix - rec.posix_0)*dBillion)::bigint + rec.tt2k_0;
			return tt2k;
		end if;
	end loop;

	select into tt_first min(tt2k_0) from time_seg_t;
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

-- Get a quick status report on bulk table storage ------------------------ --

create or replace function inventoryl0() returns table(
  tbl_name varchar(32), 
  tbl_length integer, 
  first_packet timestamp without time zone, 
  last_packet timestamp without time zone, 
  last_modified timestamp without time zone
) as $do$
declare
  rec record;
begin
	raise notice 'This is a slow function. It will take a few minutes. Progress will be reported.';
	for rec in (
      select t.table_name as the_table from information_schema.tables t
      where table_schema = 'public' and t.table_name like 'l0%' order by t.table_name
	) loop
      raise notice 'Checking %', rec.the_table;
      execute format(
'select '
'''%s'' as tbl_name, count(*), max(mtime), from_tt2k(min(tt2k)), from_tt2k(max(tt2k)) '
'from '
'%s', rec.the_table, rec.the_table)
      into
         tbl_name, tbl_length, first_packet, last_packet, last_modified;
		return next;
	end loop;
end;
$do$ language plpgsql;

create or replace function update_inventory() returns int as
$do$
declare
	npkts integer;
begin
	raise notice 'Replacing inventory_t content with current inventory';
	drop table if exists inventory_t;
	create table inventory_t as select * from inventoryl0();
	select sum(tbl_length) into npkts from inventory_t;
	return npkts;
end;
$do$ language plpgsql;


-- ------------------------------------------------------------------------ --
-- L0 Structural data follow                                                --
-- ------------------------------------------------------------------------ --

-- TT2000 Conversions ----------------------------------------------------- --

insert into time_seg_t (posix_0, tt2k_0, utc_0) values 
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

