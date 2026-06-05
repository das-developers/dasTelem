# BUG: `tset_ds_inst_t.l2id` not unique within a collection (stream)

- Filed: 2026-06-04
- Component: dasTelem core schema, `sql/level2.sql`, table `tset_ds_inst_t`
- Severity: blocks heterogeneous multi-instance streaming; latent packet-id collision
- Filed as a doc, NOT inline in level2.sql (level2.sql is human-review-only core schema)

## Problem

A das stream identifies each dataset by a packet id, and those ids MUST be
unique within the stream.  For L2, a single stream == one COLLECTION's worth
of datasets x instances, all interleaved (see dastlm_l2db_reader heterogeneous
design).  The stream packet id is `tset_ds_inst_t.l2id`.

`l2id` is correctly scoped per `(collection, dataset, instance)` -- so distinct
instances *can* carry distinct ids.  But the only constraints are
`primary key (collection, dataset, instance)` and `check (l2id > 0)`.  There is
**no `unique(collection, l2id)`**.  Nothing stops two rows in the same
collection (whether two datasets, or two instances of one dataset) from sharing
an `l2id`.  A curator who thinks of the packet id as "the dataset's id" will
naturally give every instance of `SW_KhT` the same `l2id=31`, and the resulting
multi-instance stream has colliding `|Hx|`/`|Pd|` ids -- an invalid stream that
das_verify will reject (or worse, a consumer silently mis-routes packets).

Today this is masked because every loaded collection streams a single instance.

## Fix (proposed, for human review on the level2.sql side)

Add a collection-scoped uniqueness constraint so the packet-id namespace is the
stream:

```sql
alter table tset_ds_inst_t add constraint tset_ds_inst_l2id_uniq
    unique (collection, l2id);
```

This forces curators to assign a distinct `l2id` to every (dataset, instance)
within a collection, which is exactly the das stream requirement.  The reader
can then trust `l2id` as a stream-unique packet id with no extra dedup logic.

## Note

Captured in CLAUDE.md under "Level 2 stream packet IDs (known gap)".  The L2
reader will assume collection-unique `l2id` once this constraint lands; until
then, single-instance collections are safe.
