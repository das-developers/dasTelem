# dasTelem

Multimission L0 telemetry data storage and conversion based around 
PostgreSQL.  A general purpose Level 0 through QuickLook backend data
source for dasFlex servers.

Before building dasTelem


## Dependencies

In addition to a running instances of PostgreSQL 12 or higher, the following packages
are needed to build dasTelem.  Many of these are provided as git sub-modules.  Items in
`[]` are external system libraries and thus not locally available after the initial.

```
git clone --recursive git@github.com:das-developers/dasTelem.git
```
command.  
```
dastelem
 |
 |-das2D (w/ spice)
 |  |
 |  |-dxml 
 |  |
 |  |-das2C (w/ spice)
 |     |
 |     |-[fftw3]   External packages
 |     |-[expat]
 |     |-[ssl]
 |     |-[crypto]
 |     |-[z]
 |     |-[pthread]
 |     |
 |     |-cspice
 |
 |-dpq2
    |-derelict-pq
    |  |-[libpq]   External package
    |  |    
    |  |-derelict-util
    |
    |-money
    |
    |-vibe-serialization
       |-vibe-container
          |-stdx-allocator
            |-mir-core
```

In addition, libphobos and a POSIX C library are used.  Libphobos is the
runtime provided by the D compiler and POSIX C libraries are usually provided
by the basic platform compiler, i.e. gcc, or visual studio.

## License

dasTelem is licensed in three parts:

* **Programs** -- the D sources under `apps/` and `src/dastelem/` -- are
  licensed under the GNU General Public License, version 3 only
  (`GPL-3.0-only`).  See `COPYING`.

* **Database schema** -- everything under `sql/` and `migrate/` -- is
  licensed under the MIT License (`MIT`), so that other projects may
  adopt the schema freely.  See `LICENSE-MIT`.  The full license text is
  also stored in the database itself, as the comment on table
  `version_t`, so that it travels with every dump of a dasTelem database.

* **Tests, web front-end assets and small support scripts** -- `test/`,
  `js/`, `static/` and `apps/psql_backup.sh` -- are licensed under the
  MIT No Attribution License (`MIT-0`): use them however you like.  See
  `LICENSE-MIT-0`.

Each source file states its license in its header with an
`SPDX-License-Identifier` line; that line governs where it differs from
the summary above.

`src/arsd/` contains modules from Adam D. Ruppe's arsd library, used under
the Boost Software License, Version 1.0.  See `THIRD-PARTY`.
