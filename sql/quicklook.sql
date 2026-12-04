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

-- ------------------------------------------------------------------------ --
-- Quicklook calibration                                                    --
-- ------------------------------------------------------------------------ --

create table cal_frame_t (
	-- Our key, lower case so it reads differently from the SPICE names below
	frame     varchar(32) not null primary key check (frame = lower(frame)),
	spkfrm    varchar(32) not null,  -- SPICE frame name, output as das3 frame=
	refbody   varchar(32) not null,  -- informational, see the table comment
	bodyfixed bool default true,  -- If true rotates with body, if not just centered on it
	origin    varchar(32),  -- see column comment
	surface   varchar(32),  -- see column comment
	summary text not null,

	check ((surface is null) or (origin is not null))
);

comment on table cal_frame_t is 
'Vectors can calibrate into a coordinate frame.
this table correlates frame IDs to descriptions.
The full SPICE definition of a frame is not included
here, just a way to reference it.  Since an entry also
says how a frame is used (free vectors, or positions
from an origin), one SPICE frame may have more then
one entry, ex: gse and gse_pos.  The refbody is
informational only, for downstream displays and clients
without SPICE.';

comment on column cal_frame_t.origin is
'Intended for a SPICE body name.  When set, every
variable using this entry is a position measured
from that body.  When null they are free vectors.
Note that refbody is the notional origin, but spice
calls allow for any origin to be set (see spkez) so
a specific choice is needed here for positions.';

comment on column cal_frame_t.surface is
'The reference ellipsoid for the detic and graphic
component systems, which are only allowed for
positions.  For ellipsoids taken from SPICE text
PCKs, which are never named, use the kernel pool
variable, ex: BODY399_RADII.';

create table cal_compsys_t (
	compsys varchar(32) not null primary key,
	dirs varchar(4)[3]  not null,
	needref boolean default false,    -- True for coordinate systems that reference a body surface
	summary text        not null
);

comment on table cal_compsys_t is 
'Once a frame has been defined, vector components can be
represented in that frame in a variety of ways.  This 
table provided a predefined list of vector component 
specification systems.
';

insert into cal_compsys_t (compsys,dirs,needref,summary) values
	('cartesian',   '{"x","y","z"}', false, 'Standard 3-axis system, the basis for other systems'),
	('cylindrical', '{"ρ","φ","z"}', false, 'ρ radial dir. in x,y plane, φ = angle from X axis in x,y plane, z unchanged'),
	('spherical',   '{"r","θ","φ"}', false, 'r is radial out,  θ = colatitude ("north pole" is at 0°), φ angle from X axis in x,y'),
	('centric',     '{"r","λ","φ"}', false, 'Same as spherical, but λ = longitude and φ = latitude (equator is at 0°)'),
	('detic',       '{"λ","φ","h"}', true,  'Ellipsoidal, λ = east longitude, φ = latitude (equator is at 0°), h = height above the reference ellipsoid'),
	('graphic',     '{"φ","λ","h"}', true,  'Ellipsoidal, φ = latitude, λ = WEST longitude, h = height above the reference ellipsoid.  Latitude leads to keep a west longitude right handed')
;

-- ------------------------------------------------------------------------- --

create table cal_frame_prop_t (
	frame varchar(32) not null references cal_frame_t (frame),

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

	unique (frame, pname)
);

comment on table cal_frame_prop_t is 
'properties associated with a frame, 
will be emitted in the stream header';

-- ------------------------------------------------------------------------- --

create table cal_dim_prop_t (
	instrument varchar(5) not null,
	model varchar(3),  -- if null, applies to all models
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

	foreign key (instrument, model) references inst_model_t (instrument, model),

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(instrument, model, dataset, param, pname)
);

comment on table cal_dim_prop_t is
'Properties to attached to calibrated parameters on stream 
out. These override equivalent property from pprop_t when
quicklook data are requested';

-- ------------------------------------------------------------------------- --

create table cal_var_t (
	instrument varchar(5) not null,
	model varchar(3),
	dataset varchar(16) not null,
	param varchar(32) not null,
	use varchar(16) not null default 'center',
	physdim varchar(32) not null default '',

	-- You can leave this null if desired,  The presense of compsys makes this a vector
	-- even if there is only one component.
	frame varchar(32) default null references cal_frame_t (frame),

	-- If following is not null, a theoretical isVector() function should return true
	compsys   varchar(32) default null references cal_compsys_t (compsys),
	dirs  int[],

	caltype varchar(16) not null check(caltype in (
		'poly','mat_poly','map','linerp','map_t','linerp_t','polyset_t'
	)),
	caldata text[][] not null,
	units text not null,
	semantic varchar(8) not null check (semantic in ('bool','integer','real','string','datetime')),

	extsrc text,
	extdate date,

	foreign key (instrument, dataset, param, use) references 
		ds_var_t (instrument, dataset, param, use) on delete no action 
		on update cascade,

	foreign key (instrument, model) references inst_model_t (instrument, model),

	unique(instrument, model, dataset, param, use),

	check (array_length(dirs, 1) < 4)
);

comment on table cal_var_t is
'Provide a quicklook calibration for a single param
in a single dataset in a single instrument. Notice
that the value type of a param can change due to
calibration.';

comment on column cal_var_t.compsys is
'If the data calibrate to geometric vectors, this field
indicates the component system (typically cartesian).
If null, data are a scalar and ncomp should be 1';

comment on column cal_var_t.extsrc is 
'External source of the calibration information,
preferrably a docid number or nextcloud link.';

comment on column cal_var_t.extdate is
'The date on which the calibration information 
was copied out of the external source.';

comment on column cal_var_t.caltype is
'Of the cabration function types, "polyset_t" is the most
complex.  It is a polynomial calibration where the polynomial
set to used is based of the un-calibrated value of another
variable in the same dataset.  Poly and mat_poly are 
basically the same thing but mat_ploy allows for cross terms
and is more strict on the number of components.
';


create or replace function trig_cal() returns trigger
as $do$
declare
	sMid varchar(3);
	nComp smallint;
	nNewComp int;
begin

	-- Non null model numbers must exists for this instrument
	if NEW.model is not null then
		select model into sMid from inst_model_t where 
			model = NEW.model and instrument = NEW.instrument;
		if not found then
			raise exception 'Instrument % model % not found in inst_model_t', 
				NEW.model, NEW.instrument;
		end if;
	end if;

	-- Check that caldata has 1 outer dimension, or that
	-- it has the same number of dimensions as parameter
	-- components
	if NEW.caldata is not null then
		select comps into nComp from ds_var_t where
			instrument = NEW.instrument and dataset = NEW.dataset and
			param = NEW.param and use = NEW.use;
		if not found then
			raise exception 'Corresponding variable %, %, %, % not found for calibration',
			NEW.instrument, NEW.dataset, NEW.param, NEW.use;
		end if;

		-- New for v0.5: Allow a calibration to turn a scalar into a vector so the
		-- number of entries can be *more* then the number of components.
		-- possible mappings are:
		--
		-- 1 input  -> N cals -> N outputs
		-- N inputs -> 1 cal  -> N outputs

		nNewComp = array_length(NEW.caldata, 1);
		if ((nNewComp <> 1) and (nComp <> 1) and (nComp <> nNewComp)) then
			raise exception 
			'For parameter %, caldata array outer size is neither number of components (%), or 1',
			NEW.param, nComp
			;
		end if;

	end if;

	return NEW;
end
$do$ language plpgsql;

create trigger trig_cal before insert or update on cal_var_t
	for each row execute function trig_cal();

-- ------------------------------------------------------------------------- --

create table cal_var_prop_t (
	instrument varchar(5) not null,
	model varchar(3),  -- if null, applies to all models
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

	foreign key (instrument, model) references inst_model_t (instrument, model),

	check (
		(psep is null and ptype in ('b','dt','dtr','i','ir','r','rr','s'))
		or
		(psep is not null and ptype in ('ba','dta','ia','ra','sa'))
	),
	check ( psep is null or psep ~ '^[!#$%''*/;=?@^_`~]$' ),

	unique(instrument, model, dataset, param, use, pname)
);

comment on table cal_var_prop_t is
'Properties attached to a particular
variable in a dataset physical dimension
for a particular model';

-- ------------------------------------------------------------------------- --

-- Create linerp tables

-- Todo Consider making the value an array so that it works with vector cals (maybe)
drop type if exists RowIntToReal cascade; -- will drop user created linerp functions
create type RowIntToReal as (from_int int ,to_real real);

create or replace function make_linerp_table(sFunc text, nBeg int, nEnd int, rDelta real) returns real
as $do$
declare
	nInRows  int;
	nOutRows int;
	rLast real;
	rec RowIntToReal;
begin
	-- First create a table with the same name of the function
	execute format(
		'create table %I ('
		'   from_int int not null primary key,'
		'   to_real real not null'
		')', sFunc);

	-- Always input the first record
	execute format('select * from %I($1)', sFunc) into rec using nBeg;
	nInRows = 1;
	execute format('insert into %I values ($1.from_int, $1.to_real)', sFunc) using rec; 
	rLast = rec.to_real;
	nOutRows = 1;

	for i in nBeg+1 .. nEnd loop
		execute format('select * from %I($1)', sFunc) into rec using i;
		nInRows = nInRows + 1;

		if abs(rec.to_real - rLast) > rDelta then
			execute format('insert into %I values ($1.from_int, $1.to_real)', sFunc) using rec;
			rLast = rec.to_real;
			nOutRows = nOutRows + 1;
		end if;
	end loop;

	return nOutRows::real / nInRows::real;
end;
$do$ language plpgsql;