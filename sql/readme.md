# dasTelem Table Schema

## Two categories

There are two basic categories of tables within the dasTelem schema

1. **Bulk storage** - These contain raw binary packet data along with
   time tags and CRC checks.  Each is indexed on time for fast access 
   and none of them have foreign key links of any kind.  Though uncommon
   this design is intentional.  Bulk storage tables have the name 
   pattern:
   ```
   "l0_" instrument_token "_" model_token "_x" packet_id "_t"
   ```

2. **Parsing Tables** - These contain the rules by which Level 0 packets
   are stored and how they are to processed from from raw level 0 binary
   data, through to level 1 integers, and into quicklook calibrated outputs.

## Reloading defintions - don't drop your database!

When updating dasTelem software **Don't drop your database** the parsing
tables can be reloaded without affecting bulk data storage.  To load new
versions of the parsing schema issue commands similar to:
```bash
cd sql
for $file in $(ls sql/*.sql) ; do
   psql -U postgres -d YOUR_DB -h localhost -1 -f $file
done
```
Then go to your mission (or instrument) project directory and reload your
instrument and codec definitions.

## Schema Overview

The intended use for dasTelem is that the basic table schema is loaded into
PostgreSQL first and then mission specific data are loaded into these tables.
The basic assumption is that:

>  1 Database <--corresponds-to--> 1 Mission

To handle multiple missions, *create more than one PostgreSQL database*.

On order to create mission specific data files, developers need to know the
dasTelem schema.  This section provides an overview of the schema.  More 
detail on each table with examples follows.

**Mission wide metadata are held in:**
* `mis_ver_t` Stores version strings for sub-components
* `mis_prop_t` Stores mission wide property strings

**Instrument definitions are held in:**
* `inst_t`    One row corresponds to one instrument
* `inst_prop_t`  Stores instrument wide property strings
* `inst_model_t` Stores one instrument harware instance.  An engineering 
  model and a flight model would be two instances of the same instrument.
* `inst_model_prop_t` Stores model specific property strings

**Instrument assemblies are held in:**
* `asm_t` One row corresponds to one collection of instruments.  For
  a multi-spacecraft mission there could be one row for each spacecraft
* `asm_prop_t` Property strings for an instrument assembly.
* `asm_member_t` Ties one instrument model to one instrument assembly for 
  a defined time period.
  *This is the fundamental connection between instruments and spacecraft.*

**Input packet definitions are held in:**
* `pkt_base_t` Each row defines a packet convention and ties that 
  convention to a larger base packet type such as CCSDS.
* `pkt_hdr_t` Each row defines a header field common to all packets
  following a given convention, such as an Appliction ID (APID), or 
  a spacecraft clock (SCLK) counter.
* `pkt_type_t` A derived form of the base packet.  One row here
  corresponds to packet ID and ties that ID to a base convention.
* `pkt_subcom_t` Some packets are further sub-commutated.  Each entry
  here defines a sub-commutation ID with a particular packet type.

**Level 1 output packet definitions are held in:**
* `ds_t` Each row defines a *dasStream* dataset for an instrument.
* `ds_prop_t` Each row provides a property string for a dataset.
* `ds_dim_t` Each row defines one parameter group within a 
  dataset.  Parameter groups were designed to correspond with physical
  dimensions such as time, or electric field.
* `ds_dim_prop_t` This table provides property strings for parameter
  groups.
* `ds_var_t` Each row defines a parameter within a parameter group. 
  Entries in this table correspond to CDF variables when streams are
  written to CDF format.
* `ds_var_prop_t` Provides property strings (such as labels) far a
  single parameter.
* `ds_var_chan_t` Provides the parsing rules for gathering parameter
  data from binary level 0 packets. 
  *This is the fundamental connection between datasets and packets.*

**Quicklook calibration rules for Level 1 packets are held in:**
* `cal_compsys_t` A general set of vector component systems (cartesian,
   spherical, etc.) that are used for calibrated vector data.
* `cal_frame_t` Each row defines one vector coordinate frame.  
  *This is the fundamental connection between calibrated values and the NAIF SPICE toolkit.*
* `cal_frame_prop_t` Property strings that can be attached to coordiante
  frames.
* `cal_var_t` Provides calibration rules for a variable that gathers
  data from a particular packet type for a particular instrument model.
  *These are the fundamental conversion rules for Quicklook values.*
* `cal_dim_prop_t` Overrides *ds_dim_prop_t* properties for calibrated
  parameter groups.
  *There is a mis-match here. A future schema will introduce cal_var_prop_t*

**Level 2 table dataset definitions are held in:**
Level 2 tables are useful for ancillary datasets important for a mission but
not generated by the instrumentation.  For example upstream Solar Wind data
sets.
* `cat_t` Defines a category of data, for example SolarWind.  This is very
  similar to an instrument but has no assumed linkage to a single mission and
  there is no concept of instrument models or binary packet extraction.
* `cat_ds_t` Defines a level 2 dataset in a category.
* `cat_prop_t` Properties associated with a category, for example: "label = 'SolarWind'"
* `cat_ds_t` A dataset in a category, for example "L1 B-Field"
* `cat_ds_prop_t` Properties of a dataset
* `cat_ds_dim_t` Dimensions (aka parameter groups) in a dataset
* `cat_ds_dim_prop_t` Properties of a dimension
* `cat_ds_var_t` A single variable fulfilling a role in a parameter group.
* `cat_ds_var_prop_t` Properties for a single variable, such as `time:reference`



## mis_ver_t

This stores version numbers for sub-components of the overall database.
When instrument definitions change, or calibration constants are updated
this table can be used to provide version information that is output 
in data streams.  

| Column  | Type      | Constraints | Default |Purpose |
|---------|-----------|-------------|---------|--------|
| item    |varchar(32)|primary key  |         |Define the thing that's being versioned |
| applies |varchar(32)|             |         |

## mis_prop_t

The mission level meta-data properties table.  It contains data to
be attached to all dasStreams generated by dasTelem.  Typically these
are placed in stream headers by `dastlm_l1db_reader`.
  
| Column  | Type      | Constraints | Default |Purpose |
|---------|-----------|-------------|---------|--------|
| pname   |varchar(32)| primary key |         |The name of a property |
| ptype   |varchar(3) | checked list| 's'     |Property semantic type |
| pval    |text       | not null    |         |The actual property data string |
| punits  |text       | not null    | ''      |Physical units of the property if any |

Check values for column `ptype` follow.  All property tables in the
database use the same check constraint for this column.

| ptype   | Meaning      | pval Example |
|---------|--------------|--------------|
| **b**   |Boolean       | `true`  |
| **ba**  |Boolean Array | `true;false;true` or `1;0;1`|
| **dt**  |Datetime      | `2024-11-03T23:50` |
| **dtr** |Datetime Range| `2024-11-03 to 2024-11-07` |
| **dta** |Datetime Array| `2024-11-03T14:00;2024-11-04;2024-11-05` |
| **i**   |Integer       | `117` |
| **ir**  |Integer Range | `0 to 14` |
| **ia**  |Integer Array | `2;3;4;0` |
| **r**   |Real          | `-1.455e-04` |
| **rr**  |Real Range    | `0 to 1.324` |
| **ra**  |Real Array    | `-1.455e-04;0.0;22.42` |
| **s**   |String        | `Advanced Cusp Electron detector` |
| **sa**  |String Array  |`Bx;By;Bz` |

**Example:**
  ```sql
  insert into mis_prop_t 
    (pname, ptype, pval) 
  values 
    ('Discipline',      's', 'Space Physics>Magnetospheric Science'),
    ('Generated_by',    's', 'The University of Iowa')
  ;
  ```



# Future Work

* **Bulk data in schemas**
  Currently only one set of bulk storage tables exits and it's in the `public`
  schema.  It is implicity assumed that the time tags in all tables in
  the public schema are consistant. That is, time N in bulk table A corresponds
  to the same time N in bulk table B. 

  During mission development, spacecraft clocks (SCLKS) are often not well
  behaved.  Mission simulations and other simulated data commonly repeats the
  same future time range over and over.  Using multiple schemas dasTelem could
  handle repeated SCLK ranges and could also provide a hard separation between
  pre-flight and flight data.
