-- Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
-- SPDX-License-Identifier: MIT-0

-- test_remove.sql -- privileged teardown of the dasTelem L2 reader unit-test
-- fixtures.  Run by someone with the DB admin (superuser) password when testing
-- is finished (may be days after test_setup):
--
--     make test_remove           # -> psql -U <admin> ... -f test/test_remove.sql
--
-- Drops the 'unittest' schema (and everything in it) and removes the tset_*
-- metadata rows that pointed at it.  The metadata lives in public, so it must be
-- deleted explicitly; it is scoped by the schema it referenced.

delete from tset_ds_var_prop_t where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_var_t      where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_dim_prop_t where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_dim_t      where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_prop_t     where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_inst_t     where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_ds_t          where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_inst_prop_t   where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_inst_t        where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_prop_t        where collection in (select collection from tset_t where dbschema = 'unittest');
delete from tset_t             where dbschema = 'unittest';

drop schema if exists unittest cascade;
