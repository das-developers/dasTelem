# Building dasTelem

dasTelem is a set of D programs and a PostgreSQL schema.  This page covers
building the programs, installing them, loading the schema into a mission
database, and testing.

## Requirements

- GNU make, gcc, and the dmd D compiler with dub.  dasTelem targets dmd
  2.112, which the continuous integration build uses; 2.109 works too.
- the development packages for libpq, expat, OpenSSL, zlib and FFTW 3
- a PostgreSQL 12 or newer server to load the schema into

On Ubuntu:
```bash
sudo apt install build-essential libpq-dev libexpat1-dev libssl-dev \
                 zlib1g-dev libfftw3-dev
```
then install the dmd `.deb` from [dlang.org](https://dlang.org/download.html),
which includes dub.  Ubuntu's own D compilers (gdc, ldc) are not supported
by the build yet.

On Rocky Linux 9, as root:
```bash
dnf install gcc make libpq-devel expat-devel openssl-devel zlib-devel \
            fftw-devel
```
and the dmd `.rpm` from the same page.

Everything else, das2C and all of the D libraries, comes along as git
submodules under `deps/`, so clone with `--recursive`, or run
`git submodule update --init` in a clone made without it.

## Build and test

```bash
git clone --recursive https://github.com/das-developers/dasTelem.git
cd dasTelem
make                 # builds deps/das2C, then the programs
make test            # the unit tests, no database needed
make clean           # removes this machine's build tree
```

The programs are left in `build.<N_ARCH>`, where `N_ARCH` is the operating
system and processor, `Linux_x86_64` for one.

### What make does

- **das2C** is built from `deps/das2C` as the static library `libdas3.a`,
  with `SPICE=no CDF=no` since dasTelem needs neither.  To use an
  installed das2C instead, set `DAS_LIB` to its `libdas3.a` and `DAS_INC`
  to the directory holding its `das3/` headers.
- **The programs** are each a single-file dub package in `apps/`.  dub is
  run with `--skip-registry=all`: every D dependency is pinned by path to
  its submodule, so nothing is downloaded, and a missing dependency is an
  error rather than a quiet fetch from the internet or a stale copy in
  `~/.dub`.

The dependencies, with the system libraries in `[]`:
```
dasTelem
 |-das3d
 |  |-dxml
 |  |-das2C
 |     |-[fftw3] [expat] [ssl] [crypto] [z] [pthread]
 |
 |-dpq2
    |-derelict-pq
    |  |-[libpq]
    |  |-derelict-util
    |-money
    |-vibe-serialization
       |-vibe-container
          |-stdx-allocator
```

### The shared D runtime

The readers (`dastlm_l0db_reader`, `dastlm_l1db_reader`,
`dastlm_l2db_reader` and their das v2.2 versions) are linked with the
shared D runtime, `libphobos2.so`, rather than the static one.  They load
decompressor plugins at run time, and a plugin written in D must share one
runtime with the program that loads it.  In practice that means **a D
plugin has to be built by the same compiler release as the readers**,
since the release is part of the runtime's library name.  See
[plugins.md](plugins.md).

## Installing

```bash
make install PREFIX=/opt/dastelem
```

The programs go to `$(PREFIX)/bin/$(N_ARCH)`.  Without `PREFIX` they go
under `$HOME/tracers`.

## Loading the schema

The schema is in `sql/`; [sql/readme.md](../sql/readme.md) describes the
tables.  One database holds one mission.  To load the schema into an
existing database:

```bash
make init_db DB_NAME=MISSION_DB DB_HOST=localhost
```

This runs `psql` as `DB_ADMIN` (default `postgres`) and loads the files in
one transaction, so a failure leaves the database as it was.  `DB_PORT`
selects a port other than 5432.  The mission's own definitions
(instruments, packet types, datasets, calibrations) are loaded afterwards
from the mission's project.

Loading the schema again over a live database is routine.  Only the
definition tables are dropped and rebuilt; the bulk packet tables are not
touched.  Reload the mission's definitions afterwards.  The merge history
kept by `dastlm_db_curate` (tables `merge_t` and `merge_tbl_t`) is
currently reset by a reload as well.

`sql/ui_en.sql` holds the labels and tips shown by `dastlm_admin` and is
not part of `init_db`; load it if you run the web view:
```bash
psql -U postgres -d MISSION_DB -h localhost -1 -f sql/ui_en.sql
```

## Testing

*This section is incomplete.*

Unit tests, and a check that every program starts and prints its
`--help`, no database needed:
```bash
make test
make test_help
```

Look over a mission database in the web view, read only:
```bash
DASTELEM=postgresql://tlm_reader@DB_HOST:5432/MISSION_DB \
    build.Linux_x86_64/dastlm_admin -n -H 127.0.0.1 -p 8080
```
then point a browser at http://127.0.0.1:8080/.  The `-n` option keeps
every visitor anonymous (no login form), so the site can do no more than
the `tlm_reader` role is granted.  It listens on loopback only; from
another machine tunnel in first with `ssh -L 8080:127.0.0.1:8080 HOST`.

Real-time Level 2 reader test: a database superuser runs `make test_setup`
once to create the `unittest` schema, after which `make test_rt` can be
run as often as needed.  `make test_remove` drops the schema.
