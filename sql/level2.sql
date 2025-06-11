-- level2.sql
--
-- Metadata for datasets (typically external) that are already calibrated. 
-- This was drafted in support of the SolarWind data needed by the Cusp tool,
-- events list and similar items.
--
-- History:
--   2025-06-08 to 2025-06-11 cwp - Initial
--   

-- This plays the same role as the 'instrument' but has no models
-- and there are no L0 binary data at the bottom of the stack and
-- no L1 calibrations either.  A future version of the schema
-- could merge category and instrument into a single item.

create table cat_t(
	category varchar(32) not null primary key,
	_comment text  -- useful to the db admin, non-streamed data
);

create table cat_prop_t (
	category varchar(16) not null references cat_t (category) on update cascade,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	punits text not null default '',

	foreign key (category) references cat_t (category) 
		on delete no action on update cascade,

	unique(category, pname)
);

-- datasets
create table cat_ds_t (
	-- The category for the dataset, replaces the intrument
	category varchar(32) not null references cat_t (category) on update cascade,

	-- The name for the dataset, goes into streams
	dataset varchar(32) not null,

	-- The name of the table from which to draw this dataset, may contain a . if
	-- the table is withing a schema (encouraged)
	datatbl varchar(32) not null check (char_length(datatbl) > 0),

	-- The packet ID to give to streams of this dataset
	l2id smallint not null check ( l2id > 0),

	primary key (category, dataset)
);

-- Properties describing datasets
create table cat_ds_prop_t (
	category varchar(32) not null,
	dataset varchar(32) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	punits text not null default '',

	foreign key (category, dataset) references cat_ds_t (category, dataset) 
		on delete no action on update cascade,

	unique(category,dataset,pname)
);

create table cat_ds_dim_t (
	seq int not null,

	category varchar(32) not null,
	dataset varchar(32) not null,
	param varchar(32),            -- trigger makes not null  
	axis varchar(4) default null,   -- If a coordinate, put perferred plot axis here

	pdim varchar(32),             -- trigger makes not null
	coord bool not null,          -- Set automatically by trigger
	
	defout bool not null default true,

	primary key (category, dataset, param)
);

create or replace function trig_cat_ds_dim() returns trigger
as $do$
declare
	nMaxSeq int;
begin
	if NEW.axis is not null then
		NEW.coord = true;
		NEW.seq = 0;
	else
		NEW.coord = false;

		select max(seq) into nMaxSeq from cat_ds_dim_t where not coord and
			category = NEW.category and dataset = NEW.dataset;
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

create trigger trig_cat_param before insert or update on cat_ds_dim_t
	for each row execute function trig_cat_ds_dim();


-- Define dimensions (parameter groups)
create table cat_ds_dim_prop_t (
	category varchar(32) not null,
	
	dataset varchar(32) not null,
	param varchar(32) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	punits text not null default '',

	foreign key (category, dataset, param) references cat_ds_dim_t (category, dataset, param) 
		on delete no action on update cascade,

	unique(category, dataset, param, pname)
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

create table cat_ds_var_t (
	category varchar(32) not null,
	dataset varchar(32) not null,
	param varchar(32) not null,
	use varchar(16) not null default 'center',
	comps smallint not null default 1 check(comps > 0),
	cnames varchar(32)[] default null,
	datasrc varchar(16) not null check (datasrc in ('seq','vals','col')),
	semantic varchar(8) not null
		check (semantic in ('blob','bool','integer','real','string','datetime')),

	-- For sequence and val types, with no reference to a packet at all
	-- the data are just contained here.  For 'col' types the column must
	-- exist in the containing dataset's table field.
	vardata text[] default null,  -- can be use same as seqdata in ds_var_chan_t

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

	-- You can leave this null if desired,  The presence of compsys makes this a vector
	-- even if there is only one component.
	frame varchar(32) default null references cal_frame_t (frame),

	-- If following is not null, a theoretical isVector() function should return true
	compsys   varchar(32) default null references cal_compsys_t (compsys),
	dirs  int[] default null,

	foreign key (category, dataset, param, use) references 
		cat_ds_var_t (category, dataset, param, use) on delete no action 
		on update cascade,

	unique(category, dataset, param, use),

	check (array_length(dirs, 1) < 4)
);

create table cat_ds_var_prop_t (
	category varchar(5) not null,
	dataset varchar(16) not null,
	param varchar(32) not null,
	use varchar(16) not null,

	pname varchar(32) not null check(char_length(pname) > 0),
	ptype varchar(3) not null default 's'
		check( ptype in ('b','ba','dt','dtr','dta','i','ir','ia', 'r','rr','ra','s','sa')),
	pval text not null,
	punits text not null default '',

	foreign key (category, dataset, param, use) references cat_ds_var_t (category, dataset, param, use) 
		on delete no action on update cascade,

	unique(category,dataset,param,use,pname)
);
