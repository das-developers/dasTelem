# das3.0 wire/XML contract to emit

> STATUS (2026-06-04): IMPLEMENTED.  The das3 emitters produce this contract
> (validated with das_verify).  KEEP -- best consolidated das3 wire-format
> reference; direct feedstock for the das3 ICD.

Ground truth = the validated L1 outputs in `dastelem/tmp/*.d3b` and the XSDs in
`../../das2C/schema/das-basic-stream-ns-v3.0.xsd`. Everything here was distilled
from those. When in doubt, diff your output against the tmp samples and run
`das_verify` (das2py). Reuse das2.producer primitives where they exist; do not
hand-roll what is already verified.

## Packet framing

Each stream object is length-prefixed: `|<TAG>|<id>|<len>|` then `<len>` bytes
of content.

- `|Sx||131|`   stream header. Tag `Sx`. id field EMPTY. 131 bytes of XML.
- `|Hx|71|2156|` dataset header. Tag `Hx`. id = dataset packet id (= `l2id`).
  2156 bytes of XML.
- `|Pd|71|...|`  data packet. Tag `Pd`. id = same `l2id`. binary payload.

Tag taxonomy (OBSERVED; CONFIRM against the framing writer in das2.producer
during impl): 2nd char `x` = text/XML content, `d` = binary data. `S`=stream,
`H`=header, `P`=packet. `len` is the byte length of the content that follows.

Framing is produced by das2.producer helpers, not by hand. The stream header is
written by `writeStreamHeader!SF(_outBuf, _streamProps, pFrame)` (see codec.d
~516). For dataset headers and data packets, study how codec.d/DsCodec builds
content into an `Appender!(ubyte[])` and how it gets length-prefixed
(`writePackets` codec.d ~1005, and the `|Hx|`/`|Pd|` emit path). REUSE that
framing; the encoder's job is to produce correct content bytes + the id.

## Stream header `|Sx|`

```
<stream version="3.0" type="das-basic-stream">
  <properties>
    <p name="title">...</p>
    <p type="datetime" name="dasTelem_revdate">2025-12-01</p>
    ...
  </properties>
  <frame name="GSM" body="EARTH" fixed="false">
    <properties><p name="summary">...</p></properties>
  </frame>
</stream>
```

- Collection-level properties (`tset_prop_t`) become stream `<properties>`.
- One `<frame>` per distinct frame referenced by any vector var in the stream.
  Map from `cal_frame_t`: `name`=frame, `body`=refbody, `fixed`=bodyfixed.
  (GSM row: refbody=EARTH, bodyfixed=f -> `<frame name="GSM" body="EARTH"
  fixed="false">`.) Frame `<properties>` come from `cal_frame_prop_t`.
- Emit `|Sx|` first, then ALL `|Hx|` dataset headers, then data. Decided:
  get the full schema to the consumer immediately, even datasets that never
  produce a packet in range.

## Dataset header `|Hx|`

```
<dataset name="BDC_ROI" plot="cartesian2d" rank="2" index="*;128">
  <properties> ... </properties>          <!-- tset_ds_prop_t -->
  <coord axis="x" name="time" physDim="time">
    <properties> ... </properties>        <!-- tset_ds_dim_prop_t -->
    <scalar use="offset"    semantic="integer"  storage="long" index="-;128" units="ns">
      <sequence minval="-1875000" interval="7812500" />
    </scalar>
    <scalar use="reference" semantic="datetime"                index="*;-"   units="TT2000">
      <packet numItems="1" itemBytes="8" encoding="LEint" fill="-9223372036854775808"/>
    </scalar>
  </coord>
  <data name="bdc" physDim="B" frame="TS2_MAG">
    <properties> ... </properties>        <!-- tset_ds_dim_prop_t + var props -->
    <vector components="3" use="center" semantic="real" index="*;128"
            system="cartesian" sysorder="0;1;2" units="nT">
      <properties> ... </properties>      <!-- tset_ds_var_prop_t -->
      <packet numItems="384" itemBytes="8" encoding="LEreal" fill="NaN"/>
    </vector>
  </data>
</dataset>
```

`<dataset>` attributes:
- `name` = dataset name (`tset_ds_t.dataset`).
- `rank` = number of EXTERNAL indices. For KhT = 1 (`index="*"`). For waveform
  L1 = 2 (`index="*;128"`). Internal vector components do NOT count.
- `index` = the external shape. `*` = "fills the container" (grows with the
  stream in index 0; a variable-length packet in later indices). `N` = fixed.
- `plot` = derived from the set of coordinate `axis` letters. codec.d
  aCoOrder = ["x","y","ρ","r","θ","φ","z","a"] (dbstream/codec ~549). x,y,z ->
  cartesian2d/3d; ρ,φ,z -> cylindrical; r,θ,φ -> spherical. KhT has only x ->
  cartesian2d. MIRROR codec.d `_mkHeader` plot/rank/index derivation
  (codec.d ~1113); do not reinvent.

Containment: `<dataset>` -> `<coord>`/`<data>` (physical dims) -> `<scalar>`/
`<vector>` (variables, one per `use`) -> `<packet>`/`<sequence>`/`<values>`.

`<coord>` vs `<data>`: `tset_ds_dim_t.coord=true` -> `<coord axis="..."
name=... physDim=...>`; `coord=false` -> `<data name=... physDim=... frame=...>`.
`physDim` = pdim, `name` = param. `axis` only on coords. `frame` on `<data>`
(and the vector inside) when the var has a frame.

Variable element order in the header == byte order in the data packet. Pick a
deterministic order and pack bytes in exactly that order. (L1 emits coord
offset before reference; emit vars per dim in a fixed `use` order.)

## Variable index shape

`index` on a var has one position per dataset rank. Values:
- `*`  fills the container (end of stream / end of packet).
- `-`  this index is meaningless to this variable (not a function of it).
- `N`  fixed size N.

KhT (rank 1): every var is `index="*"`. Waveform example (rank 2): reference
time is `index="*;-"` (per record, not per sample), offset is `index="-;128"`
(per sample, not per record), data vector is `index="*;128"` (both).

## `<scalar>` / `<vector>` attributes

`VarRole` (the legal `use` values, XSD ~401): center, offset, average, count,
min, reference (AKA the min), max, width, std_dev, min_error, max_error, norm.
All of KhT's uses (reference/offset/center/std_dev/norm) are legal.

scalar: `use` (default center), `units` (required), `semantic` (required:
bool|datetime|integer|real|string|pixel), `storage` (byte|...|float|double|
string|struct), `index` (required).

vector: same + `components` (1..3), `system` (cartesian|cylindrical|spherical|
centric|detic|graphic), `sysorder` (e.g. "0;1;2"), `refSurface`.
- A 1-component vector is legal (e.g. EFI EHF `components="1" sysorder="0"`);
  unspecified components take defaults (0 for cartesian; R=1 for cyl/sph -- see
  `das_compsys_*` in das2C/das2/vector.c, .h).
- Map from `tset_ds_var_t`: `comps`->components, `compsys`->system,
  `dirs`->sysorder (the dirs array {0,1,2} joined by ;), `cnames`->`<p
  name="compLabel" type="stringArray">Bx By Bz</p>`. `cal_compsys_t` gives the
  standard direction symbols per system (cartesian dirs={x,y,z}).

## Value source elements (exactly one per var)

- `<packet numItems= itemBytes= encoding= fill= valTerm= itemsTerm=/>` -- data
  arrives in the data packet. numItems = values per packet for this var
  (scalar=1, vector=components, waveform=samples*components). itemBytes = bytes
  per value. encoding (below). fill = the fill string.
- `<sequence minval= interval=/>` -- generated arithmetic sequence; no bytes in
  the packet (e.g. the waveform offset times). For L2, only relevant if a var
  is `datasrc='seq'`. KhT is all `datasrc='col'` -> all `<packet>`.
- `<values>...</values>` -- inline literal values in the header (datasrc='vals').

## Encoding selection (semantic + source SQL type -> encoding/itemBytes/storage)

EncodingType (XSD): byte|ubyte|BEint|BEuint|BEreal|LEint|LEuint|LEreal|utf8|
png|jpeg|none. Emit little-endian (host is LE). Derive from the column's SQL
type, preserving source precision (faithful + bandwidth-cheap):

- TT2000 / tt2k int8, semantic=datetime -> encoding=LEint, itemBytes=8,
  units="TT2000". fill = long.min (-9223372036854775808).
- float4 -> LEreal, itemBytes=4, storage="float", fill="NaN".
- float8 -> LEreal, itemBytes=8, storage="double", fill="NaN".
- int4   -> LEint,  itemBytes=4, fill=int.min.
- int8   -> LEint,  itemBytes=8, fill=long.min.
- int2   -> LEint,  itemBytes=2.
- string -> utf8 (variable length; see encode.d VAR_ITEM_LEN handling).

Cross-check encode.d `fillBytes`/`fillValue` (encode.d ~258,344) and reuse for
fill bytes. Do NOT upcast float4->double "to be safe"; the L1 MAG vector is
itemBytes=8 only because L1 calibration produced doubles -- KhT columns are
float4, so itemBytes=4.

## NULL / fill

SQL NULL -> write the var's `fill` bytes for that value. The KhT std_dev columns
(p_dens_sd, velocity_sd, dyn_pres_sd, clock_ang_sd, cone_ang/cone_ang_sd) are
currently ALL NULL -- the built-in test that the encoder emits fill cleanly for
null-valued reals (fill = NaN for LEreal). Use execParams (binary) and check
`row[col].isNull` before `.as!T`.

## Properties XML

Observed forms: `<p name="label">value</p>` (string, no type attr) and
`<p type="datetime" name="dasTelem_revdate">2025-12-01</p>`,
`<p type="real" name="validMax">75000</p>`,
`<p name="compLabel" type="stringArray">Ex Ey</p>`.

`tset_*_prop_t.ptype` codes: b,ba,dt,dtr,dta,i,ir,ia,r,rr,ra,s,sa
(bool/datetime/int/real/string; suffix a=array, r=range). These map to the
das3 `type=` attribute. REUSE `Property` + `Property.toXmlStr!SF()` from
das2.producer (used in codec.d as `prop.toXmlStr!SF()`, and
`toXmlStr!(StreamFmt.v30)("y")` for das2 axis tagging) -- it already produces
the verified `<p type= name=>` form. Build `Property` from prop rows via the
`_toProp(row)` pattern in dbstream.d (~26). Do NOT hand-roll property XML.

## das2 v2.2 divergence (LATER, after das3 proven)

- No `<vector>`: split a vector dim into N scalar planes (one per component).
  See codec.d `_expandVecDims`/`_addCompDims` (~720) -- reuse the transform.
  A multi-component vector COORDINATE cannot be expressed in das2 (throws).
- No strings.
- TT2000 -> US2000 conversion (encode.d `encode()` ~990 does
  `UNIT_US2000.convert(..., UNIT_TT2000)` for SF==v22).
- Legacy reference+offset waveform trick: a 1-component waveform can be emitted
  ref+offset to save bandwidth IFF you also write `renderer=Waveform` into the
  STREAM header. (das3 routes around this cruft; das2 must emulate it.)
- Datasets with rank >= 3, or rank 2 with internal indices, have NO das2
  representation -- that is why das3 exists. HARD STOP (stream exception +
  non-zero exit); see the hard-stop policy in 00.

## Validation

Every output: `das_verify <file>` must pass. Byte-diff the header against the
matching-shape tmp sample (KhT vector+frame ~ ts2_ql_mag_bdc-roi_2025-12-25.d3b;
plain scalars ~ any). Strip binary for visual XML inspection with:
`LC_ALL=C grep -aoE '<[^>]+>|[^<>|]*</[^>]+>' FILE | sed -n '/<dataset/,/<\/dataset>/p'`
