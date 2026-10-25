# tset_* metadata -> stream mapping

> STATUS (2026-06-04): IMPLEMENTED -- ARCHIVE CANDIDATE.  The mapping and the
> corrected (consumer-side) composition rule now live in src/dastelem/dbstream.d
> + memory.  KhT worked example is historical (validated).  Safe to retire once
> its few remaining unique notes are confirmed captured elsewhere.

How the `tset_*` tables drive the encoder. Schema source: `sql/level2.sql`
(human-review-only core schema -- propose patches as text, do NOT edit it).
The `-L` listing path in `dastlm_l2db_reader.d listInfo()` (~391) already reads
most of these correctly; mine its queries.

## The table hierarchy (encoder view)

```
tset_t            collection -> dbschema (the SQL schema holding the tables)
  tset_prop_t       collection properties  -> stream <properties>
tset_inst_t       (collection, instance)   -- e.g. KhT singleton '_'
  tset_inst_prop_t  instance properties
tset_ds_t         (collection, dataset)    -> <dataset name=>
  tset_ds_prop_t    dataset properties     -> dataset <properties>
tset_ds_inst_t    (collection,dataset,instance) -> datable + l2id
                    datable = the backing table name (schema-qualified by
                    tset_t.dbschema). l2id = the das packet id (|Hx|/|Pd| id).
tset_ds_dim_t     (collection,dataset,param) -- a physical dimension
                    pdim  -> physDim=        coord(bool) -> <coord> vs <data>
                    axis  -> axis= (coords)  seq -> ordering    defout(bool)
  tset_ds_dim_prop_t dimension properties  -> dim <properties>
tset_ds_var_t     (collection,dataset,param,use) -- a variable (one per use)
                    comps,cnames,semantic,units,shape,frame,compsys,dirs,
                    datasrc(seq|vals|col), vardata(column name[s])
  tset_ds_var_prop_t variable properties   -> var <properties>
```

`dbschema` comes from `tset_t` (KhT: `sci`). The reader reads it; schema is NOT
a CLI arg. `tset_t.dbschema` is CHECK-constrained out of public/pg_catalog/
information_schema.

## Dimensions, variables, use

- A `tset_ds_dim_t` row is a physical dimension (pdim). `param` names a binding
  under it; `param` defaults to `pdim` via the `trig_tset_ds_dim` trigger.
- `tset_ds_var_t` rows are the variables, one per `(param, use)`. `use` is a
  das3 VarRole (center/reference/offset/std_dev/norm/min/max/width/...).
- The trigger sets `coord` from whether `axis` is non-null, and assigns `seq`
  (coords seq=0; data dims seq=1..N in insert order). Use `seq` for ordering.

## Composition and coord -- the corrected rule

Composition (reference+offset -> value; center = value; min/max/width/std_dev =
statistical aspects; norm = magnitude) is a property of the variable set WITHIN
ONE dimension, and it is performed by the CONSUMER. It happens identically
whether the dimension renders as `<coord>` or `<data>`.

`tset_ds_dim_t.coord` + `axis` ONLY decide rendering: coord=true -> `<coord
axis=>` (a plottable coordinate); coord=false -> `<data>`. They do NOT gate
composition.

THEREFORE THE ENCODER HAS NO COMPOSE LOGIC. For each dimension, emit `<coord>`
or `<data>` per `coord`, then emit one `<scalar>`/`<vector>` per var with its
`use=` role. The consumer composes. Done.

Consequence: KhT's `mp_convect` is registered (param='time', use='offset') under
the coord=true `time` dim, so the consumer will compose `tt2k + mp_convect` and
corrupt the timestamp. The reader is correct; the metadata is wrong. Filed at
`../../sci_base/bug_kht_convect.md`. Do not special-case it -- emit it
faithfully.

## The query (per table)

For each (dataset, instance) -> one `datable`. Build ONE SELECT covering:
- the time column (KhT: tt2k -- the coord var with semantic=datetime;
  TimeQueryInfo.sTimeCol),
- every column named in any selected var's `vardata` (across all vars/uses),
ordered by the time column, half-open `[beg, end)`:
  `SELECT <cols> FROM <dbschema>.<datable> WHERE tt2k >= $beg AND tt2k < $end
   ORDER BY tt2k LIMIT <page>`
Use execParams (binary) so `.as!T` works (dpq2 footgun). Check `.isNull` per
column -> fill.

Filtering: `-D` selects datasets (already handled in dbstream.d ctor query
building). `-P` selects params (data vars only; coords always emitted).
`defout=false` vars are omitted unless explicitly requested via `-P`
(VERIFY exact -P/defout interaction against the L1 reader's intent during impl).

## Vector mapping (the one shape past the finished sci.base harness)

`tset_ds_var_t` for a vector (KhT b_gsm/center): comps=3, cnames={Bx,By,Bz},
frame='GSM', compsys='cartesian', dirs={0,1,2}, vardata={bx_gsm,by_gsm,bz_gsm}.
->
`<data physDim="B" name="b_gsm" frame="GSM">`
`  <vector components="3" use="center" semantic="real" index="*"
           system="cartesian" sysorder="0;1;2" units="nT">`
`    <properties><p name="compLabel" type="stringArray">Bx By Bz</p>...</properties>`
`    <packet numItems="3" itemBytes="4" encoding="LEreal" fill="NaN"/>`
The 3 source columns are read per row and packed in dirs order. `<frame
name="GSM">` is emitted once at stream level from cal_frame_t.

## KhT worked example (live state, 2026-06-04)

Collection `Conditions`, dataset `SW_KhT`, instance `_`, datable `sci.sw_kht_t`,
l2id 31. Dataset is external rank 1 (`index="*"`), one row per packet.

Dims (seq, param, pdim, coord, axis): all confirmed via
`select seq,param,pdim,coord,axis from tset_ds_dim_t where collection='Conditions'
 and dataset='SW_KhT' order by coord desc, seq;`
  0 time/time coord=t axis=x  (the only coordinate)
  1 platform, 2 b_gsm(B), 3 proton_dens(density), 4 proton_sp(speed),
  5 proton_temp(temperature), 6 plasma_beta(beta), 7 he_h_swe(helium_ratio),
  8 he_h_3dp(helium_ratio), 9 dyn_pressure, 10 alfven_sp(alfven_speed),
  11 alfven_mach, 12 dipole_tilt, 13 clock_angle(imf_clock),
  14 cone_angle(imf_cone)  -- all coord=f

Vars (param, use, comps, semantic, units, cols):
  time/reference  1 datetime TT2000 {tt2k}      <- NOTE bug: should be center;
  time/offset     1 real     s      {mp_convect}    mp_convect should be own dim
  platform/center 1 integer  ''     {norad_id}
  b_gsm/center    3 real      nT     {bx_gsm,by_gsm,bz_gsm} frame=GSM cart {0,1,2}
  b_gsm/norm      1 real      nT     {b_mag}
  proton_dens/center 1 real cm**-3 {p_dens};  proton_dens/std_dev {p_dens_sd}(NULL)
  proton_sp/center {velocity}; proton_sp/std_dev {velocity_sd}(NULL)
  proton_temp/center {temp};  plasma_beta/center {beta}
  he_h_swe/center {he_h_swe}; he_h_3dp/center {he_h_3dp}
  dyn_pressure/center {dyn_pres}; dyn_pressure/std_dev {dyn_pres_sd}(NULL)
  alfven_sp/center {valf}; alfven_mach/center {mach_alf}
  dipole_tilt/center {dipole}
  clock_angle/center {clock_ang}; clock_angle/std_dev {clock_ang_sd}(NULL)
  cone_angle/center {cone_ang}(NULL); cone_angle/std_dev {cone_ang_sd}(NULL)

Backing table `sci.sw_kht_t`: PK (norad_id, tt2k). All non-sd reals float4 NOT
NULL; all _sd float4 NULLable (currently all NULL). 34607 rows, 2025-08-22 ->
2026-04-30 (dense Nov 2025), single monitor norad_id=23333 (Wind).

Frame GSM (cal_frame_t): refbody=EARTH, bodyfixed=f -> `<frame name="GSM"
body="EARTH" fixed="false">`. compsys cartesian (cal_compsys_t): dirs={x,y,z}.

Emitted header (target): `<dataset name="SW_KhT" plot="cartesian2d" rank="1"
index="*">`, one `<coord axis="x" physDim="time">` holding the time scalar
(plus the bogus offset), then one `<data>` per remaining dim with its
scalar(s)/vector. Each data packet `|Pd|31|...|`: tt2k (8B LEint) + per-var
values in header order, NULLs -> NaN fill. ~34607 packets for the full table.

## Re-confirm live state before coding

Metadata drifts. Re-run the queries in this file (sandbox disabled) before
implementing, and treat the live DB as truth over this snapshot.
