# dasTelem -- decisions-as-data telemetry framework

dasTelem encodes the choices that normally end up in procedural telemetry
code (packet layouts, field types, calibration, instrument-to-packet
mapping) as populated database tables.  The intent is a queryable, self-
documenting telemetry-handling base that a non-programmer can configure
and extend, including for missions long after the original author.

## SQL files and load order

Load order matters (FK dependencies):

  common.sql     -- roles, support tables, TT2K conversion, version_t,
                    mis_prop_t, merge_t / merge_tbl_t.  Loads first.
  hardware.sql   -- inst_t, inst_model_t, asm_t, asm_member_t.
  level0.sql     -- pkt_base_t, pkt_hdr_t, pkt_type_t, pkt_type_prop_t.
                    Also the l0table() function that names dynamic L0
                    bulk tables.
  level1.sql     -- ds_t, ds_dim_t, ds_var_t, pkt_subcom_t.
  level2.sql     -- tset_* family.  Not yet fully implemented; out of
                    scope for the curate tool.
  quicklook.sql  -- cal_frame_t, cal_compsys_t, cal_var_t.
  monitor.sql    -- mon_*.  Currently a stub.

L0 bulk data tables (l0<inst>_<model>_x<l0id_hex>_t in `public`) are
created dynamically by the l0table() security-definer function in
level0.sql -- they do not appear as named CREATE statements in any
SQL file.

## Roles (defined in common.sql)

  tlm_read    -- SELECT-only on public (group role, non-login).
  tlm_write   -- INSERT/UPDATE/DELETE on public (group role, non-login).
  tlm_logger  -- login role inheriting tlm_read + tlm_write; the
                 telemetry importer connects as this.
  tlm_reader  -- login role inheriting tlm_read; read-only humans.
  tlm_curator -- login role with CREATEDB + tlm_read + tlm_write +
                 CREATE on schema public.  Runs dastlm_db_curate.

`tlm_curator` is deliberately NOT a superuser and NOT a mission-DB
owner -- a typo'd `DROP DATABASE` from this role fails on permission.

## Production-DB safety: IS_TEMPLATE

Production mission databases (tracers_sci, etc.) should be marked
IS_TEMPLATE=true via:

    ALTER DATABASE mission_db WITH IS_TEMPLATE true;

This refuses DROP DATABASE even from a superuser until cleared with
`WITH IS_TEMPLATE false`.  Paired with the non-owner curator role for
layered protection against tired-at-3-AM mistakes.

## DO NOT DROP

- No DROP DATABASE on any mission DB, ever.
- Bulk data tables (l0_*_t) are append-only via importers and merges;
  no DELETE / TRUNCATE in any tool.
- The DROP TABLE lines at the top of each SQL file exist for pre-tag
  development convenience only.  Once a deployment is live, schema
  changes use ALTER TABLE in subsequent SQL or migration files.

## Merge tracking

  merge_t      -- one row per dastlm_db_curate merge invocation.
                  Audit history; src_db identifies upstream source.
  merge_tbl_t  -- one row per table touched per merge run, with
                  rows_inserted / rows_skipped / status / error_msg.

Defined in common.sql.  `dastlm_db_curate`'s ENSURE_MERGE_TABLES_SQL
constant mirrors the schema for self-heal on older deployments -- if
you change one, change both.

See docs/merge_cookbook.sh for the full curate workflow walkthrough.

## Level 2 stream packet IDs (known gap)

A das stream requires packet IDs unique within the stream, and an L2
stream is one COLLECTION's datasets x instances interleaved.  The packet
ID is `tset_ds_inst_t.l2id`, scoped per (collection, dataset, instance)
but with NO `unique(collection, l2id)` constraint.  Two datasets -- or
two instances of one dataset -- can collide on `l2id`, producing an
invalid heterogeneous stream.  Masked today because every loaded
collection streams a single instance.  See bug_l2id_stream_uniqueness.md.
Fix is a collection-scoped uniqueness constraint; the L2 reader assumes
collection-unique `l2id` once it lands.

## D scripts in scripts/

Conventions matching the existing dastlm_* tools:

- Single-file dub: `#!/usr/bin/env dub` shebang + `/+ dub.sdl: ... +/`
  block.  scripts/dastlm_l0db_meta.d is a worked reference.
- Connection lifecycle: `Connection conn = new Connection(...); scope(exit)
  destroy(conn);`
- `import dastelem.dbase: Connection, as` -- this module re-exports the
  relevant dpq2 surface.
- `getCmdOpts` from `das2.producer` for argument parsing.
- `loglevel`, `infof`, `warnf`, `errorf` from `das2.log`.
- Tabs for indentation, one space after periods in prose, no em-dashes.
- AUTHOR block-comment line for files drafted by Claude: "Chris Piker
  <chris-piker@uiowa.edu> via Claude <model> <version>".  Leave
  existing AUTHOR lines alone.
- Help text: ALL-CAPS line on its own in the description string becomes
  an unindented section header (getCmdOpts feature).  Use to keep flag
  list close to the top of `--help`.

## dpq2 footgun

`conn.exec(sql)` returns values in TEXT format.  Calling `.as!long`,
`.as!int`, etc. on a text-format column throws "Format of the column
is not binary" at runtime, even though the value parses fine as a
number.  Use `.as!string.to!T` instead, or switch to `execParams`
(which produces binary results and `.as!T` works directly).

## Pinned dpq2 fork

deps/dpq2 is pinned at a local fork.  Local commits add FORMAT(binary)
COPY support that hasn't been upstreamed; upstream's 60-commit gap
looks likely-breaking for our codebase, so sync is deferred.

This fork does NOT support COPY TO STDOUT (the read side of a binary
COPY pipe).  Programs that need it -- e.g. the COPY-out side of
dastlm_db_curate's merge -- shell out to `psql -c "COPY ... TO STDOUT"`
instead and pump the resulting stdout into dpq2's putCopyData on the
write side.  Goal: contribute COPY-out back to dpq2 eventually and
remove the psql subprocess footprint.
