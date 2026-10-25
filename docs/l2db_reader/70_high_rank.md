# High-rank table datasets (rank >= 2) -- design / forward plan

> STATUS (2026-06-10): FIXED RANK-N IMPLEMENTED.  The `_resolveEncodings` inner-
> shape hard stop is lifted; the reader emits general rank-N (`index="*;a;b;..."`),
> consumes `datasrc='seq'`->`<sequence>` and `'vals'`->`<values>`, reads a bulk
> multi-axis array column (flat 1-D, wire order), and das2 hard-stops on rank>=2.
> The dataset-level `index=`/`rank=` are computed from member-var shapes.  Fixture:
> `UT_L2_RANK` in test_setup.sql (EPD-shaped); driver: `test/l2db_reader_high-rank.sh`.
> STILL DEFERRED: ragged (variable items/packet, `*` inner axis) emit -- cleanly
> rejected for now; and multi-column high-rank (one array per component).
> Companion: `60_vectors_and_waveforms.md` (the vector/waveform model + the
> canonical adjacency rule this builds on).  das3-ICD feedstock.

## Why

A geometric vector is rank-1 (components are *internal*, not an external index).
True high-rank datasets carry one or more internal sample axes: waveforms
(rank-2), spectrograms, particle distributions, and the worked example here, the
ionospheric sounder.  No one is likely to put one in an L2 `tset` table -- but if
they do, the reader should handle it rather than mangle it.

## Worked example: the AIS sounder (`../../das2C/test/ex12_sounder_xyz.d3t`)

`<dataset name="ais" rank="3" index="*;160;80">` -- each record is a
160 (frequency) x 80 (altitude) array = 12,800 values.  Decomposed by what
actually varies:

| quantity              | varies over     | das source        | per-row in DB |
|-----------------------|-----------------|-------------------|---------------|
| `time` (UTC)          | record `*;-;-`  | column            | 1 value       |
| `altitude` reference  | record `*;-;-`  | column            | 1 value       |
| `altitude` offset     | alt `-;-;80`    | `<sequence>`      | 0 (metadata)  |
| `frequency`           | freq `-;160;-`  | `<values>`        | 0 (metadata)  |
| `sounder_return`      | rec x freq x alt `*;160;80` | column (array) | 12,800 values |

The key economy: only the genuinely per-record quantities are columns.  Frequency
(160 constants) and the altitude offset (an 80-step sequence) are *dataset
constants*, stored once in `tset_ds_var_t` via `datasrc='vals'`/`'seq'`, never
repeated per record.

## What the reader needs (all currently deferred)

1. **Rank >= 2 emit** -- honor `tset_ds_var_t.shape` / `index="*;a;b"`; today
   `_resolveEncodings` rejects any inner shape axis > 0.
2. **`datasrc='seq'` and `'vals'`** -- the schema already allows them; the reader
   consumes only `'col'` (milestone 1).  `seq` -> `<sequence minval interval>`,
   `vals` -> `<values>` from `tset_ds_var_t.vardata`.
3. **A bulk multi-axis array column** -- the 12,800-element return per row.

## DB expectations to put on `tset` users (the contract)

- **One row-major array column for the bulk, in das3 wire order.**  The
  fastest/innermost das axis must be the last (contiguous) PG subscript -- the
  same "canonical adjacency rule" as vectors/waveforms (see 60).  So
  `smallint[160][80]` (altitude contiguous) matches `index="*;160;80"` and
  streams in place, no transpose.  A 1-D `smallint[12800]` flattened the same way
  plus the `shape` metadata is the simpler-for-the-reader alternative; pick one
  and state it.  (OPEN: dpq2 multi-dim array read vs 1-D flat -- favor whichever
  the fork reads cleanly.)
- **Only per-record quantities are columns; constant axes are `seq`/`vals`.**
  Don't make users store a 160-wide frequency row 12,800 times.
- **The stored value IS the value in the declared units; the reader applies no
  scale/offset.**  This is where compact storage lands: `int2` is 1/6 the size of
  the example's utf8 reals, but only legal if the quantity is meaningful as an
  integer in its unit -- e.g. store the return as `dB` (`int2`, log-scaled), not
  raw linear `V**2 m**-2 Hz**-1`.  Stored-int + scale/offset -> physical is a
  separate calibration feature, explicitly out of scope here.
- **Time**: rank doesn't change time handling -- the sounder's `time` is a UTC
  string, already covered (see 50; `varchar(N)` -> utf8, `timestamp` -> us2000).

## Test plan (when built)

Extend `test/l2db_reader_high-rank.sh` (today a stub): a `UT_L2_RANK` sounder-like
fixture (time + alt_ref columns + a `smallint[F][A]` return column + `seq`/`vals`
metadata), stream it as das3 and byte/shape-check against `ex12_sounder_xyz.d3t`;
confirm das2 hard-stops (no rank>=2 representation).
