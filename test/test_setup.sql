-- Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
-- SPDX-License-Identifier: MIT-0

-- test_setup.sql -- privileged, one-time setup of the dasTelem Level-2 reader
-- unit-test fixtures.  Run by someone who knows the DB admin (superuser)
-- password:
--
--     make test_setup            # -> psql -U <admin> ... -f test/test_setup.sql
--
-- What it does (and ONLY this -- no test DATA is inserted here):
--   * creates the 'unittest' schema and the backing tables,
--   * registers their tset_* metadata in public,
--   * installs the after-insert NOTIFY triggers the reader's real-time (-w)
--     path listens on,
--   * grants tlm_reader full data-plane access (select/insert/update/delete)
--     inside 'unittest' only.  tlm_reader is read-only everywhere else; here it
--     may modify rows so the feeder and ad-hoc tests can run as that one role.
--
-- All actual test data is loaded at run time as tlm_reader (see
-- test/TestRealtime.d and test/l2db_reader_realtime.sh).  Teardown is
-- test/test_remove.sql (also superuser).
--
-- Idempotent: safe to re-run while iterating on metadata -- it tears down any
-- prior unittest registration first.

-- ------------------------------------------------------------------------- --
-- Tear down any prior registration so this file is re-runnable.  Metadata
-- rows live in public and are scoped here by the schema they point at, so a
-- single dbschema='unittest' predicate catches whatever was registered.
-- ------------------------------------------------------------------------- --

delete from tset_ds_var_prop_t where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_var_t      where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_dim_prop_t where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_dim_t      where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_prop_t     where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_inst_t     where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_t          where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_inst_prop_t   where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_inst_t        where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_prop_t        where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_t             where dbschema = 'unittest';

drop schema if exists unittest cascade;
create schema unittest;

-- ========================================================================= --
-- Real-time test collection (UT_L2_RT)                                       --
--                                                                           --
-- Two datasets exercise the heterogeneous arrival-order merge: RealTime1 is  --
-- the fast table (fed at 5 Hz) and RealTime2 the slow one (1 Hz).  The point --
-- of the -w design is that the fast table updates at its own cadence and is   --
-- never throttled to the slow table's rate; two tables make that testable.   --
--                                                                           --
-- x_coord is the time axis, stored as TT2000 nanoseconds (int8) so we stay   --
-- on the already-exercised integer time-key path.  The feeder lets the DB    --
-- compute it (to_tt2k(...)) so the writer needs no TT2000 logic of its own.  --
-- ========================================================================= --

create table unittest.rt1_t(
	x_coord bigint not null primary key,   -- TT2000 ns of the sample
	y_data  real                           -- one scalar channel
);

create table unittest.rt2_t(
	x_coord bigint not null primary key,   -- TT2000 ns of the sample
	y_data  real,                          -- two scalar channels
	z_data  real
);

-- Collection + its single instance.  tset_ds_inst_t has an FK to tset_inst_t,
-- so the instance row must exist even though the test set is a singleton.
insert into tset_t(collection, dbschema, _comment) values
	('UT_L2_RT', 'unittest', 'Real-time (-w) reader unit test; heterogeneous fast+slow datasets')
;

insert into tset_prop_t(collection, pname, ptype, pval) values
	('UT_L2_RT', 'title', 's', 'L2 Reader Real-Time Unit Test')
;

insert into tset_inst_t(collection, instance, _comment) values
	('UT_L2_RT', '_', 'Singleton instance for the unit test')
;

insert into tset_ds_t(collection, dataset, _comment) values
	('UT_L2_RT', 'RealTime1', 'Fast (5 Hz) single-channel dataset fed by TestRealtime.d'),
	('UT_L2_RT', 'RealTime2', 'Slow (1 Hz) two-channel dataset fed by TestRealtime.d')
;

insert into tset_ds_inst_t(collection, dataset, instance, datable, l2id) values
	('UT_L2_RT', 'RealTime1', '_', 'rt1_t', 10),
	('UT_L2_RT', 'RealTime2', '_', 'rt2_t', 11)
;

insert into tset_ds_prop_t(collection, dataset, pname, ptype, pval) values
	('UT_L2_RT', 'RealTime1', 'title',   's', 'Real-Time Test Stream 1 (fast)'),
	('UT_L2_RT', 'RealTime1', 'summary', 's', 'Single-channel sine fed at 5 Hz'),
	('UT_L2_RT', 'RealTime2', 'title',   's', 'Real-Time Test Stream 2 (slow)'),
	('UT_L2_RT', 'RealTime2', 'summary', 's', 'Two-channel sine/cosine fed at 1 Hz')
;

-- Dimensions.  axis != null makes the trigger mark the dim a coordinate (and
-- forces seq 0); the data dims pass axis=null and get auto-sequenced.
insert into tset_ds_dim_t(collection, dataset, pdim, param, coord, axis) values
	-- RealTime1: time coord + one data channel
	('UT_L2_RT', 'RealTime1', 'time',   'time',   true,  'x'  ),
	('UT_L2_RT', 'RealTime1', 'signal', 'signal', false, null ),
	-- RealTime2: time coord + two data channels
	('UT_L2_RT', 'RealTime2', 'time',   'time',   true,  'x'  ),
	('UT_L2_RT', 'RealTime2', 'sine',   'sine',   false, null ),
	('UT_L2_RT', 'RealTime2', 'cosine', 'cosine', false, null )
;

insert into tset_ds_dim_prop_t(collection, dataset, param, pname, ptype, pval) values
	('UT_L2_RT', 'RealTime1', 'time',   'title', 's', 'Sample Time'),
	('UT_L2_RT', 'RealTime1', 'signal', 'title', 's', 'Test Signal'),
	('UT_L2_RT', 'RealTime2', 'time',   'title', 's', 'Sample Time'),
	('UT_L2_RT', 'RealTime2', 'sine',   'title', 's', 'Sine Channel'),
	('UT_L2_RT', 'RealTime2', 'cosine', 'title', 's', 'Cosine Channel')
;

-- Variables bound to columns.  The time var is the datetime coordinate the
-- reader sorts and (under -w) re-queries on; its 'use' is center because there
-- is no reference/offset composition here (cf. KhT, which carries an offset).
insert into tset_ds_var_t
	(collection, dataset, param, use, comps, cnames, semantic, units, frame, compsys, dirs, datasrc, vardata)
values
	-- RealTime1
	('UT_L2_RT', 'RealTime1', 'time',   'center', 1, null, 'datetime', 'TT2000', null, null, null, 'col', '{"x_coord"}'),
	('UT_L2_RT', 'RealTime1', 'signal', 'center', 1, null, 'real',     'V',      null, null, null, 'col', '{"y_data"}'),
	-- RealTime2
	('UT_L2_RT', 'RealTime2', 'time',   'center', 1, null, 'datetime', 'TT2000', null, null, null, 'col', '{"x_coord"}'),
	('UT_L2_RT', 'RealTime2', 'sine',   'center', 1, null, 'real',     'V',      null, null, null, 'col', '{"y_data"}'),
	('UT_L2_RT', 'RealTime2', 'cosine', 'center', 1, null, 'real',     'V',      null, null, null, 'col', '{"z_data"}')
;

-- Opt these tables in as "live tables": a per-statement AFTER INSERT NOTIFY so
-- the reader's real-time (-w) path wakes on new rows instead of polling.
call notifyInsert('unittest', 'rt1_t');
call notifyInsert('unittest', 'rt2_t');

-- ========================================================================= --
-- Time-handling collection (UT_L2_TIME)                                      --
--                                                                           --
-- One dataset per time-column flavor, to exercise the dbtime arms beyond the  --
-- all-tt2k case.  Merging datasets of DIFFERENT epochs forces the reader's     --
-- cross-epoch comparison key onto its DasTime variant (chooseVariant ->        --
-- asDasTime).                                                                  --
--                                                                           --
--   TimeTt2k    int8        tt2k ns since 2000   -> wire TT2000 int8           --
--   TimeMj1958  float8      Modified Julian 1958 -> wire mj1958 double         --
--   TimeTs      timestamp   us since 2000 == us2000 -> wire us2000 double      --
--   TimeUtc     varchar(N)  ISO-8601 UTC string  -> wire utf8, N-byte field    --
--   TimeText    text        UTC string, UNBOUNDED -> rejected (skip + warn)    --
--                                                                           --
-- The first four emit; TimeText is the regression fixture for "text time       --
-- columns are rejected" -- the reader has no fixed field width for an unbounded --
-- column, so it skips with a warning (use varchar(N)) rather than guessing.     --
-- ========================================================================= --

insert into tset_t(collection, dbschema, _comment) values
	('UT_L2_TIME', 'unittest', 'Time-column flavors: tt2k, MJ1958, UTC string, PG timestamp')
;

insert into tset_prop_t(collection, pname, ptype, pval) values
	('UT_L2_TIME', 'title', 's', 'L2 Reader Time-Handling Unit Test')
;

insert into tset_inst_t(collection, instance, _comment) values
	('UT_L2_TIME', '_', 'Singleton instance for the unit test')
;

create table unittest.tt_tt2k_t(
	t_tt2k bigint           not null primary key,   -- TT2000 ns since 2000
	val    real
);

create table unittest.tt_mj_t(
	t_mj   double precision not null primary key,   -- Modified Julian 1958 (days)
	val    real
);

create table unittest.tt_utc_t(
	t_utc  varchar(24)      not null primary key,    -- ISO-8601 UTC string (bounded)
	val    real
);

create table unittest.tt_ts_t(
	t_ts   timestamp        not null primary key,    -- timestamp without time zone (UTC)
	val    real
);

create table unittest.tt_text_t(
	t_text text             not null primary key,    -- UNBOUNDED string -> rejected
	val    real
);

insert into tset_ds_t(collection, dataset, _comment) values
	('UT_L2_TIME', 'TimeTt2k',   'tt2k int8 time column (i8epoch baseline)'),
	('UT_L2_TIME', 'TimeMj1958', 'MJ1958 float8 time column (f8epoch)'),
	('UT_L2_TIME', 'TimeUtc',    'ISO-8601 UTC varchar(N) time column (utcText)'),
	('UT_L2_TIME', 'TimeTs',     'PG timestamp time column (-> us2000)'),
	('UT_L2_TIME', 'TimeText',   'UNBOUNDED text time column (rejected)')
;

insert into tset_ds_inst_t(collection, dataset, instance, datable, l2id) values
	('UT_L2_TIME', 'TimeTt2k',   '_', 'tt_tt2k_t', 20),
	('UT_L2_TIME', 'TimeMj1958', '_', 'tt_mj_t',   21),
	('UT_L2_TIME', 'TimeUtc',    '_', 'tt_utc_t',  22),
	('UT_L2_TIME', 'TimeTs',     '_', 'tt_ts_t',   23),
	('UT_L2_TIME', 'TimeText',   '_', 'tt_text_t', 24)
;

insert into tset_ds_prop_t(collection, dataset, pname, ptype, pval) values
	('UT_L2_TIME', 'TimeTt2k',   'title', 's', 'Time as TT2000'),
	('UT_L2_TIME', 'TimeMj1958', 'title', 's', 'Time as MJ1958'),
	('UT_L2_TIME', 'TimeUtc',    'title', 's', 'Time as UTC varchar string'),
	('UT_L2_TIME', 'TimeTs',     'title', 's', 'Time as PG timestamp'),
	('UT_L2_TIME', 'TimeText',   'title', 's', 'Time as unbounded text (rejected)')
;

insert into tset_ds_dim_t(collection, dataset, pdim, param, coord, axis) values
	('UT_L2_TIME', 'TimeTt2k',   'time',  'time',  true,  'x'  ),
	('UT_L2_TIME', 'TimeTt2k',   'value', 'value', false, null ),
	('UT_L2_TIME', 'TimeMj1958', 'time',  'time',  true,  'x'  ),
	('UT_L2_TIME', 'TimeMj1958', 'value', 'value', false, null ),
	('UT_L2_TIME', 'TimeUtc',    'time',  'time',  true,  'x'  ),
	('UT_L2_TIME', 'TimeUtc',    'value', 'value', false, null ),
	('UT_L2_TIME', 'TimeTs',     'time',  'time',  true,  'x'  ),
	('UT_L2_TIME', 'TimeTs',     'value', 'value', false, null ),
	('UT_L2_TIME', 'TimeText',   'time',  'time',  true,  'x'  ),
	('UT_L2_TIME', 'TimeText',   'value', 'value', false, null )
;

-- Time vars differ only in units + backing column type; the data var is a plain
-- scalar in every dataset.
insert into tset_ds_var_t
	(collection, dataset, param, use, comps, cnames, semantic, units, frame, compsys, dirs, datasrc, vardata)
values
	('UT_L2_TIME', 'TimeTt2k',   'time',  'center', 1, null, 'datetime', 'TT2000', null, null, null, 'col', '{"t_tt2k"}'),
	('UT_L2_TIME', 'TimeTt2k',   'value', 'center', 1, null, 'real',     'V',      null, null, null, 'col', '{"val"}'),
	('UT_L2_TIME', 'TimeMj1958', 'time',  'center', 1, null, 'datetime', 'mj1958', null, null, null, 'col', '{"t_mj"}'),
	('UT_L2_TIME', 'TimeMj1958', 'value', 'center', 1, null, 'real',     'V',      null, null, null, 'col', '{"val"}'),
	('UT_L2_TIME', 'TimeUtc',    'time',  'center', 1, null, 'datetime', 'UTC',    null, null, null, 'col', '{"t_utc"}'),
	('UT_L2_TIME', 'TimeUtc',    'value', 'center', 1, null, 'real',     'V',      null, null, null, 'col', '{"val"}'),
	('UT_L2_TIME', 'TimeTs',     'time',  'center', 1, null, 'datetime', 'UTC',    null, null, null, 'col', '{"t_ts"}'),
	('UT_L2_TIME', 'TimeTs',     'value', 'center', 1, null, 'real',     'V',      null, null, null, 'col', '{"val"}'),
	('UT_L2_TIME', 'TimeText',   'time',  'center', 1, null, 'datetime', 'UTC',    null, null, null, 'col', '{"t_text"}'),
	('UT_L2_TIME', 'TimeText',   'value', 'center', 1, null, 'real',     'V',      null, null, null, 'col', '{"val"}')
;

call notifyInsert('unittest', 'tt_tt2k_t');
call notifyInsert('unittest', 'tt_mj_t');
call notifyInsert('unittest', 'tt_utc_t');
call notifyInsert('unittest', 'tt_ts_t');
call notifyInsert('unittest', 'tt_text_t');

-- ========================================================================= --
-- High-rank collection (UT_L2_RANK)                                          --
--                                                                           --
-- An EPD-shaped rank-3 dataset, scaled down for hand-checkable data.  One    --
-- record (one |Pd|) is a 4 (energy) x 3 (anode) = 12-value flux array.       --
-- Decomposed by what actually varies per record vs. what is a dataset        --
-- constant (the high-rank economy):                                         --
--                                                                           --
--   quantity          das index    datasrc  per-row storage                  --
--   time reference     *;-;-       col      1 col (t_ref, TT2000 ns)         --
--   time offset        -;4;-       seq      0  (header <sequence>)           --
--   energy (center)    -;4;-       vals     0  (header <values>)            --
--   anode  (center)    -;-;3       seq      0  (header <sequence>)           --
--   flux   (center)    *;4;3       col      1 col (smallint[12], wire order) --
--                                                                           --
-- This one fixture exercises every rank-N path at once: a bulk multi-axis    --
-- array column (flux), the <values> and <sequence> header sources, the       --
-- reference+offset time composition (offset sweeps with the energy index,    --
-- exactly like real EPD), and -- via dastlm_l2db_reader2 -- the das2.2        --
-- hard-stop, since v2.2 has no rank>=2 representation.                        --
--                                                                           --
-- Canonical adjacency: the flux array is stored row-major in das3 WIRE order, --
-- so the innermost das axis (anode) is the contiguous PG subscript: element   --
-- index = energy*3 + anode.  The reader streams it in place, no transpose.    --
-- smallint (int2) storage is legal because flux is meaningful as an integer   --
-- in its unit (counts); the reader applies no scale/offset.                   --
-- ========================================================================= --

create table unittest.rank_epd_t(
	t_ref bigint   not null primary key,  -- TT2000 ns, per-record reference time
	flux  smallint[]                      -- energy(4) x anode(3) = 12, anode contiguous
);

insert into tset_t(collection, dbschema, _comment) values
	('UT_L2_RANK', 'unittest', 'High-rank (rank-3) reader unit test; EPD-shaped flux array')
;

insert into tset_prop_t(collection, pname, ptype, pval) values
	('UT_L2_RANK', 'title', 's', 'L2 Reader High-Rank Unit Test')
;

insert into tset_inst_t(collection, instance, _comment) values
	('UT_L2_RANK', '_', 'Singleton instance for the unit test')
;

insert into tset_ds_t(collection, dataset, _comment) values
	('UT_L2_RANK', 'EpdLike', 'rank-3 *;4;3 flux; ref+offset time; vals/seq inner axes')
;

insert into tset_ds_inst_t(collection, dataset, instance, datable, l2id) values
	('UT_L2_RANK', 'EpdLike', '_', 'rank_epd_t', 30)
;

insert into tset_ds_prop_t(collection, dataset, pname, ptype, pval) values
	('UT_L2_RANK', 'EpdLike', 'title',   's', 'EPD-like Particle Flux'),
	('UT_L2_RANK', 'EpdLike', 'summary', 's', 'Rank-3 flux: 4 energies x 3 anodes per record')
;

-- time/energy/anode are coordinates (the flux depends on all three); flux is the
-- data.  Plot axes x/y/z are independent of the das index axes -- energy varies
-- on index axis 2, anode on axis 3 (see the shapes in tset_ds_var_t below).
insert into tset_ds_dim_t(collection, dataset, pdim, param, coord, axis) values
	('UT_L2_RANK', 'EpdLike', 'time',   'time',   true,  'x'  ),
	('UT_L2_RANK', 'EpdLike', 'energy', 'energy', true,  'y'  ),
	('UT_L2_RANK', 'EpdLike', 'anode',  'anode',  true,  'z'  ),
	('UT_L2_RANK', 'EpdLike', 'flux',   'flux',   false, null )
;

insert into tset_ds_dim_prop_t(collection, dataset, param, pname, ptype, pval) values
	('UT_L2_RANK', 'EpdLike', 'time',   'title', 's', 'Sample Time'),
	('UT_L2_RANK', 'EpdLike', 'energy', 'title', 's', 'Energy'),
	('UT_L2_RANK', 'EpdLike', 'anode',  'title', 's', 'Anode'),
	('UT_L2_RANK', 'EpdLike', 'flux',   'title', 's', 'Particle Flux')
;

-- shape is the PER-PACKET footprint (see tset_ds_var_t doc in level2.sql):
-- slot 0 is the in-packet flag (col -> 1, seq/vals -> 0), inner slots are extents.
insert into tset_ds_var_t
	(collection, dataset, param, use, comps, cnames, semantic, units, frame, compsys, dirs, datasrc, vardata, shape)
values
	-- time: a per-record reference (col) plus an energy-indexed offset (seq).
	-- Composed consumer-side; the reader emits both and composes nothing.
	('UT_L2_RANK', 'EpdLike', 'time', 'reference', 1, null, 'datetime', 'TT2000', null, null, null, 'col', '{"t_ref"}',                          '{1,0,0}'),
	('UT_L2_RANK', 'EpdLike', 'time', 'offset',    1, null, 'integer',  'ns',     null, null, null, 'seq', '{"0","1000000"}',                    '{0,4,0}'),
	-- energy: a 4-entry <values> list on index axis 2.
	('UT_L2_RANK', 'EpdLike', 'energy', 'center',  1, null, 'real',     'eV',     null, null, null, 'vals', '{"10.0","20.0","40.0","80.0"}',     '{0,4,0}'),
	-- anode: a 3-step <sequence> (0,1,2) on index axis 3.
	('UT_L2_RANK', 'EpdLike', 'anode',  'center',  1, null, 'integer',  '',       null, null, null, 'seq',  '{"0","1"}',                         '{0,0,3}'),
	-- flux: the rank-3 bulk, one smallint[12] array column in wire order.
	('UT_L2_RANK', 'EpdLike', 'flux',   'center',  1, null, 'integer',  '',       null, null, null, 'col',  '{"flux"}',                          '{1,4,3}')
;

call notifyInsert('unittest', 'rank_epd_t');

-- ========================================================================= --
-- High-rank VECTOR collection (UT_L2_VRANK) -- multi-column form              --
--                                                                           --
-- Same rank-N machinery as UT_L2_RANK, but the inner structure is a GEOMETRIC --
-- VECTOR (internal, 3 components) instead of an external index axis, and the   --
-- bulk is stored as ONE ARRAY COLUMN PER COMPONENT (the multi-column high-rank --
-- form) rather than a single interleaved wire-order array.                    --
--                                                                           --
--   quantity          das index    datasrc  per-row storage                  --
--   time reference     *;-         col      1 col (t_ref, TT2000 ns)         --
--   time offset        -;4         seq      0  (header <sequence>)           --
--   energy (center)    -;4         vals     0  (header <values>)            --
--   vflux  (center)    *;4 + 3-vec col      3 cols (vfx/vfy/vfz, smallint[4]) --
--                                                                           --
-- dataset rank = 2 (index "*;4"); the 3 vector components are INTERNAL, not a  --
-- third index axis (contrast UT_L2_RANK's rank-3 "*;4;3", where anode IS an    --
-- axis).  numItems = 3 components x 4 energies = 12.                          --
--                                                                           --
-- Wire order is component-INNERMOST (canonical adjacency: components are the   --
-- fastest/contiguous axis), so for each energy the reader hops vfx,vfy,vfz.    --
-- Values are flux = record*100 + energy*10 + component (x=0,y=1,z=2), so the   --
-- emitted payload is byte-IDENTICAL to UT_L2_RANK's: record 0 ->              --
-- 0,1,2,10,11,12,20,21,22,30,31,32.  That parity -- same payload, a vector    --
-- read from N columns vs a scalar axis read from one array -- is the check.    --
-- ========================================================================= --

create table unittest.vrank_epd_t(
	t_ref bigint   not null primary key,  -- TT2000 ns, per-record reference time
	vfx   smallint[],                     -- x-component flux, one value per energy (4)
	vfy   smallint[],                     -- y-component flux, one value per energy (4)
	vfz   smallint[]                      -- z-component flux, one value per energy (4)
);

insert into tset_t(collection, dbschema, _comment) values
	('UT_L2_VRANK', 'unittest', 'High-rank VECTOR reader unit test; multi-column (one array per component)')
;

insert into tset_prop_t(collection, pname, ptype, pval) values
	('UT_L2_VRANK', 'title', 's', 'L2 Reader High-Rank Vector Unit Test')
;

insert into tset_inst_t(collection, instance, _comment) values
	('UT_L2_VRANK', '_', 'Singleton instance for the unit test')
;

insert into tset_ds_t(collection, dataset, _comment) values
	('UT_L2_VRANK', 'VfRank', 'rank-2 *;4 flux 3-vector; multi-column bulk; ref+offset time')
;

insert into tset_ds_inst_t(collection, dataset, instance, datable, l2id) values
	('UT_L2_VRANK', 'VfRank', '_', 'vrank_epd_t', 33)
;

insert into tset_ds_prop_t(collection, dataset, pname, ptype, pval) values
	('UT_L2_VRANK', 'VfRank', 'title',   's', 'EPD-like Vector Flux'),
	('UT_L2_VRANK', 'VfRank', 'summary', 's', 'Rank-2 flux 3-vector: 3 comps x 4 energies per record')
;

insert into tset_ds_dim_t(collection, dataset, pdim, param, coord, axis) values
	('UT_L2_VRANK', 'VfRank', 'time',   'time',   true,  'x'  ),
	('UT_L2_VRANK', 'VfRank', 'energy', 'energy', true,  'y'  ),
	('UT_L2_VRANK', 'VfRank', 'vflux',  'vflux',  false, null )
;

insert into tset_ds_dim_prop_t(collection, dataset, param, pname, ptype, pval) values
	('UT_L2_VRANK', 'VfRank', 'time',   'title', 's', 'Sample Time'),
	('UT_L2_VRANK', 'VfRank', 'energy', 'title', 's', 'Energy'),
	('UT_L2_VRANK', 'VfRank', 'vflux',  'title', 's', 'Vector Particle Flux')
;

-- shape is the PER-PACKET footprint: slot 0 in-packet flag, slot 1 energy (4).
-- The vector's 3 components are INTERNAL (not in shape); numItems = comps*4 = 12.
insert into tset_ds_var_t
	(collection, dataset, param, use, comps, cnames, semantic, units, frame, compsys, dirs, datasrc, vardata, shape)
values
	('UT_L2_VRANK', 'VfRank', 'time', 'reference', 1, null,                  'datetime', 'TT2000', null, null,        null,      'col', '{"t_ref"}',                     '{1,0}'),
	('UT_L2_VRANK', 'VfRank', 'time', 'offset',    1, null,                  'integer',  'ns',     null, null,        null,      'seq', '{"0","1000000"}',               '{0,4}'),
	('UT_L2_VRANK', 'VfRank', 'energy', 'center',  1, null,                  'real',     'eV',     null, null,        null,      'vals','{"10.0","20.0","40.0","80.0"}', '{0,4}'),
	-- vflux: the rank-2 bulk 3-vector, ONE array column PER component (vfx/vfy/vfz).
	('UT_L2_VRANK', 'VfRank', 'vflux', 'center',   3, '{"Vfx","Vfy","Vfz"}', 'integer',  '',       null, 'cartesian', '{0,1,2}', 'col', '{"vfx","vfy","vfz"}',           '{1,4}')
;

call notifyInsert('unittest', 'vrank_epd_t');

-- ========================================================================= --
-- Grants: tlm_reader (via the tlm_read group it inherits) gets full row-level --
-- access inside 'unittest' so the feeder and ad-hoc tests can run as the same  --
-- read role that already owns the DASTELEM connection string.  trig_notify is  --
-- revoked from public in common.sql; grant it so a tlm_reader insert can fire  --
-- the owner's notify trigger.                                                  --
-- ========================================================================= --

grant usage on schema unittest to tlm_read;
grant select, insert, update, delete on all tables in schema unittest to tlm_read;
grant execute on function trig_notify() to tlm_read;
