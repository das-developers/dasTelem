-- Copyright (C) 2024-2026 Chris Piker <chris-piker@uiowa.edu>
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

-- For Usage see notes in the adjacent "common.sql" file.

-- ------------------------------------------------------------------------- --
-- Telemetry Headers                                                         --
-- ------------------------------------------------------------------------- --

-- Minimum data extraction needed to sort packets by model and packet type

create table pkt_base_t(
	convention varchar(16) not null,
	base varchar(16) check(base in ('ccsds')), -- only understands one base convention for now
	info text not null,
	primary key (convention)
);

comment on table pkt_base_t is 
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

create table pkt_hdr_t(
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

	foreign key (convention) references pkt_base_t(convention),
	primary key (convention, field)
);

comment on table pkt_hdr_t is 
'Extra header fields critical to Level 0 handling not defined by
the packte base selection';

comment on column pkt_hdr_t.field is 
'The name of the field defined by this row, unlike most names,
these have special meanings and are thus CAPITOLs.  Currently
understood ones are ASSEMBLY, CRC, SCLK_*, and SYNC';


-- Specific packet types --------------------------------------------------- --

create table pkt_type_t(
	-- Instead of using fields from the pkt_hdr_t to define the packet ID etc, use
	-- one of the compiled in defaults.
	convention varchar(16) not null references pkt_base_t(convention) on update cascade,

	l0id smallint not null primary key,

	-- NOTE: This column should be removed if we want to preserve the idea of 
	-- multiple different instruments producing the same kind of packet!
	instrument varchar(16) not null references inst_t (instrument) on update cascade,
	
	-- TODO: Remove this column
	label text,  -- Title for this data (should be in a property)

	max_bytes int not null, -- Size of the buffer to allocate for dealing with 1 of these packets

	segments smallint default 1,    -- max number of segments needed to make a set, 
	                               -- 0 = variable. 1 = not segmented
	                               -- It is assumed that pkt_hdr_t an field_t handle the
	                               -- segmentation convention
	compressed bool default false,
	dcmp_iface  varchar(32),-- A short exact string denoting the interface standard
	dcmp_plugin text,       -- The plugin decompressor lib for this packet 
	dcmp_extra  text[][3]   -- optional keyword-type-value triplets containing extra
	                        -- information depending on the value in dcmp_iface
);

comment on table pkt_type_t is 
'Lists the defined packets for the mission, with details
on low-level binary processing prior to conversion to 
level 1 values.';

comment on column pkt_type_t.l0id is 
'The Level-0 packet ID for this packet type';

comment on column pkt_type_t.instrument is
'The instrument within an assembly that produces these packets';

comment on column pkt_type_t.max_bytes is
'Size of internal buffer to allocate for processing these packets
exact packet size is determined from reading the size bytes';

comment on column pkt_type_t.segments is 
'Number of segments needed to make a set, 0 = variable';

comment on column pkt_type_t.compressed is 
'If true, this packet type must be run through a decompression stage before its
channels are parsable by rules in table chan_t.';

comment on column pkt_type_t.dcmp_plugin is 
'The filesystem path to a plugin that handles decompression for this packet type.';

comment on column pkt_type_t.dcmp_iface is 
'The inteface standard used by the plugin, right now only "dastelem-v0.1"
is supported.  This standard is defined in docs/plugins.md';

comment on column pkt_type_t.dcmp_extra is
'Extra keyword value pairs.  The meaning of these depends on the value in
dcmp_iface';

-- Saving metadata about packet types -------------------------------------- --

create table pkt_type_prop_t (
	l0id smallint not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key(l0id) references pkt_type_t(l0id),
	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(l0id, pname)
);

comment on table pkt_type_prop_t is  
'Properties associated with a type of packet.
Not routinely used, but handy for internal 
metadata such as generation rates by mode';

-- ------------------------------------------------------------------------- --
-- Bulk Data Storage                                                         --
-- ------------------------------------------------------------------------- --

-- TODO: Handle other time-base conventions, such as JPL's ephemeris time

-- Here is an example L0 instrument data table. These are created, typically
-- by the tlm_logger using the "security definer" function makel0table().
--
-- create table l0msc_sim_x242_t (
--   tt2k bigint not null primary key,
--   slew bigint not null default 0,
--   segno smallint,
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
	select instrument into sInst from pkt_type_t where pkt_type_t.l0id = nL0Id;
	if not found then 
		raise exception 'Packet ID 0x% not found in pkt_type_t', to_hex(nL0Id);
	end if;

	select mid into nModel from inst_model_t where 
		inst_model_t.instrument = sInst and inst_model_t.model = lower(sModel);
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
	select instrument into sInst from pkt_type_t where pkt_type_t.l0id = nL0Id;
	if not found then 
		raise exception 'Packet ID 0x% not found in pkt_type_t', to_hex(nL0Id);
	end if;

	select model into sModel from inst_model_t where
		inst_model_t.instrument = sInst and inst_model_t.mid = nModel::smallint;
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


-- Bump mtime on L0 row updates ----------------------------------------------
--
-- A function to be attached as a "BEFORE UPDATE" trigger on the bulk packet
-- storage tables.  It bumps the mtime column to current UTC when a row is 
-- modified.
-- 
-- mtime really is supposed to be a record of when things changed, so don't 
-- do the following unless you *really* have to for some extreme reason:
-- 
--     alter table l0xxx_t disable trigger mtime_l0xxx_t;
--     update l0xxx_t set ... where ...;
--     alter table l0xxx_t enable  trigger mtime_l0xxx_t;

create or replace function trig_l0_mtime() returns trigger
as $do$
begin
	new.mtime := now() at time zone 'utc';
	return new;
end;
$do$ language plpgsql;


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
'  segno smallint,'
'  mtime timestamp without time zone default( now() at time zone(''utc'')),'
'  crc int not null,'
'  source text check(char_length(source) < 48) not null,'
'  packet bytea not null'
')', sTable);

		-- Allow the read-write role to insert and update these data, but not
		-- delete them.
		execute format('grant insert,update on %I to tlm_write;', sTable);

		-- Bump mtime on update, typically needed for SCLK-SCET correlation 
		-- corrections.
		execute format( 
			'create trigger mtime_%s before update on %I '
			'for each row execute function trig_l0_mtime();',
			sTable, sTable
		);

		-- make all new telemetery tables "live tables" by default
		call notifyInsert('public', sTable);
		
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
	select instrument into sInst from pkt_type_t where pkt_type_t.l0id = nL0Id;
	if not found then 
		raise exception 'Packet ID 0x% not found in pkt_type_t', to_hex(nL0Id);
	end if;

	select model into sModel from inst_model_t where
		inst_model_t.instrument = sInst and inst_model_t.mid = nModel::smallint;
	if not found then
		raise exception 'Model ID % is not defined for instrument % ', sModel, sInst;
	end if;

	-- Redirect to the other version
	sTable = makel0table(nL0Id, sModel);

	return sTable;
end;
$do$ language plpgsql;

grant execute on function makel0table(int, int) to tlm_write;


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

