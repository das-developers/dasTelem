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
-- Level1 Conversion: Packets -> Das Datasets                                --
-- ------------------------------------------------------------------------- --

-- Paramaters ("variables" in CDF) within a dataset 

-- Some terminology on repeats:
--
-- Occurs = number of sub-packets in a packet
--
-- PktItems = number of values always given together in a set.  This says
--         nothing about what each item means.  By default it's just = to
--         the number of components.  It can be grown larger if the 
--         coordinate axis is seperable (and it usually is).
--
-- ChanItems = number of values of a component that are found in repeated
--         addresses in a channel.
--
-- Address - The offset of the item.  Coordinates can be a function of
--         the address.  For example Time(offset), Energy(offset),
--         Angle(offset)
--
-- Components - Used to distinguish scalar and vector items.  Vectors
--         have rules that don't apply to other sets of items.  Tread
--         components as multiple data items in the same coordinates.
--
-- Packet Collapse - In the case that all componets in a packet follow
--         a simple time calculation, the (ref + offset) then the
--         dataset can become rank 2 with a simple sequence providing
--         the offset times.  In this case all parameters must be
--         reshaped to rank 2 to keep the index space of the dataset
--         consistent.  If the dataset is already rank 
--
-- To get the values for an item, some functions are needed
--
-- Here's some examples:
--
-- 0x2AF: 
--
--   time = pkt_tt2k + 1000ns * ((offset - 112) / 256)
--   
--   angle = -10deg + 10deg * ( (offset - 112)%256 - 4) / 12
--   energy = EnergyAry[ (pl_offstet/256) % 50 ]
--
--   items = 50*21 -> 1050
--
--  *But* All L0 packets have a fixed length and so the non variable
--  coordinates can be pre-computed.


-- Level one data constructs ----------------------------------------------- --

create table ds_t (
	seq int not null, -- Set by trigger below
	instrument varchar(5) not null references inst_t (instrument) on update cascade,
	dataset varchar(16) not null,
	l1id smallint not null check( l1id > 0),
	qlid smallint not null check( qlid > 0),
	-- All datasets in this database carry a coordinate of time, depending on the
	-- linked parameters, other coordinates may be added.
	
	--shape varchar(8)[] default '{"*"}',
	
	check (l1id <> qlid),
	
	primary key (instrument, dataset)
);

comment on table ds_t is 
'Datasets by instrument, this is what readers produce.  
A dataset may contain many variables, but all must be
coincident in coordinate space.  In CDF terms this would
mean they all have the same DEPEND_0, DEPEND_1, etc, 
(though unlike CDF our coordinate space is not forced to
conform 1 to 1 to physical spaces).  Each dataset can 
have many variables so long as all line up in coordinate
space.  Multiple hetrogeneous datasets can be sent
together on the wire in a single stream.  Streams are 
transactional and have no IDs.  Streams can be poured
into CDF files.'
;

create or replace function trig_dataset() returns trigger
as $do$
declare
	nMaxSeq int;
begin

	if NEW.seq is null then
		select max(seq) into nMaxSeq from ds_t where instrument = NEW.instrument;
		if (not found) or (nMaxSeq is null) then
			NEW.seq = 1;
		else
			NEW.seq = nMaxSeq + 1;
		end if;
	end if;

	return NEW;
end
$do$ language plpgsql;

create trigger trig_dataset before insert or update on ds_t
	for each row execute function trig_dataset();


create table ds_prop_t (
	instrument varchar(5) not null,
	dataset varchar(16) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key (instrument, dataset) references ds_t (instrument, dataset) 
		on delete no action on update cascade,

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(instrument,dataset,pname)
);

comment on table ds_prop_t is
'Properties to attached to the dataset on stream out.'
;

create table ds_dim_t (
	seq int not null,

	instrument varchar(5) not null,
	dataset varchar(16) not null,
	param varchar(32),            -- trigger makes not null  
	axis varchar(4),   -- If a coordinate, put perferred plot axis here

	pdim varchar(32),             -- trigger makes not null
	coord bool not null,          -- Set automatically by trigger
	
	defout bool not null default true,

	primary key (instrument, dataset, param)
);

comment on table ds_dim_t is
'Individual parameter dimensions for a dataset.  An
example is time.  A values may be associate with a 
center point in time, a width in time or a reference
and offset in time.  Each of these is a variable 
for the "time" parameter.
';

create or replace function trig_ds_dim() returns trigger
as $do$
declare
	nMaxSeq int;
begin
	if NEW.axis is not null then
		NEW.coord = true;
		NEW.seq = 0;
	else
		NEW.coord = false;

		select max(seq) into nMaxSeq from ds_dim_t where not coord and
			instrument = NEW.instrument and dataset = NEW.dataset;
		if (not found) or (nMaxSeq is null) then
			NEW.seq = 1;
		else
			NEW.seq = nMaxSeq + 1;
		end if;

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

create trigger trig_param before insert or update on ds_dim_t
	for each row execute function trig_ds_dim();


create table ds_dim_prop_t (
	instrument varchar(5) not null,
	dataset varchar(16) not null,
	param varchar(32) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key (instrument, dataset, param) references ds_dim_t (instrument, dataset, param) 
		on delete no action on update cascade,

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(instrument,dataset,param,pname)
);

comment on table ds_dim_prop_t is
'Properties to attached to a parameter on stream out.';


create table ds_var_t (
	instrument varchar(5) not null,
	dataset varchar(16) not null,
	param varchar(32) not null,
	use varchar(16) not null default 'center' check(use in ('reference','center','offset','width')),
	comps smallint not null default 1 check(comps > 0),
	cnames varchar(32)[],
	
	datasrc varchar(16) not null check (datasrc in ('seq','vals','col','pkt')),
	semantic varchar(8) not null
		check (semantic in ('blob','bool','integer','real','string','datetime')),

	-- For sequence and val types, with no reference to a packet at all
	-- the data are just contained here
	vardata text[],  -- can be use same as seqdata in ds_var_chan_t

	units varchar(32) not null default '',
	-- Define the shape of a variable per packet.  Thus if only one 
	-- value is emitted per packet the shape is: [1]
	-- If the shape within the packet is defined by something else
	-- (say the channel) then use -1  for example
	--
	--   array[1, -1]      <-- in var
	--   8, array[0, 1800] <-- in channel
	--
	shape int[] not null default array[1],
	
	-- If more then one component, have a component label
	check( (comps = 1) or (cnames is not null)),

	foreign key (instrument, dataset, param) references ds_dim_t (instrument, dataset, param)
		on delete no action on update cascade,

	unique (instrument, dataset, param, use)
);

comment on table ds_var_t is 
'A var(able) contains a single set of values, typically
transmitted in data packets.  It represents one aspect
of a parameter, be it the center point, the width, a
bin-min, a bin-max or an offest.  The purpose of the
variable is indicated in the "use" column, the extents
of its indexes are indicated in the "shape" column.';

comment on column ds_var_t.comps is 
'Number of components at each full index of the variable.
A value of 1 indicates a scalar, > 1 indicates a vector.
';

comment on column ds_var_t.cnames is
'Even before vector components are associated with a
coordinate systems at the QL level, they need a name so
that we can refer to them in error messages if nothing 
else.';

comment on column ds_var_t.datasrc is
'Where does the data for this variable come from. It
can be one of: (seq)uence, (val)ues, a database (col)umn
or embedded in the binar packet (pkt).';

comment on column ds_var_t.shape is
'The index space for the variable.  Note that all variables
in a dataset must have a compatable shape.  There are two
special values, 0 = no extent in this index, -1 = variable
extent in this index.';


-- TODO: Add this, make var names changes noted in: das3_cdf:DasVar_cdfType
create table ds_var_prop_t (
	instrument varchar(5) not null,
	dataset varchar(16) not null,
	param varchar(32) not null,
	use varchar(16) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key (instrument, dataset, param, use) references ds_var_t (instrument, dataset, param, use) 
		on delete no action on update cascade,

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(instrument,dataset,param,use,pname)
);

comment on table ds_var_prop_t is
'Properties attached to a particular variable 
in a dataset physical dimension';


-- Temporary, drop old v0.4 function name
drop procedure if exists coord_time(varchar(5), varchar(16), varchar(32));

create or replace procedure ds_time_single(
	sInst varchar(5), sDs varchar(16), sAxis varchar(32), sCol varchar(16)
) as $do$
begin
	
	if sAxis not in ('x','y','z','r','ρ','θ','φ') then
		raise exception 'Expected a coordinate parameter name, not %.', sAxis;
	end if;

	insert into ds_dim_t (instrument, dataset, param, pdim, axis) values
		(sInst, sDs, 'time', 'time', sAxis);

	insert into ds_dim_prop_t (instrument, dataset, param, pname, pval) values
		(sInst, sDs, 'time', 'label', 'UTC')
	;

	insert into ds_var_t 
		(instrument, dataset, param, datasrc, semantic, units, shape, vardata) 
	values
		(sInst, sDs, 'time', 'col', 'datetime', 'TT2000', array[1], array[sCol]);
end
$do$ language plpgsql;

comment on procedure ds_time_single is
'A couple simple inserts for a common situation. Adds a
time coordinate dimension with a rank 1 center variable
that is provided via the tt2k column in the packet bulk
storage table.';

-- get old chan_time from v0.4
-- Temporary, drop old v0.4 function name
drop procedure if exists chan_time(
	bit(12), varchar(5), varchar(16), varchar(32), int, varchar(16), int, varchar(6)
);

drop procedure if exists ds_time_split(
	varchar(5), varchar(16), varchar(32), varchar(16), text, int
);

create procedure ds_time_split(
	sInst varchar(5), sDs varchar(16), sAxis varchar(32), sCol varchar(16),
	sSeqInc text, nShape1 int
) as $do$
declare
	sDim   varchar(32);
	sUse   text;
	sRefUnit text;
	sIncUnit text;
	nPktId int;
begin
	if sAxis not in ('x','y','z','r','ρ','θ','φ') then
		raise exception 'Expected a coordinate parameter name, not %.', sAxis;
	end if;

	insert into ds_dim_t (instrument, dataset, param, pdim, axis) 
	values (sInst, sDs, 'time', 'time', sAxis)
	on conflict (instrument, dataset, param) do nothing;

	insert into ds_dim_prop_t (instrument, dataset, param, pname, pval) 
	values (sInst, sDs, 'time', 'label', 'UTC')
	on conflict (instrument, dataset, param, pname) do nothing;

	select use into sUse from ds_var_t where 
		instrument = sInst and dataset = sDs and param = 'time' and use = 'center';

	if sUse is not null then
		raise exception 'Cannot create reference and offset for %:time, center variable is already present', sDs;
	end if;

	if sCol = 'tt2k' then 
		sRefUnit = 'TT2000';
		sIncUnit = 'ns';
	else 
		sRefUnit = 'ET2000';
		sIncUnit = 's';
	end if;

	-- Insert the reference
	insert into ds_var_t 
		(instrument, dataset, param, use, datasrc, semantic, units, shape, vardata)
	values
		(sInst, sDs, 'time', 'reference', 'col', 'datetime', sRefUnit, array[1, 0], array[sCol])
	;

	-- Now handle the offset, can be from a packet or from a sequence, if null, it's from a pkt
	if nShape1 is null then
		insert into ds_var_t 
			(instrument, dataset, param, use, datasrc, semantic, units, shape, vardata)
		values
			(sInst, sDs, 'time', 'offset',    'pkt', 'integer',  sIncUnit, array[0,-1], null)
		;
		raise notice 'A `time` dimension with `ref` and `offset` variables created, add an offset source in `ds_var_chan_t`';
	else
		if sSeqInc is null then
			raise exception 'A fixed length number of items per packet was specified %, but the time sequence interval is null', nShape1;
		end if;

		-- We have the values without consulting the packet itself
		insert into ds_var_t
			(instrument, dataset, param, use, datasrc, semantic, units, shape, vardata)
		values
			(sInst, sDs, 'time', 'offset', 'seq', 'integer', sIncUnit, array[0,nShape1], array['0', sSeqInc]);
	end if;


	-- The only part that must be unique is the channel insert.
--	nPktId = xPktId::int;
--	insert into ds_var_chan_t (
--		l0id, instrument, dataset, param, items, isseq, seqref, seqdata, bytes, enc
--	) values (
--		nPktId, sInst, sDs, 'time', nItems, true, null, array['0', sIncrement], 8, 'LEint'
--	);

end
$do$ language plpgsql;

comment on procedure ds_time_split is 
'Creates a dataset dimension and a reference and offset 
variable.  The reference is to the packet time in the 
database.  The offset is a sequence.  If the sequence
information is not provided here then it must be 
provided by a packet channel defined else where.';


create or replace procedure ds_data_single(
	sInst varchar(5), sDs varchar(16), sParam varchar(32), sPhysDim varchar(32),  
	sSemantic varchar(16), bDefOut bool
) 
as $do$
begin

	-- Check that they aren't trying to make coordinates
	if sParam in ('x','y','z','r','ρ','θ','φ','a') then
		raise exception 'Using coordinate axis name, "%s" for a data parameter group', sParam;
	end if;

	insert into ds_dim_t (instrument, dataset, pdim, param, defout)
		values (sInst, sDs, sPhysDim, sParam, bDefOut);

	insert into ds_var_t (
		instrument, dataset, param, use, comps, datasrc, semantic, shape
	) values (
		sInst, sDs, sParam, 'center', 1, 'pkt', sSemantic, array[1]
	);
end
$do$ language plpgsql;

comment on procedure ds_data_single is 
'Create a rank 1 scalar data dimension with a single scalar
variable whose values are pulled from L0 packets with no 
defined units.';


create or replace procedure ds_data_multi(
	sInst varchar(5), sDs varchar(16), sParam varchar(32), sPhysDim varchar(32),  
	sSemantic varchar(16), bDefOut bool, nShape1 int
) 
as $do$
begin

	-- Check that they aren't trying to make coordinates
	if sParam in ('x','y','z','r','ρ','θ','φ') then
		raise exception 'param_simple can not be used to create coordinate dimenions';
	end if;

	insert into ds_dim_t (instrument, dataset, pdim, param, defout)
		values (sInst, sDs, sPhysDim, sParam, bDefOut);

	-- If they give us an explicit length, use it otherwise assume that the
	-- source of the data defines the number of items per packet
	if nShape1 is null then
		nShape1 = -1;
	end if;

	insert into ds_var_t (
		instrument, dataset, param, use, comps, datasrc, semantic, shape
	) values (
		sInst, sDs, sParam, 'center', 1, 'pkt', sSemantic, array[1,nShape1]
	);
end
$do$ language plpgsql;

comment on procedure ds_data_multi is 
'Create a rank 1 or 2 scalar data parameter with a label and info
properties along with a single center variable that whose values
are taken from data packets which has no defined units.';

-- The Crossover, how to get L0 values into L1 structures ------------------ --
--
-- In application code a channel is merely an object which provides these 
-- methods:
--
--   0. hasNulls - Does this channel ever produce a null?
--   1. items() - The number of items available from the current packet
--   2. nextIsNull() - Does this channel produce null values?
--   3. next() - Get the next item
--
-- Support for array folding...
--   
--   4. isSeq() - True if the data are from a sequence not individual values 
--                out of the L0 data.
--   5. ref() - Get the reference value for the sequence
--   6. pop() - Get the increment for the sequence.
--
--  Interaction with subpackets is much like an outer join in SQL
--  each location of a subpacket is assumed to have the desired 
--  parameter.  If it turns out it doesn't then a null is emitted.
--
--  So basically this means unfolding all possible vars in a dataset for
--  for each packet.  To cut-down on the number of Null packets, if
--  a stream packet row contains all null data (not coordinate) values
--  the the stream packet is dropped internally and not sent to the client.

create table pkt_subcom_t (
	l0id smallint not null,
	subcom varchar(32) not null,
	idstart int check (idstart >= 0),
	idbits smallint not null check (idbits > 0),
	numids int not null default 1,  -- Number of times field occurs
	idpad int not null default 0,    -- pad between fields
	idenc varchar(6) not null default 'ubyte',
	
	foreign key (l0id) references pkt_type_t (l0id) on delete no action
		on update cascade,

	unique(l0id, subcom)
);

comment on table pkt_subcom_t is
'Some L0 packets have variable sub regions.  The 
meaning of the sub-region is identified via a 
numeric ID, typically read as a big-endian unsigned
integer.';

comment on column pkt_subcom_t.l0id is 
'The packet id (APID in CCSDS terms) of the L0 packet containing
this subpkt.';

comment on column pkt_subcom_t.subcom is 
'A name for this subcom field within the overall packet';

comment on column pkt_subcom_t.idstart is
'The bit offset where this subcom ID starts';

comment on column pkt_subcom_t.idbits is
'The size of the subcom ID field';

comment on column pkt_subcom_t.numids is
'The number of instances of this subcom field in the
packet. Should be 1 or the same as ds_var_chan_t.items';

comment on column pkt_subcom_t.idpad is
'Skip this many bits between each subcom ID read';


create table ds_var_chan_t (
	-- Data destination
	instrument varchar(5) not null,
	dataset varchar(16) not null,
	param varchar(32) not null,
	use varchar(16) not null default 'center',

	-- Data Source
	l0id smallint not null,
	subcom varchar(32),
	subid int[],         -- If this is non-empty, hasNulls is true

	-- Items equals maximum possible of all were non-null
	items int not null default 1 check (items > 0),

	-- Output size and raw type (whole bytes)
	bytes smallint not null,
	enc varchar(6) not null check (enc in (
		'none', 'byte','ubyte','utf8','BEint','BEuint','BEreal','LEint','LEuint','LEreal'
	)),

	isseq bool default false,

	-- Extrating values
	start int[],
	bits smallint,
	pad int[], 
	padevery int[], -- How often to apply the pad 1 = after every
	                -- value, 2 = after every 2 and so on.

   -- Providing a sequence
   seqref text, -- Special values:
                --    'extract' - use start & bits to get beg value
                --    'pkttime' - use CCSDS packet time for beg value
   seqdata text[], -- must be begin and interval offest is interval units of type
	
	unique(l0id,instrument,dataset,param,use),

	foreign key (l0id) references pkt_type_t (l0id) on delete no action
		on update cascade,

	foreign key (instrument, dataset, param, use) references 
		ds_var_t (instrument, dataset, param, use) on delete no action 
		on update cascade,

	-- Check constraint to make sure number of reassembled subcom items fits
	-- into the number of output bytes.
	check ((subid is null) or (cardinality(subid)*bits <= bytes*8))
);

comment on table ds_var_chan_t is
'Each logical data param may be found in more than one 
L0 packet ID.  In addition, the number of values for a 
param varies from packet ID to packet ID. This table provides
rules for extracting a given logical param from a
given L0 packet ID. It assumes that each non-segmented CCSDS
packet corresponds to 1-N output packets, thus one 
dataset packets is *not* spread across multiple CCSDS
packets.';

comment on column ds_var_chan_t.items is
'The number of values for each component found in this
channel.  Often this is greater then the per/packet
size of the corresponding variable.  Thus each read
of a channel can generate multiple output packets.
Unless time is separable and the client chooses to
do rank promotion to the size of the underlying 
channel.';

comment on column ds_var_chan_t.start is
'The first bit on which the data start within 
the overall input packet, or the sub-packet region.
';

comment on column ds_var_chan_t.bits is
'The number of bits to read to extract a value';

comment on column ds_var_chan_t.pad is 
'The number of bit to skip before extracting the
next value.';

comment on column ds_var_chan_t.bytes is
'Each channel presents byte-aligned data on its
output.  This is the number of bytes for each full
item.  Not that items which are split across 
multiple sub-comm IDs take more bytes then the 
number of bits in a single read';

comment on column ds_var_chan_t.enc is
'Each channel presents byte-aligned data on its
output.  This is the encoding for each item.';

comment on column ds_var_chan_t.l0id is
'The packet id in which the channel is defined';

comment on column ds_var_chan_t.subcom is
'An option sub-packet region with the CCSDS packet in
which the channel is defined.  Used for sub-commutated
values.';

comment on column ds_var_chan_t.subid is
'The sub-packet ID set from which the value should be
drawn.  If the length is more then one, then treat as
segmented data across multiple sub-packet regions.  
Note that this requires that pkt_subcom_t.numids > 1 as
sub-regions will not be re-combined across outer 
CCSDS packets.';

comment on column ds_var_chan_t.seqref is
'For sequence channels, this is the reference value
source for the sequence.  To generate the sequence
ref + min + interval*i are added together.  If 
seqref is null, it is taken to be 0. There are two
special values "extract" and "pkttime". "extract" 
- find the begin value using the start & bits 
fields. "pkttime" - the start values is the overall 
packet time.';

comment on column ds_var_chan_t.seqdata is
'For sequence channels, this is a pair of values giving
the constant difference from the reference value and
the slope to multiply by the number of values emitted.';


-- Check packet id, instrument consistency for extraction table
create or replace function trig_chan() returns trigger
as $do$
declare
	sInstPktId varchar(5);
	nCommPktId smallint;
	nNumIds int;
	nNewSubIds int;
	nBits smallint;
	nNewComp smallint;
	nComp smallint;
begin
	-- Should be handled automatically by foreign key triggers, but we may run
	-- before other consistency checks
	select instrument into sInstPktId from pkt_type_t where pkt_type_t.l0id = NEW.l0id;
	if not found then
		raise exception 'l0id % not present in pkt_type_t', NEW.l0id;
	end if;

	-- And now... the check that matters
	if sInstPktId <> NEW.instrument then
		raise exception 'Cannot associate L0 Pkt % with param %, the instrument names do not match',
			NEW.pktid, NEW.param;
	end if;

	-- Check that our start array has the same number of componets as
	-- the parameter.
	select comps into nComp from ds_var_t where
		instrument = NEW.instrument and dataset = NEW.dataset and
		param = NEW.param and use = NEW.use;
	if not found then
		raise exception 'Corresponding variable %:% not found for this channel in packet x%', 
			NEW.param, NEW.use, to_hex(NEW.l0id::int);
	end if;

	nNewComp = array_length(NEW.start, 1);
	if nComp <> nNewComp then
		raise exception 
		'For channel in L0 Pkt % (%) start position array outer size is not equal to %',
		NEW.l0id, NEW.param, nComp;
	end if;

	-- Also check the pad and padevery array's if they are not null
	if NEW.pad is not null then
		nNewComp = array_length(NEW.pad, 1);
		if nComp <> nNewComp then
			raise exception 
			'For channel in L0 Pkt % (%:%) byte pad array outer size is not equal to %',
			NEW.l0id, NEW.param, NEW.use, nComp;
		end if;
	end if;

	if NEW.padevery is not null then
		nNewComp = array_length(NEW.padevery, 1);
		if nComp <> nNewComp then
			raise exception 
			'For channel in L0 Pkt % (%:%) byte padevery array outer size is not equal to %',
			NEW.l0id, NEW.param, NEW.use, nComp;
		end if;
	end if;

	-- Check sub-commutation values if appropriate
	if NEW.subcom is not null then
		select numids into nNumIds from pkt_subcom_t where 
			pkt_subcom_t.l0id = NEW.l0id and pkt_subcom_t.subcom = NEW.subcom;
		if not found then
			raise exception 'Subpacket region % does not exist for L0 Pkt %', NEW.subcom, NEW.l0id;
		end if;

		if NEW.subid is null then
			raise exception 'A subpacket ID must be supplied within a subpacket region';
		end if;

		-- If more then one ds_var_chan_t.subid is provided, make sure that the referenced
		-- pkt_subcom_t field has numids >= the number of subid's
		nNewSubIds = array_length(NEW.subid, 1);
		if (nNumIds is null) or (nNewSubIds > nNumIds) then
			raise exception 'L0 Pkt %, subcom field % occurs less then % but channel joins subcom fields',
			NEW.l0id, NEW.subcom, nNewSubIds;
		end if;
	end if;

	return NEW;
end
$do$ language plpgsql;

create trigger trig_chan before insert or update on ds_var_chan_t
	for each row execute function trig_chan();
