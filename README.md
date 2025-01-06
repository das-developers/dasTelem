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
