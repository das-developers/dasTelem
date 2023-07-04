# General L0 to L1 data conversion tables

## Reloading defintions

**Don't drop your database** - The operations tables can be reloaded without
affecting bulk data storage.  To load new versions of the schema issue the
following commands:
```bash
cd sql
for $file in level0.sql level1.sql quicklook.sql ; do
   psql -U postgres -d YOUR_DB -h localhost -1 -f $file
done
```
Then go to your mission (or instrument) project directory and reload
your instrument and codec definitions.

Where psql options will need to be adjusted for your local database setup

