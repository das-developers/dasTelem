![dasTelem](static/logo.png)

[![build](https://github.com/das-developers/dasTelem/actions/workflows/build.yml/badge.svg)](https://github.com/das-developers/dasTelem/actions/workflows/build.yml)
[![DOI](https://zenodo.org/badge/DOI/10.5281/zenodo.24838772.svg)](https://doi.org/10.5281/zenodo.24838772)

> One das reader per data level for a whole mission? Yea, it's possible.
> Welcome to dasTelem.

Spacecraft telemetry handling where the decisions live in the database.

Most telemetry software turns packets into data with code: packet layouts,
field types, calibrations and the mapping of instruments to packets end
up spread through procedural programs that only their authors can safely
change.  dasTelem stores those decisions as rows in PostgreSQL tables
instead.  The tables can be queried and browsed, and they can be extended
by someone who is not a programmer.  A few general programs read the
rules from the database and apply them to the stored packets.

dasTelem grew out of the ground system for the NASA
[TRACERS](https://tracers.physics.uiowa.edu) mission, where it holds
every packet the spacecraft send down.  It serves Level 0 through
quicklook data as [das](https://github.com/das-developers) streams,
directly or behind a [dasFlex](https://github.com/das-developers/dasFlex)
server.

## How it works

One mission is one PostgreSQL database.  Its tables fall in two groups:

* **Bulk storage**: the packets themselves, one table per instrument
  model and packet type, indexed on time.  Once written they are never
  rewritten.
* **Definitions**: the rules for everything else, in layers that follow
  the data from the spacecraft to the scientist.

| Layer | What the tables say |
|---|---|
| Hardware | the instruments, each hardware model of them (engineering, flight, ...) and the assemblies they fly in |
| Level 0 | the packet types: headers, sizes, time stamps, segmentation, and whether a decompressor is needed |
| Level 1 | how packet bytes become named, typed variables grouped into datasets |
| Quicklook | calibrations from raw counts to physical units, per hardware model, with coordinate frames |
| Level 2 | data that arrive already calibrated, such as solar wind conditions or contact schedules, stored as plain SQL tables |

Because the definitions are separate from the bulk tables, a new version
of the schema and the mission's definitions can be loaded over a live
database at any time without touching the stored packets.

Onboard compression varies too much between instruments for table rules
to describe, so compressed packets are handed to decompressor plugins,
shared libraries named in the Level 0 tables.  See
[docs/plugins.md](docs/plugins.md) for the interface.

[sql/readme.md](sql/readme.md) is an overview of the schema.

## Browsing a mission database

`dastlm_admin` is a small web server that shows the definition tables of
one mission database as linked pages: instrument to dataset to variable
to packet and back again.  It reads as a read-only role by default.

The Level 0 packet types of one instrument:

![Level 0 packet types in dastlm_admin](static/dastlm_lv0.png)

Quicklook calibrations of a magnetometer dataset, one row per hardware
model:

![Quicklook calibration in dastlm_admin](static/dastlm_ql.png)

Reference tables, here the vector component systems used by the
calibrations:

![Vector component systems in dastlm_admin](static/dastlm_coord_sys.png)

## Programs

| Program | Purpose |
|---|---|
| `dastlm_admin` | Web view of a mission database, shown above |
| `dastlm_l0db_reader` | Level 0 packets for an instrument model and time range, as a CCSDS stream (optionally in ITF frames) |
| `dastlm_l1db_reader` | Packets converted to Level 1 or quicklook data, as a das stream |
| `dastlm_l2db_reader` | Level 2 table data as a das stream, including real-time following of new rows |
| `dastlm_l0db_cover` | Packet counts per time bin, for coverage plots |
| `dastlm_l0db_meta` | The hardware models and assemblies in a database, as CSV |
| `dastlm_l1db_report` | The datasets a set of Level 1 rules would produce, without reading any packets |
| `dastlm_l1db_monitor` | Watches telemetry against red and yellow limits and writes HTML alarm pages |
| `dastlm_db_curate` | Backup, subsetting and merging of mission databases between servers that cannot reach each other |
| `tt2k_utc` | Converts TT2000 times to UTC |

The readers write das v3 streams.  The programs ending in `2`
(`dastlm_l1db_reader2`, `dastlm_l2db_reader2`, `dastlm_l0db_cover2`)
write das v2.2 for older clients.  Each program describes itself with
`--help`.

Loading packets into the database is mission specific for now.  A general
file importer is planned, see
[issue #3](https://github.com/das-developers/dasTelem/issues/3).

## Building

```bash
git clone --recursive https://github.com/das-developers/dasTelem.git
cd dasTelem
make          # das2C from its submodule, then the programs
make test     # unit tests, no database needed
```

The D libraries come along as git submodules, so the build does not need
network access.  [docs/building.md](docs/building.md) has the
requirements, installing, loading the schema and testing.

## License

dasTelem is licensed in three parts:

* **Programs** -- the D sources under `apps/` and `src/dastelem/` -- are
  licensed under the GNU General Public License, version 3 only
  (`GPL-3.0-only`).  See `COPYING`.

* **Database schema** -- everything under `sql/` and `migrate/` -- is
  licensed under the MIT License (`MIT`), so that other projects may
  adopt the schema freely.  See `LICENSE-MIT`.

* **Tests, web front-end assets and small support scripts** -- `test/`,
  `js/`, `static/` and `apps/psql_backup.sh` -- are licensed under the
  MIT No Attribution License (`MIT-0`): use them however you like.  See
  `LICENSE-MIT-0`.

Each source file states its license in its header with an
`SPDX-License-Identifier` line; that line governs where it differs from
the summary above.

`src/arsd/` contains modules from Adam D. Ruppe's arsd library, used under
the Boost Software License, Version 1.0.  See `THIRD-PARTY`.
