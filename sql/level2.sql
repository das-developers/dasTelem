-- Copyright (C) 2025-2026 Chris Piker <chris-piker@uiowa.edu>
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

-- level2.sql
--
-- Metadata for datasets (typically external) that are already calibrated. 
-- This was drafted in support of the SolarWind data needed by the Cusp tool,
-- events list and similar items.
--
-- History:
--   2025-06-08 to 2025-06-11 cwp - Initial
--   2025-08-31 cwp - Rename as table datasets
--   2026-08-09 cwp,co4.8 - Add separator support for array properties

-- Table Datasets. These store actual calibrated values as standard SQL 
-- table data.  This is useful for Ancillary items such as Solar Wind 
-- conditions, ground contact schedules, etc.

create table tset_t(
	collection varchar(32) not null primary key,
	dbschema varchar(32) not null check( dbschema not in ('public','pg_catalog','information_schema')),
	_comment text  -- useful to the db admin, non-streamed data
);

comment on table tset_t is 
'A table-set is similar to an instrument in 
that it provides a grouping of similar datasets.
Each dataset in the table set corresponds to
one type of table. Just as there can be multiple
models of an instrument, there can be multiple 
instances of a table-set.';

comment on column tset_t.collection is 
'A case sentive name for a collection for 
example SolarWind';

comment on column tset_t.dbschema is
'The database schema in which to find the
collection of tables.  There can be 
extra tables in the schema than are not 
part of the advertised table-set';

create table tset_prop_t (
	collection varchar(16) not null references tset_t (collection) on update cascade,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key (collection) references tset_t (collection) 
		on delete no action on update cascade,

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(collection, pname)
);

-- a table set instance, similar to a "model" in the packet data system
create table tset_inst_t (
	collection varchar(16) not null references tset_t(collection),
	instance varchar(16) not null,
	_comment text,  --useful to the db admin, not streamed

	unique (collection, instance)
);

comment on table tset_inst_t is 
'There can be multiple copies of all tables
in a table set.  Each complete copy is
called an "instance".';

create table tset_inst_prop_t (

	collection varchar(16) not null,
	instance varchar(16) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key (collection) references tset_t (collection) 
		on delete no action on update cascade,

	foreign key (collection, instance) references tset_inst_t (collection, instance)
		on update cascade,

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),
	
	unique(collection, instance, pname)
);

comment on table tset_inst_prop_t is 
'Properties associated with each instance of a 
table-set. Not that useful if a table-set has only
once instance.';


-- table datasets as opposed to packet datasets (datasets from packets)
create table tset_ds_t (
	-- The collection for the dataset, replaces the intrument
	collection varchar(32) not null references tset_t (collection) on update cascade,

	-- The name for the dataset, goes into streams
	dataset varchar(32) not null,

	_comment text, -- not streamed, used by DB admin

	primary key (collection, dataset)
);

comment on table tset_ds_t is 
'Each table in the table-set represents a
streamable dataset. In version 0.7 of dastelem
each row of a table corresponds to one output
packet in das streams';

-- Connecting datasets to actual tables

create table tset_ds_inst_t (
	collection varchar(16) not null,
	dataset varchar(32) not null,
	instance varchar(16) not null,

	-- The name of the table from which to draw this dataset, may not contain
	-- a . because the schema is specificed for the whole table-set!  Only
	-- allow 0-9, a-z (lower) and the underscore, similar to variable names.
	datable varchar(32) not null check ((char_length(datable) > 0) and (datable ~ '^[a-z_][0-9a-z_]+$')),

	-- The packet ID to give to streams of this dataset table instance
	l2id smallint not null check ( l2id > 0),

	foreign key (collection, dataset) references tset_ds_t (collection, dataset),
	foreign key (collection, instance) references tset_inst_t (collection,instance),
	primary key (collection, dataset, instance)
);

comment on table tset_ds_inst_t is
'For the packet data system table names are
created automatically.  For the table data
system table names have few rules. Thus a
link between instance tables and datasets
is needed.
';

-- Properties describing datasets
create table tset_ds_prop_t (
	collection varchar(32) not null,
	dataset varchar(32) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key (collection, dataset) references tset_ds_t (collection, dataset) 
		on delete no action on update cascade,

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(collection,dataset,pname)
);

create table tset_ds_dim_t (
	seq int not null,

	collection varchar(32) not null,
	dataset varchar(32) not null,
	param varchar(32),            -- trigger makes not null  
	axis varchar(4),   -- If a coordinate, put perferred plot axis here

	pdim varchar(32),             -- trigger makes not null
	coord bool not null,          -- Set automatically by trigger
	
	defout bool not null default true,

	primary key (collection, dataset, param)
);

create or replace function trig_tset_ds_dim() returns trigger
as $do$
declare
	nMaxSeq int;
begin
	if NEW.axis is not null then NEW.coord = true; else NEW.coord = false; end if;

	-- Assign a per-dataset sequence only when the caller left it blank (NULL) or
	-- asked for auto (< 0); Coords and data share one 0,1,2,... ordering 
	-- (insertion order). Used to select default version of any particular
	-- axis (lowest wins) and for display ordering.
	if NEW.seq is null or NEW.seq < 0 then
		select max(seq) into nMaxSeq from tset_ds_dim_t
			where collection = NEW.collection and dataset = NEW.dataset;
		NEW.seq = coalesce(nMaxSeq + 1, 0);
	end if;
	
	if (NEW.param is null) and (NEW.pdim is not null) then
		NEW.param = NEW.pdim;
	elsif (NEW.pdim is null) and (NEW.param is not null) then
		NEW.pdim = NEW.param;
	elsif (NEW.pdim is null) and (NEW.param is null) then
		raise exception 'At least one of pdim or param must not be null';
	end if;
	
	return NEW;
end
$do$ language plpgsql;

create trigger trig_tset_param before insert or update on tset_ds_dim_t
	for each row execute function trig_tset_ds_dim();


-- Define dimensions (parameter groups)
create table tset_ds_dim_prop_t (
	collection varchar(32) not null,
	
	dataset varchar(32) not null,
	param varchar(32) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key (collection, dataset, param) references tset_ds_dim_t (collection, dataset, param) 
		on delete no action on update cascade,

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(collection, dataset, param, pname)
);

-- ------------------------------------------------------------------------- --

-- This is a big table because:
--
-- * Unlike the equavalent in level1, there is no need for extra
--   so field in var_chan_t are here.
--
-- * Unlike the equalant in quicklook there is no need for an
--   extra calibration table (cal_var_t) so those fields are
--   here as well.

create table tset_ds_var_t (
	collection varchar(32) not null,
	dataset varchar(32) not null,
	param varchar(32) not null,
	use varchar(16) not null default 'center',
	comps smallint not null default 1 check(comps > 0),
	cnames varchar(32)[],
	datasrc varchar(16) not null check (datasrc in ('seq','vals','col')),
	semantic varchar(8) not null
		check (semantic in ('blob','bool','integer','real','string','datetime')),

	-- For sequence and val types, with no reference to a packet at all
	-- the data are just contained here.  For 'col' types the column must
	-- exist in the containing dataset's table field.
	vardata text[],  -- can be use same as seqdata in ds_var_chan_t

	units varchar(32) not null default '',
	-- per-packet footprint of this var (not the whole-dataset extent).  Maps to
	-- the das3 attribute index= :
	--
	--   wire   slot 0    inner slot k
	--    *      1         -1  (ragged; -1 == das2C DASIDX_RAGGED, array.h)
	--    -      0          0  (degenerate)
	--    N      --         N  (fixed)
	--
	-- e.g. EPD flux {1,50,21} == "*;50;21"; energy seq {0,50,0} == "-;50;-".
	-- Slot 0 is a flag tracking datasrc: col -> 1 (in packet), seq/vals -> 0
	-- (header constant).  Only slot 0 differs from das2C's in-memory view (which
	-- would write -1 there); a streaming producer never assembles the cube.
	--
	-- Keep 'shape' (don't infer from PG array dims): degenerate axes have no
	-- column to measure, and ragged axes can't live in a rectangular PG array at
	-- all.  So bulk 'col' data is flat 1-D, row-major, innermost das axis last.
	shape int[] not null default array[1],
	
	-- If more then one component, have a component label
	check( (comps = 1) or (cnames is not null)),

	-- You can leave this null if desired,  The presence of compsys makes this a vector
	-- even if there is only one component.
	frame varchar(32) default null references cal_frame_t (frame),

	-- If following is not null, a theoretical isVector() function should return true
	compsys   varchar(32) default null references cal_compsys_t (compsys),
	dirs  int[],

	foreign key (collection, dataset, param, use) references 
		tset_ds_var_t (collection, dataset, param, use) on delete no action 
		on update cascade,

	unique(collection, dataset, param, use),

	check (array_length(dirs, 1) < 4)
);

create table tset_ds_var_prop_t (
	collection varchar(32) not null,
	dataset varchar(16) not null,
	param varchar(32) not null,
	use varchar(16) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key (collection, dataset, param, use) references tset_ds_var_t (collection, dataset, param, use) 
		on delete no action on update cascade,

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(collection,dataset,param,use,pname)
);
