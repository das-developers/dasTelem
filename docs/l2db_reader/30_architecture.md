# Architecture: components, merge, real-time

> STATUS (2026-06-06): IMPLEMENTED & live-verified.  Components, batch k-way
> merge, AND the real-time path are done (TableReader/DbStreamer live in
> dbstream.d, NOT the dbase.d stubs this doc references).  -w (live tail) and -r
> (natural-cadence replay) are orthogonal, mirroring the L1 reader; LISTEN-first
> / data-driven catch-up / socket-select / per-table-high-water re-query /
> arrival-order emit are all built and exercised by test/l2db_reader_realtime.sh.

Target module: `src/dastelem/dbstream.d` (finish it) + `scripts/dastlm_l2db_reader.d`
(fix main). The existing `DbStreamer`/`RtDbReader`/`TimeQueryInfo` in dbstream.d
are scaffolding stubs: `timeQueryInfo()` returns an empty struct,
`DbStreamer.popFront()` is a TODO, the big var query just `writeln`s rows,
`RtDbReader`'s ctor is empty. Finish/replace them per this design.

## Component responsibilities

```
                tset_* metadata (read once at startup, execParams/binary)
                                  |
                                  v
  DbStreamer  (output range: front/empty/popFront -> ubyte[] for flushBinWriter)
    - reads collection/dataset/dim/var/prop rows; builds frames + DsEmitters
    - emits |Sx| (stream props + <frame>s) then ALL |Hx| up front
    - owns N TableReaders; runs the merge (batch strict / realtime arrival)
    - routes each row -> its DsEmitter -> one |Pd| packet into the out buffer
       |                                   |
       | owns                              | owns
       v                                   v
  TableReader (1 per dataset+instance)   DsEmitter (1 per dataset)
    - TimeQueryInfo: query, sTimeCol,      - ordered coord + data dims/vars
      timeformat, dtBeg, dtEnd, nRowTag    - header() -> |Hx| XML (built once)
    - small page buffer; bounded re-query  - emit(Row) -> |Pd| bytes, vars in
      `tt2k >= hw AND tt2k < end LIMIT pg`    header order, NULL -> fill
    - per-table high-water; own LISTEN     - holds VarEmitter[]
    - front = typed Row tagged with l2id        |
    - N=1 and N>1 identical                      v
                                          VarEmitter (1 per param+use)
                                            - source col(s), semantic, units,
                                              out enc/len, comps, fill bytes
                                            - write(Row, buf): typed value(s) or
                                              fill on NULL; reuse Item/fillBytes
```

- **TableReader** = the L2 analog of `Lv0DbReader` (dbase.d ~439) but
  typed-column and SINGLE-table (no union; the merge is above it). Encapsulates
  paginated re-query + per-table high-water + optional LISTEN so batch and
  real-time look identical to the merger. Model its query/notify lifecycle on
  `Lv0DbReader._issueQuery` (~462), `_setNotifications` (~505), `_listen`
  (~523), but with `execParams` binary typed columns instead of a packet blob,
  and HALF-OPEN range (`< end`, not L1's `<= end`).
- **VarEmitter** = pure row->bytes for one variable. Knows nothing about
  streams. Reuse `Item`, `fillBytes`/`fillValue` (encode.d ~258/344) and the
  `_encodeItem` value-writing logic (encode.d ~840) -- but driven by a typed DB
  column value, not a channel decoder. NULL -> fill bytes.
- **DsEmitter** = one dataset's header + per-row packet assembly. Builds the
  `<dataset>...</dataset>` XML once (mirror codec.d `_mkHeader`/the XML writers
  at ~1113/1216/1334/1343/1784 for the exact element forms). Variable order in
  header MUST equal byte order in emit().
- **DbStreamer** = orchestration, stream framing, the merge. Range interface:
  `front` = current output buffer, `popFront` produces the next one,
  `empty` when done. Wire into `streamer.stream(reader).tee!(...).flushBinWriter`
  exactly as `dastlm_l2db_reader.d` main already sketches (~236-247).

## The merge

N=1 is the degenerate case; never branch on it. Keep current head row of each
TableReader.

- **Batch (no -w):** strict k-way merge. Pop the globally-earliest head across
  readers (linear min over N is fine, N small), emit, advance that reader. A
  reader with an empty-but-not-exhausted buffer must be refilled (its bounded
  query returns promptly) before deciding the min -- correctness requires it.
  Output is fully time-sorted.
- **Real-time (-w):** arrival-order. Do NOT block on an absent head. Block on
  the NOTIFY socket; when a table signals, drain its new rows (`tt2k > hw`,
  in the table's own time order) and emit immediately. Cross-dataset
  out-of-order is expected and fine (different plots). This is why a fast 1/s
  table and a slow 1/min table each update at their own native cadence; a
  strict merge would throttle BOTH to 1/min (the trap -- see below).

WHY two disciplines: "wait for all heads" is correct only when the missing head
is guaranteed to arrive in ~ms (batch, finite DB query). In real-time the
missing head might be a minute away; waiting = the bug. So batch waits,
real-time never does.

## Connection + page model (locked)

ONE connection. Paginated bounded re-query per TableReader. Page is a CEILING
not a floor: each `... LIMIT page` returns whatever exists now (often 1 row in
the live tail); emit it immediately, never wait to fill a page (that would
re-introduce the latency the arrival-order design exists to avoid). Page size
only matters for the historical catch-up burst; a fixed default (~1000) with no
flag for milestone 1.

Rejected: N connections (connection multiplication) and server-side DECLARE
CURSOR x N (long-held txn fights real-time, pins a snapshot/blocks vacuum).

## Real-time lifecycle (the order matters)

1. Emit |Sx| + all |Hx| up front.
2. `LISTEN <table>` on every participating table FIRST (before any data query)
   -- else NOTIFYs that fire during catch-up are lost and those rows stall.
   Channel name = the table name (trig_notify in common.sql does `notify
   <TG_TABLE_NAME>`, no payload, FOR EACH STATEMENT).
3. Drain history per table until its bounded query returns `< page` (caught up
   to current end of table). Boundary is DATA-driven, not wall-clock -- no
   client/DB clock skew worries.
4. Loop: `select()` on the connection socket; on wake, consumeInput, drain all
   queued notifies; for each signaled table re-query `tt2k > hw` and emit.
5. NOTIFY is a DOORBELL, not data: never trust its contents/count. The `> hw`
   re-query is the source of truth, which makes us immune to FOR-EACH-STATEMENT
   firing (bulk insert = one notify, many rows) and to Postgres notify
   coalescing (dup notifies on a channel collapse). High-water is PER-TABLE.

## Time semantics

- Range half-open `[beg, end)`: `tt2k >= beg AND tt2k < end`. (L1 uses closed
  `<=` -- a bug; do not copy.)
- `now` and `forever` are legal boundary times (DSN NERT idiom). Mirror L1's
  handling (`dastlm_l1db_reader.d` ~243): `now` -> `DasTime("now")`; `forever`
  -> a far-future end (L1 uses now+1yr). For -w, `forever` = unbounded live
  feed; otherwise END is the per-table data-time ceiling (stop a table once a
  row `tt2k >= END` is seen).
- Use `DasTime` (UTC) not `SysTime`. tt2k is TT2000 int8.

## main() fixes (dastlm_l2db_reader.d)

- Wire `-w`/`-r` (wait/realtime) options -- currently `bWait`/`bRealTime` are
  declared but never set from getopt (~67). Add them like the L1 reader.
- The NoData-on-empty check (`uPktsOut < 2`, ~259) is BATCH-ONLY. Under -w,
  zero initial packets is normal (keep listening); do not emit NoData.
- The `-L` listInfo path (~391) is the most finished code -- reuse its queries
  for the metadata reads.

## Reuse map (clean leaf helpers only; do NOT pull in the L0 codec)

FROM das2.producer: `getRdrOpts`, `StreamFmt`, `StreamExc`, `ProdException`,
`Property` + `Property.toXmlStr!SF()`, `writeStreamHeader`, `flushBinWriter`,
`writeException`, `LE`/`BE`.
FROM encode.d: `Item`, `fillBytes`/`fillValue`, the value-encoding switch in
`_encodeItem` (~840), encoding-type helpers; the das2 `_expandVecDims`/
`_addCompDims` transforms (codec.d ~720) when doing das2 later.
FROM dbase.d: `Connection`, `QueryParams`, the `query` helper (~52),
`execParams`, `rangify`, `as`; the notify/socket pattern from `Lv0DbReader`.
FROM codec.d: READ `_mkHeader` and the XML writers for the exact element forms
to mirror -- but write a fresh L2 emitter; do not entangle with `DsCodec`
(templated on L0PKT, packet-channel welded). codec.d "needs refactoring later,
not tonight" -- leave it.
