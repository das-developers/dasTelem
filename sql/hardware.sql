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
-- Instruments                                                               --
-- ------------------------------------------------------------------------- --

create table inst_t(
	instrument varchar(16) not null primary key,
	_comment text
);

create table inst_prop_t (
	instrument varchar(16) not null references inst_t (instrument) on update cascade,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key (instrument) references inst_t (instrument) 
		on delete no action on update cascade,

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(instrument, pname)
);

comment on table inst_prop_t is 
'Properties to attach to any stream for
an instrument.';

create table inst_model_t ( 
	instrument varchar(16) not null,
	model      varchar(3) not null,
	mid        smallint not null check (mid > -1 and mid <= 63),
	_comment   text not null,
	
	foreign key(instrument) references inst_t(instrument),
	primary key (instrument, model)
);

comment on table inst_model_t is
'Relates embeddable instrument serial 
numbers to human readable mnemonics.';

comment on column inst_model_t._comment is 
'Internal notes, will not be used by data 
exporting utilities';

create table inst_model_prop_t (
	instrument varchar(16) not null,
	model      varchar(3) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	psep char(1),
	punits text not null default '',

	foreign key(instrument, model) references inst_model_t(instrument, model),
	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(instrument, model, pname)
);

comment on table inst_model_prop_t is 
'Properties to attach to all streams for an 
instrument model';

-- ------------------------------------------------------------------------- --
-- Assemblies of Instruments                                                 --
-- ------------------------------------------------------------------------- --

-- Often you want to know what sets of instruments were connected at the
-- same time.  That is the purpose of the assembly table.  It relates 
-- groups of instruments and a CDPU to a platform.

create table asm_t (
	assembly varchar(16) not null primary key,  -- a short token
	l0id smallint,                              -- an ID that may appear in packets
	notes text
);

comment on table asm_t is 
'A collection of instrument models, such as a 
spacecraft or instrument suite.  In this version
of the dastelem schema, assemblies are not
nestable.';

create table asm_prop_t (
	assembly varchar(16) not null references asm_t(assembly),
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
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(assembly, pname)
);

comment on table asm_prop_t is 
'Properties to attach to all streams for a given instrument host/assembly';

create table asm_member_t (
	assembly   varchar(16) not null references asm_t(assembly),
	instrument varchar(16) not null,
	model      varchar(3) not null,
	-- When model became a member of an assembly in tt2k units
	ttbeg      bigint not null, 
	 -- When model was removed from an assembly, if it was removed
	ttend      bigint not null default 2951350269184000000  -- A 90th birthday
);

comment on table asm_member_t is 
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
		select assembly,ttbeg,ttend from asm_member_t where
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

create trigger trig_member before insert or update on asm_member_t
	for each row execute function trig_member();



