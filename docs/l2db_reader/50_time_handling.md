# Time handling: units, high-water, cross-table key

> STATUS (2026-06-06): DONE & live-verified.  All comparison-key arms (asLong,
> asDouble, asDasTime) and all storage flavors below are exercised by the
> `unittest`.`UT_L2_TIME` fixtures + `test/l2db_reader_realtime.sh` Phase 4.
> das3-ICD feedstock (epoch/precision notes).

How `dastlm_l2db_reader` handles time coordinates of differing das units across
a heterogeneous merge. Implementation: `src/dastelem/dbtime.d` (with unittests).

## The problem

das time units bake the epoch into the unit, and for UTC the data type (string)
too -- a quirk inherited from das2 (units.h ~38-43): `UNIT_US2000` (us since
2000), `UNIT_TT2000` (ns since 2000, leap-second aware), `UNIT_MJ1958`,
`UNIT_T2000`/`T1970` (s), `UNIT_NS1970`, `UNIT_UTC` (calendar string), etc.

- Within one table no conversion is needed -- compare the time column to itself.
- Across tables (the k-way merge picks the globally-earliest head) a common
  comparison standard is required.

## Precision (the design driver)

A TT2000 nanosecond for 2025 (~8e17) overflows a `double`'s 2^53 (~9e15)
integer-exact range, so a tt2k must NEVER round-trip through a `double` for
ordering (units.d flags this as the "needs long-integer time routines" TODO).
`DasTime` is broken-down (seconds-of-minute fits a `double` easily), so it is
ns-exact for any epoch -- the safe cross-unit key. A US2000 microsecond (~8e14)
*does* fit a `double`, so das2's common epoch is double-safe; tt2k is the one
that is not.

## The scheme

One comparison-key variant is chosen for the WHOLE stream (`chooseVariant`), so
every reader emits the same variant and comparisons are always same-variant:

- all tables share one **integer** epoch (the all-tt2k collection, today's 100%
  case) -> `long`, raw compare, exact, zero conversion.
- all share one **float** epoch (e.g. US2000) -> `double`.
- any mix, or any PG-`timestamp` / UTC-`text` column -> `DasTime` (calendar,
  ns-exact, heavier -- only paid when actually needed).

`TimeKey = SumType!(long, double, DasTime)`; `keyLess` is same-variant.

Per-table high-water stays native: first page `tcol >= $beg`, continuation
`tcol > $lastSeen`, both `< $end`. Bounds travel as text params with an explicit
`::type` cast (`bigint >= $1` with a text `$1` has no operator).

The switch keys on `(das Units, PG storage type from information_schema
udt_name)`: `int8 -> i8epoch`, `float8 -> f8epoch`, `timestamp[tz] ->
pgTimestamp`, `text/varchar -> utcText`.

## Storage flavors -> wire (resolved in `_resolveTimeCol`, dbstream.d)

The time COLUMN's storage and the das WIRE encoding can differ; the mapping:

| PG storage         | das units | wire           | store        | note |
|--------------------|-----------|----------------|--------------|------|
| `int8` (TT2000)    | `TT2000`  | `LEint` 8 raw  | `i8epoch`    | exact-integer, the common case |
| `float8`           | as-declared (`us2000`, `mj1958`, ...) | `LEreal` 8 raw | `f8epoch` | |
| `timestamp[tz]`    | `us2000`  | `LEreal` 8     | `f8epoch`    | see below |
| `varchar(N)`       | `UTC`     | `utf8`, N-byte | `utcText`    | string echoed, space-padded to N |
| `text`             | --        | --             | --           | REJECTED: unbounded, no fixed field width -> hard stop, "use varchar(N)" |

- **`timestamp` == `us2000`.**  PostgreSQL stores `timestamp` as int64
  microseconds since `2000-01-01` -- *the das `us2000` epoch*.  So the reader
  converts in SQL (`(extract(epoch from (col - timestamp '2000-01-01'))*1e6)`)
  and treats the column as `float8`/`us2000`: no D-side conversion, and (das2)
  it writes the double raw, no DasTime round-trip.  `us2000` is double-safe
  (microseconds < 2^53 over [1715, 2285]); that is exactly why `dbtime` makes
  `us2000` the double epoch and `tt2k` (ns ~8e17) the integer-only one.
- **`varchar(N)` strings are echoed, not converted** (das3): the user stored
  strings deliberately, so they appear on the wire as a fixed N-byte utf8
  datetime field (`das_verify` accepts it).  das2, whose `<x>` is always
  `us2000`, parses the string -> us2000 (the one conversion das2 forces).
- **`text` is rejected** because a fixed-width stream field needs a bounded
  width; a `max(length)` pre-scan is a full scan and a lie under `-w` (the next
  row can be longer).  varchar(N) carries the width contract.

## Hard-stop vs continue (ground-data policy)

An unsupported/unparseable time COLUMN is a STRUCTURAL fault, caught at startup,
and HARD STOPS the whole pull (client-visible `|Ex|` + non-zero exit) -- not a
silent skip.  Bad time VALUES in otherwise-valid columns are data points and are
handled per-row (e.g. NULL -> fill).  See apps/dastlm_l2db_reader.d and
60/00 for the full startup=structural=stop / row=data=continue rule.
