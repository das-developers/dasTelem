# dastlm_l2db_reader -- state & what's left

> STATUS 2026-06-12.  Resume with the `project_l2db_reader`,
> `project_l2db_listing_design`, `reference_das_general_streams`, and
> `project_table_classes` memories.  DONE & COMMITTED: milestone 1 (rank-1 das3
> incl. vector coords/data, `-L`/`-t`/`-P`, multi-X, property/`sep`, batch + `-w`/`-r`),
> **fixed-shape rank-N high-rank output**, and the **redesigned `-L` listing**
> (four-enclosure visual language).  `dastlm_l2db_reader2` does the das2 equivalent.
>
> THE 0.7 TAIL (next session, kick straight in): **ragged emit** (variable
> items/packet, `*` inner axis -- representable + cleanly rejected today, the
> reader can be the first *producer*); **multi-column high-rank** (one array column
> per vector component); **`das3_text`** (a das2C utility to dump das3 streams as
> structured text -- the repeatable fixture-ingestion path + value-check oracle);
> **d3x output** (das-basic-doc form -- be the first reader to emit it).  Detail
> below.

## DONE (2026-06-10): fixed rank-N high-rank output

Fixed-shape rank>=2 is implemented (`dbstream.d`): the inner-shape hard stop is
lifted, `shape` drives the per-var `index=`/`numItems` and the dataset-level
`index=`/`rank=`, `datasrc='seq'`/`'vals'` emit `<sequence>`/`<values>`, a bulk
multi-axis `col` array reads flat 1-D in wire order, and das2 hard-stops on
rank>=2.  Fixture `UT_L2_RANK` (test_setup.sql, EPD-shaped: bulk int2[] flux +
vals energy + seq anode + reference/offset time); driver
`test/l2db_reader_high-rank.sh`.  Rank-1 regression (SW_KhT, vectors + ref/offset)
re-verified clean via das_verify.  Design: `60_vectors_and_waveforms.md`,
`70_high_rank.md`.

REMAINING (fast-follow, not yet emitted): ragged / variable-items-per-packet
(`*` inner axis) -- representable in the schema, cleanly rejected by the reader
for now; and multi-column high-rank (one array column per vector component).
Parallel das2C gap: variable items-per-packet *decode* is NOTIMP (das2C#20;
`ex19_cassini_ragged_wfrm.d3t` is xfail) -- the L2 reader can be the first
*producer* once ragged emit lands.

## Other open items (not 0.7 blockers)

- New L2 data tables don't auto-attach the insert-`notify` trigger the way
  `makel0table()` does for L0 (the migration backfills existing ones; the
  L2-table creation path should attach it so it isn't migration-dependent).
- page-size CLI flag (fixed DEFAULT_PAGE=1000); `bad-vecs` unittest-fixture
  registration; honor the `defout` column as the default `-P` output set.
- das2C upstream, to file/track: datetime default-fill non-idempotent
  (`0001`->`2026` round-trip); dataset `plot` attribute round-trips as a `<p>`;
  das2C#20 (variable items-per-packet decode).

## v0.7.0 deployment model (metadata vs bulk -- see `project_table_classes`)

- **Metadata** (all `*_prop_t` incl. `psep`+checks, `tset_*`, roles, `merge_*`,
  the version stamp): delivered by `make init_db`, which drops+reloads from the git
  schema.  Safe on live DBs; never touches bulk tables.  This is the path for the
  `psep` schema -- NOT the migration.
- **Bulk-table triggers** (the one thing init_db can't do): `migrate/
  v0.6.1_to_v0.7.0.sql` backfills L0 `mtime`+`notify` and L2 `notify` onto existing
  bulk tables.  Superuser, per DB; slimmed to bulk-triggers-only.
- **Loaders** must supply `psep` on array-property inserts.  See
  `bug_update_props.md` in sci_base and telem_tis.

## Build / test / live-DB (see `feedback_build_dastelem`)

- Build: genuinely `cd GIT_ROOT/deps && make dastelem` (NOT `make -C` -- the
  Makefile derives lib paths from `$(PWD)`).  Editing das2D needs `make
  dastelem_distclean` first (sourceLibrary cache).
- Live DB: `psql -U tlm_reader -h harlak.priv -p 5433 -d tracers_sci`; the reader
  reads `DASTELEM=postgresql://tlm_reader@harlak.priv:5433/tracers_sci`.
- Validate streams: `../das2py/test_venv/bin/das_verify <file>` (seekable file).
