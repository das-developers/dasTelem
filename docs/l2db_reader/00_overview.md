# L2 DB reader -- design record (overview)

> STATUS (2026-06-04): IMPLEMENTED (milestone-1).  Scope + locked decisions are
> realized in src/dastelem/{dbstream,dbtime}.d and the auto-memory
> (project_l2db_reader).  Historical entry point; for what is still OPEN read
> 30 (real-time), 40 (remaining slices), 50 (time close-out), 60 (waveforms).

Audience: future-me (Claude) implementing `scripts/dastlm_l2db_reader.d`. This
is not user docs. Imperative, dense, whys preserved so the reasoning survives
context loss. Read this file first, then the others in this directory.

## What this is

`dastlm_l2db_reader` streams already-calibrated SQL table data as das3.0 (and
later das2.2) streams, driven entirely by the `tset_*` metadata tables. It is
the L2 analog of `scripts/dastlm_l1db_reader.d`, but for table rows instead of
CCSDS packets. Two binaries from one source via `version(das2|das3)`:
`dastlm_l2db_reader` (das3) and `dastlm_l2db_reader2` (das2). das3 is the
reference and drives the design; das2 is a legacy adaptor done last.

The point of dasTelem: the choices that normally live in procedural telemetry
code live in DB tables instead. This reader is a pure translator from those
tables + the row data to a legal das stream. No telemetry decisions in the
code.

## Scope (milestone 1) vs not-now

IN: external rank-1 datasets, one internal geometric-vector index (e.g. a GSM
3-vector), multiple `use` aspects per dimension, heterogeneous multi-dataset
streams, real-time (`-w`) streaming via LISTEN/NOTIFY, batch time-sorted
streaming.

NOT NOW (architect for it, do not build): external rank >= 2 (the L1 MAG/ACI
shape, `index="*;128"` etc -- internal *sample* indices); ragged internal
indices; das2 output (after das3 proven); watermark/bounded-lateness ordering;
multi-instance single streams (blocked on a schema fix, see Known bugs).

KhT (`Conditions`/`SW_KhT`) is the TEST FIXTURE, not the goal. Build the general
engine; KhT falls out as the N=1, rank-1 case. "May we not write temporary
code." Homogeneous single-table is the degenerate case of the heterogeneous
engine, never a separate path.

## Locked decisions (the spec)

1. Direct **encoder**, not a codec: no decoder companion, no JSON-IR. (The L1
   JSON-IR exists only so on-orbit tools can drive the codec from disk configs
   without postgres; all L2 data is in the DB, so skip it.) Reuse only clean
   leaf helpers (see 30_architecture.md "Reuse map").

2. **Composition is per-dimension, by role, consumer-side. The encoder never
   composes.** reference+offset -> value, center = value, min/max/width/std_dev
   = aspects, norm = magnitude. This holds in BOTH `<coord>` and `<data>` dims.
   `tset_ds_dim_t.coord` + `axis` ONLY decide `<coord axis=>` vs `<data>`
   rendering and plot-axis assignment -- NOT whether composition happens. So
   the encoder emits each var with its `use=` role and adds nothing; the
   consumer composes. (An earlier "compose iff coord=true" rule was wrong.)

3. A geometric vector is NOT an extra dataset index. It is one `<vector
   components=N system= sysorder=>` carried as the item's internal size; stream
   `rank`/`index` count EXTERNAL axes only. KhT is therefore external rank-1
   (`index="*"`) with a 3-component vector var.

4. Heterogeneous interleave: a stream = one COLLECTION's datasets x instances.
   das3 packet ids (`l2id`) tag each dataset; the format interleaves natively.
   L1's SQL `UNION` merge does NOT generalize (L2 tables are schema-different),
   so the merge moves client-side into a k-way time-merge over per-table
   cursors.

5. Two merge disciplines: batch (no `-w`) = strict k-way merge -> time-sorted.
   real-time (`-w`) = arrival-order: emit a table's new rows the instant its
   NOTIFY fires; cross-dataset out-of-order is fine (different plots). Never
   block the fast table on the slow one.

6. All `|Hx|` dataset headers emitted up front, after `|Sx|`, before any data.

7. Connection/cursor: paginated bounded re-query, ONE connection. Page is a
   ceiling not a floor -- emit what each query returns immediately.

8. Range half-open `[beg, end)`. `now` and `forever` are legal boundary times
   (DSN NERT idiom). END = per-table data-time ceiling.

9. **Hard stop on structural faults (Dude, 2026-06-06 -- REVERSES the earlier
   "skip what you can't emit, never fail the whole stream" rule).** Ground data
   processing: a silently-short stream looks like success and the missing data
   "just doesn't show up", while hidden stderr warnings go unread. So a
   STRUCTURAL fault -- detected at STARTUP: a dataset with no vars, no datetime
   coordinate, an unsupported/unbounded (text) time-column type, or a
   das2-incompatible shape -- THROWS, which `main` turns into a client-visible
   `|Ex|` plus a NON-ZERO exit (NoData stays exit 0). Per-ROW data faults (NULLs,
   wrong-length arrays) are different: fill + warn + keep streaming. Rule:
   startup = structural = stop; row = data = continue. `-D` scopes around a
   known-broken dataset; the real fix is the `tset_*` metadata.

## Known bugs filed (do not re-discover)

- `../../sci_base/bug_kht_convect.md`: KhT mis-files `mp_convect` as time/offset
  in the `time` dim, so the consumer composes `tt2k + mp_convect` and shifts
  every timestamp ~3098 s. The reader is correct; the data is wrong by design
  until upstream applies the metadata fix. WHEN TESTING KhT TIMES, expect this
  shift unless you locally re-register mp_convect to its own dim.
- `../bug_l2id_stream_uniqueness.md` (+ CLAUDE.md "Level 2 stream packet IDs"):
  `tset_ds_inst_t.l2id` lacks `unique(collection, l2id)`. Multi-instance
  streams can collide on packet id. The reader ASSUMES collection-unique l2id;
  safe today because every loaded collection streams one instance.
- L1 `dastlm_l1db_reader` uses a CLOSED range (`tt2k >= beg AND tt2k <= end`)
  in `Lv0DbReader._issueQuery` (dbase.d ~487). House convention is half-open
  `[beg,end)`. Log/fix when next touching the L1 reader; do NOT copy it into L2.

## Environment gotchas

- psql to the live DB needs the sandbox DISABLED (network unreachable inside
  it; `harlak.priv` is whitelisted but still blocked). Use
  `dangerouslyDisableSandbox: true`:
  `psql -U tlm_reader -d tracers_sci -h harlak.priv -p 5433`.
- Build via `cd GIT_ROOT/deps && make dastelem` (or `make dastelem_distclean &&
  make dastelem`). NOT dub directly, NOT in-tree make. Same for das2C/das2py.
- dpq2 footgun: `conn.exec(sql)` returns TEXT format; `.as!long`/`.as!int` throw
  "Format of the column is not binary". Use `execParams` (binary results) so
  `.as!T` works -- the L2 reader reads typed column values, so use execParams
  throughout, not exec.
- Times: prefer `DasTime` (structurally UTC) over `SysTime`. tt2k columns are
  TT2000 int8.
- Source comments: tabs, one space after periods, no em-dashes, no unicode >127
  in English comments. AUTHOR line attribution when Dude co-edits.

## Doc map

- 10_das3_contract.md  -- the exact wire/XML byte contract to emit (from das2C
  samples + XSD). The reference to consult while coding the emitters.
- 20_metadata_to_stream.md -- how `tset_*` columns drive output; the
  composition/coord rules; the KhT worked example end-to-end.
- 30_architecture.md   -- components (TableReader/VarEmitter/DsEmitter/
  DbStreamer), data flow, the merge, real-time, connection/page, reuse map,
  what to finish in the existing scaffolding.
- 50_time_handling.md   -- time units/epochs, the comparison key, and the
  storage-flavor -> wire mapping (tt2k/us2000/MJ1958/timestamp/varchar). DONE.
- 60_vectors_and_waveforms.md -- vector vs waveform model, the canonical
  adjacency rule, das2-vs-das3 shape representation.
- 70_high_rank.md       -- FORWARD: rank>=2 (the sounder), seq/vals sources,
  bulk array columns, DB storage expectations.  The one un-built 0.7 milestone.
- 90_next_steps.md      -- current status + what's left.
