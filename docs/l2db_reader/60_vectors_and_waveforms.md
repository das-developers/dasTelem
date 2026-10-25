# Vectors, waveforms, and internal-index storage (L2)

> STATUS (2026-06-04): PARTIAL / KEEP.  Scalars + geometric vectors (both
> N-column and bulk-array forms) IMPLEMENTED & validated; waveforms / rank-2
> DEFERRED (and safeguarded against in the reader).  Holds the waveform model
> for the future, the canonical adjacency rule (formalized nowhere else), and
> das3-ICD feedstock.

The L2 metadata model mirrors (and simplifies) L1's `ds_*`. This file pins the
rules worked out 2026-06-04 so they don't live only in chat/comments. Authority
for the underlying das model: das2C `variable.md` ("strided assumption"),
`vector.h` (`das_geovec` `dirs` component order), and codec.d `_mkHeader`.

## Principle: metadata declares interpretation, not the bytes

A `real[]` cell is identical on the wire whether it is a 3-component vector, a
1024-sample waveform, or a 3072-element vector-waveform. The reader CANNOT and
must not guess from the column. The `tset_*` metadata DECLARES the shape; the
reader is a faithful translator. (Same principle that governs scalar fill,
composition, etc.)

## The canonical adjacency rule

> Any data item with internal indices -- vector components, string bytes,
> waveform samples -- must store those internal items contiguously along the
> FASTEST-VARYING (innermost) axis.

PostgreSQL arrays are row-major (C order): the LAST subscript is contiguous.
Therefore a bulk array must put the innermost das index in its last PG
subscript. For a vector-waveform that means `real[sample][component]` -- laid
out `x0,y0,z0, x1,y1,z1, ...` -- components adjacent within each sample. This is
also the das3 wire order (vector components innermost per sample), so a bulk
buffer streams in place with no transpose.

## Vector marker (orthogonal to waveform)

A variable is a geometric vector iff `comps > 1` with `compsys` + `dirs` set
(and `cnames` for labels). `comps` is capped at 3 (item.d "Minkowski" note).
External stream rank is NOT increased -- a vector is the item's internal size.

Two legal source-column arrangements (Dude's rule, inverting L1 `iUseMap`):
- **N scalar columns**, one per component (`vardata` length == `comps`); reader
  reads each and interleaves in `dirs` order. KhT `b_gsm` = `{bx,by,bz}`.
- **One bulk array column** (`vardata` length == 1, `comps > 1`); each row's
  array carries all components, innermost. SW_SWPC `bdc_gsm` = `real[3]`.

Array-NULL handling (bulk form): whole-NULL column OR a correct-length
all-NULL array are both legal "absent" -> silent fill; only a WRONG-LENGTH
array warns (too few -> fill rest; too many -> drop extras), one WARNING/row.

Vector COORDINATES are legal (das3 `<coord axis=><vector components=>`; SW_SWPC
`location` is a GSM-position 3-vector coord). das2 cannot express a vector
coordinate -> reject.

## Waveform marker (orthogonal to vector)

A variable is a waveform iff its `shape` has a non-trivial INNER (sample) axis.
`shape` is `{record, sample}` (mirrors L1):
  - record slot: `1` -> "*" (per record), `0` -> "-" (not a function of record)
  - sample slot: `N` -> fixed N, `0` -> "-", (`*` for ragged/variable)
L1 MSC/BAC: `bac/center {1,1024}` -> `index="*;1024"`; `time/offset {0,1024}`
-> `index="-;1024"`; `time/reference {1,0}` -> `index="*;-"`. (Today's L2
rank-1 vars carry a 1-element `shape={1}` -> `index="*"`.)

Sample offsets (the yTags):
- **Uniform cadence** -> `datasrc='seq'`, `vardata={minval,interval}`,
  `shape={0,N}`. Zero per-row storage. L1 BAC: `{77_000, 488_281}` ns. das3
  `<sequence>`, das2 `<yscan yTags=>`. THE COMMON CASE, do first.
- **Per-record variable yTags** -> `datasrc='col'`, an array column, `shape={0,N}`.
  Rarer; later.

A var can be BOTH vector and waveform (L1 BAC: 3 comps x 1024 samples). Bulk
storage is then `real[sample][component]` (rectangular -> fixed N only; ragged
waveforms must use per-component columns or per-row 1-D + count).

## das3 vs das2

- das3 represents all of the above (vector coords, waveforms via `index="*;N"`).
- das2 (legacy) CANNOT represent: vector coordinates, waveforms only via
  `<yscan>` (rank-2), rank>=3, strings. Out-of-scope shapes HARD STOP under das2
  (stream exception + non-zero exit) -- that is correct (Dude); see 00's
  hard-stop policy.
- das2 DATA vectors DO split into named `<y>` planes (e.g. `b_gsm` ->
  `b_gsm_Bx/By/Bz`); only vector COORDINATES are unrepresentable.
- WAVEFORM KLUDGE (deferred, for when das2 waveforms land): a SINGLE-component
  waveform may be emitted as a `<yscan>` IFF `<properties renderer="waveform">`
  is set in the STREAM header.  It is stream-level, so only valid when a SINGLE
  dataset is streamed -- do NOT set it for a multi-dataset stream.  A real
  kludge (Dude's word), but efficient for common single-sensor cases (one dipole
  antenna, one search coil).  Not Dude's design choice; inherited.

## Reader status (2026-06-04)

Implemented + validated: rank-1 scalars and geometric vectors (both N-column and
bulk-array forms), das3 batch + k-way merge. DEFERRED (rank-2 machinery):
waveforms, per-record yTags, external rank>=2 (e.g. fluid-flow `V(time,
position)` -- two external indices, a vector coordinate is fine but the second
external index is new). SAFEGUARD in the reader: `comps>1` requires `compsys`
(and `comps<=3`); a 2-element `shape` with a non-trivial sample axis is rejected
cleanly as "waveform/rank-2 not yet supported" rather than mangled.
