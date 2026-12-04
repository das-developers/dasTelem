-- Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
--
-- This file is part of dasTelem, a space mission telemetry handling system
--
-- Permission is hereby granted, free of charge, to any person obtaining a
-- copy of this software and associated documentation files (the
-- "Software"), to deal in the Software without restriction, including
-- without limitation the rights to use, copy, modify, merge, publish,
-- distribute, sublicense, and/or sell copies of the Software, and to
-- permit persons to whom the Software is furnished to do so, subject to
-- the following conditions:
--
-- The above copyright notice and this permission notice shall be included
-- in all copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
-- OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
-- MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
-- IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
-- CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
-- TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
-- SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
--
-- SPDX-License-Identifier: MIT

-- ------------------------------------------------------------------------- --
-- User interface text, English                                              --
-- ------------------------------------------------------------------------- --
--
-- Populates ui_t (defined in common.sql) for lang = 'en'. Tools such as
-- dastlm_admin read this table to turn column and table names into suitable
-- end-user interface text. May be re-run at will.
--
-- Classes:
--   column  key is a column name as it appears in query results.  Column
--           names are consistent across the schema (dataset means the same
--           thing in every table) so one row per name covers all tables.
--           Computed columns from dastlm_admin queries (est_rows, hex ...)
--           are listed too.
--   table   key is a table name.
--   ui      interface strings: headings, hints.  The item is a dotted key
--           chosen by the tool (dastlm_admin: cal.datasets ...).  Only
--           label is used; the tool has an English default for each.
--   <col>   any other class is taken as a column name and the key as one
--           of that column's values: a translation for coded values such
--           as ptype 'ba' -> 'bool array'.  Only label is used.
--
-- Fields:
--   label   short, for column headers and tight spaces
--   title   longer, for headings and record views (null = use label)
--   tip     hover text explaining the field (null = none)
--
-- A German (or other) translation is the same file with lang = 'de' and
-- the text columns changed: sql/ui_de.sql.

delete from ui_t where lang = 'en';

insert into ui_t (class, item, lang, label, title, tip) values

-- Keys that appear almost everywhere ------------------------------------ --

('column', 'instrument', 'en', 'Instrument', 'Instrument',
 'Short instrument token, e.g. MAG.  Every dataset, packet and calibration rule hangs off one of these.'),
('column', 'model', 'en', 'Model', 'Hardware model',
 'One physical unit of an instrument: fm1 is flight model 1, em1 an engineering model, te1 an emulator.'),
('column', 'mid', 'en', 'Model no.', 'Model number',
 'Small integer identifying the model in packet headers and file names.'),
('column', 'asm_id', 'en', 'Assembly ID', 'Assembly ID in packets',
 'Value of the ASSEMBLY header field that marks packets coming from this assembly.'),
('column', 'assembly', 'en', 'Assembly', 'Assembly',
 'A set of instrument models operated together for a span of time: a spacecraft, an emulator, a bench.'),
('column', 'dataset', 'en', 'Dataset', 'Dataset',
 'A named set of variables that share one coordinate space.  One dataset becomes one das stream packet type or one CDF file.'),
('column', 'param', 'en', 'Dimension', 'Dimension (parameter)',
 'A physical dimension within a dataset: time, energy, B.  CDF calls the members variables; das groups them into one dimension.'),
('column', 'use', 'en', 'Role', 'Variable role',
 'How the variable serves its dimension: center is the value itself; reference and offset combine to make it; min and max bound it.'),
('column', 'l0id', 'en', 'Packet ID', 'Level 0 packet ID',
 'The packet type identifier (the APID in CCSDS terms).  Shown in hexadecimal.'),
('column', 'hex', 'en', 'Packet', 'Packet ID (hex)', 'The level 0 packet ID in hexadecimal.'),
('column', 'das_id', 'en', 'Das Stream ID', 'Das stream packet ID',
 'Packet ID this dataset carries in the das stream a reader produces at this level.'),
('column', 'l1id', 'en', 'L1 Das ID', 'Level 1 das stream packet ID',
 'Packet ID used for this dataset inside a level 1 das stream (raw integer values).'),
('column', 'qlid', 'en', 'QL Das ID', 'Quicklook das stream packet ID',
 'Packet ID used for this dataset inside a quicklook das stream (calibrated values).'),
('column', 'l2id', 'en', 'L2 Das ID', 'Level 2 das stream packet ID',
 'Packet ID used for this table-set dataset inside a level 2 das stream.'),
('column', 'seq', 'en', 'Order', 'Display order', 'Ordering of this item among its siblings.'),
('column', '_comment', 'en', 'Notes', 'Internal notes', 'Free text for maintainers.  Never exported into data products.'),
('column', 'notes', 'en', 'Notes', 'Notes', null),
('column', 'label', 'en', 'Label', 'Label', 'Short human-readable name.'),
('column', 'title', 'en', 'Title', 'Title', 'Longer human-readable name.'),
('column', 'info', 'en', 'Description', 'Description', null),
('column', 'summary', 'en', 'Summary', 'Summary', null),
('column', 'description', 'en', 'Description', 'Description', null),
('column', 'units', 'en', 'Units', 'Physical units', 'das2 units string, e.g. nT, eV, s.'),
('column', 'version', 'en', 'Version', 'Version', null),
('column', 'item', 'en', 'Item', 'Versioned item', 'What is being versioned: the schema, an instrument configuration, a converter.'),
('column', 'applies', 'en', 'Applies to', 'Applies to', 'Which instrument (or other scope) this version entry covers.  Null means the whole database.'),
('column', 'revdate', 'en', 'Revised', 'Revision date', null),

-- Properties (all *_prop_t tables) ------------------------------------- --

('column', 'pname', 'en', 'Name', 'Property name',
 'Name of the property as it appears in stream headers and CDF attributes.'),
('column', 'ptype', 'en', 'Type', 'Property type',
 'Semantic type of the value: s string, i integer, r real, b boolean, dt datetime.  Suffix a means array, r means range.'),
('column', 'pval', 'en', 'Value', 'Property value', null),
('column', 'psep', 'en', 'Sep.', 'Array separator', 'Character that separates elements when the value is an array.'),
('column', 'punits', 'en', 'Units', 'Property units', 'Physical units of the property value, if any.'),

-- Property type codes (values of the ptype column) ---------------------- --

('ptype', 'b',   'en', 'boolean', null, null),
('ptype', 'ba',  'en', 'bool array', null, null),
('ptype', 'dt',  'en', 'datetime', null, null),
('ptype', 'dtr', 'en', 'datetime range', null, null),
('ptype', 'dta', 'en', 'datetime array', null, null),
('ptype', 'i',   'en', 'integer', null, null),
('ptype', 'ir',  'en', 'integer range', null, null),
('ptype', 'ia',  'en', 'integer array', null, null),
('ptype', 'r',   'en', 'real', null, null),
('ptype', 'rr',  'en', 'real range', null, null),
('ptype', 'ra',  'en', 'real array', null, null),
('ptype', 's',   'en', 'string', null, null),
('ptype', 'sa',  'en', 'string array', null, null),

-- Calibration type codes (values of the caltype column) ----------------- --

('caltype', 'poly',      'en', 'Polynomial', null, null),
('caltype', 'mat_poly',  'en', 'Matrix polynomial', null, null),
('caltype', 'map',       'en', 'Value map', null, null),
('caltype', 'linerp',    'en', 'Interpolation', null, null),
('caltype', 'map_t',     'en', 'Map table', null, null),
('caltype', 'linerp_t',  'en', 'Interpolation table', null, null),
('caltype', 'polyset_t', 'en', 'Polynomial set table', null, null),

-- Interface strings, keyed by the tool ---------------------------------- --

('ui', 'axis.hw',   'en', 'Hardware', null, null),
('ui', 'axis.lv0',  'en', 'Level 0', null, null),
('ui', 'axis.lv1',  'en', 'Level 1', null, null),
('ui', 'axis.ql',   'en', 'Quicklook', null, null),
('ui', 'axis.lv2',  'en', 'Level 2', null, null),
('ui', 'axis.idx',  'en', 'Index', null, null),
('ui', 'hw.title',  'en', 'Hardware', null, null),
('ui', 'lv0.title', 'en', 'Level 0 Packets', null, null),
('ui', 'lv1.title', 'en', 'Level 1 Datasets', null, null),
('ui', 'ql.title',  'en', 'Quicklook Datasets', null, null),
('ui', 'lv2.title', 'en', 'Level 2 Datasets', null, null),
('ui', 'cal.datasets', 'en', 'Datasets with calibration rules', null, null),
('ui', 'cal.frames',   'en', 'Coordinate frames', null, null),
('ui', 'cal.compsys',  'en', 'Component systems', null, null),

-- Packets --------------------------------------------------------------- --

('column', 'convention', 'en', 'Convention', 'Header convention',
 'Which header field layout (pkt_hdr_t rows) this packet follows.'),
('column', 'base', 'en', 'Base', 'Base convention', 'The underlying packet standard, currently only ccsds.'),
('column', 'max_bytes', 'en', 'Max bytes', 'Maximum packet size',
 'Buffer size allocated for one packet; the true length comes from the packet itself.'),
('column', 'segments', 'en', 'Segments', 'Segments per set',
 'How many packets make one complete set; 0 means variable.'),
('column', 'compressed', 'en', 'Compressed', 'Compressed',
 'True when packets must pass through a decompression plugin before their channels can be read.'),
('column', 'dcmp_iface', 'en', 'Decomp. interface', 'Decompression plugin interface', 'Plugin calling convention, e.g. dastelem-v0.1.'),
('column', 'dcmp_plugin', 'en', 'Decomp. plugin', 'Decompression plugin', 'Path to the shared library that decompresses this packet type.'),
('column', 'dcmp_extra', 'en', 'Decomp. extras', 'Decompression extras', 'Keyword=value pairs passed to the plugin.'),
('column', 'field', 'en', 'Field', 'Header field',
 'Header field name.  Capitalized names have fixed meanings: ASSEMBLY, CRC, SCLK_*, SYNC.'),
('column', 'start', 'en', 'Start bit', 'First bit',
 'Bit offset within the packet where the value (or the first value) begins.  Bit 0 is the first bit of the packet.'),
('column', 'bits', 'en', 'Bits', 'Bits per value', 'How many bits to read for one value.'),
('column', 'enc', 'en', 'Encoding', 'Value encoding',
 'Byte order and type of the raw value: BEuint big-endian unsigned, LEint little-endian signed, BEreal big-endian float, ubyte, utf8 ...'),
('column', 'subcom', 'en', 'Subcom', 'Sub-commutation field',
 'Name of the sub-commutation ID field that decides which of several alternative values occupies a region of the packet.'),
('column', 'subid', 'en', 'Sub ID', 'Sub-commutation ID values',
 'The ID value(s) under which this channel is present.  More than one value means the item is split across sub-regions.'),
('column', 'idstart', 'en', 'ID start', 'First ID bit', 'Bit offset of the first sub-commutation ID field.'),
('column', 'idbits', 'en', 'ID bits', 'ID field width', 'Width in bits of each sub-commutation ID field.'),
('column', 'numids', 'en', 'ID count', 'Number of ID fields', 'How many ID fields occur in the packet; 1, or the same as the channel item count.'),
('column', 'idpad', 'en', 'ID pad', 'Bits between IDs', 'Bits to skip between one ID field and the next.'),
('column', 'idenc', 'en', 'ID encoding', 'ID field encoding', null),

-- Channels: how variables are read from packets ------------------------ --

('column', 'items', 'en', 'Items', 'Values per read',
 'How many values of this variable one packet holds.  Often more than one output record; each read may emit several.'),
('column', 'bytes', 'en', 'Out bytes', 'Output bytes per item',
 'Size of one value once extracted and byte-aligned.  Larger than the bit width for items split across sub-regions.'),
('column', 'pad', 'en', 'Pad', 'Bits skipped',
 'Bits to skip after a group of values before the next value starts.'),
('column', 'padevery', 'en', 'Pad every', 'Values between pads',
 'Apply the pad after this many values; 1 means after every value.'),
('column', 'isseq', 'en', 'Sequence', 'Is a sequence',
 'True when the values are generated (begin + step * i) rather than read from packet bits.'),
('column', 'seqref', 'en', 'Seq. reference', 'Sequence reference',
 'Where a generated sequence starts: extract (read from start/bits) or pkttime (the packet time).  Null means 0.'),
('column', 'seqdata', 'en', 'Seq. data', 'Sequence data',
 'Two values: the constant offset from the reference and the step per emitted value.'),
('column', 'channels', 'en', 'Pkt Channels', 'Packet channels', 'Number of extraction rules, one per (packet, variable) pair.  Channels sit below the das stream level: they are how bits become variables.'),
('column', 'subcoms', 'en', 'Subcoms', 'Sub-commutation fields', null),

-- Datasets, dimensions and variables ----------------------------------- --

('column', 'axis', 'en', 'Axis', 'Plot axis',
 'Default plotting axis for this dimension: x, y, z, or a derived one.'),
('column', 'pdim', 'en', 'Phys. dim', 'Physical dimension', 'What the dimension measures: time, energy, direction, magnetic field ...'),
('column', 'physdim', 'en', 'Phys. dim', 'Physical dimension', 'What the calibrated value measures.'),
('column', 'coord', 'en', 'Coordinate', 'Is a coordinate',
 'True when this dimension locates the data (time, energy, angle) rather than carrying measured values.'),
('column', 'defout', 'en', 'Default out', 'Output by default', 'False for dimensions that readers omit unless asked.'),
('column', 'comps', 'en', 'Components', 'Components per value', '1 for a scalar, 3 for a vector, and so on.'),
('column', 'cnames', 'en', 'Comp. names', 'Component names',
 'Names for the components before a coordinate system is attached at the quicklook level.'),
('column', 'datasrc', 'en', 'Source', 'Data source',
 'seq: a generated sequence.  val: fixed values.  col: a database column.  pkt: read from packet bits.'),
('column', 'semantic', 'en', 'Semantic', 'Value semantic', 'What kind of value this is: integer, real, datetime, string ...'),
('column', 'shape', 'en', 'Shape', 'Index shape',
 'Extent of the variable in each dataset index.  0 means no extent in that index, -1 means variable extent.'),
('column', 'vardata', 'en', 'Var. data', 'Variable data',
 'Inline values for seq and val sources: begin and step, or the value list.'),
('column', 'dims', 'en', 'Phys Dims', 'Physical dimensions', 'Number of physical dimensions in the dataset, a das data model concept: time, energy, B ...'),
('column', 'vars', 'en', 'Var Roles', 'Variable roles', 'Number of variables across all dimensions, each filling a role (center, reference, offset ...) in its dimension.'),
('column', 'cal_vars', 'en', 'QL Cals', 'Quicklook calibration rules', 'Number of quicklook calibration rules.'),
('column', 'rules', 'en', 'Rules', 'Calibration rules', null),
('column', 'variables', 'en', 'Variables', 'Variables calibrated', null),
('column', 'cal_types', 'en', 'Cal. types', 'Calibration types used', null),
('column', 'frames', 'en', 'Frames', 'Coordinate frames used', null),
('column', 'ql_uses', 'en', 'QL uses', 'Quicklook rules referring to this', null),
('column', 'l2_uses', 'en', 'L2 uses', 'Level 2 variables referring to this', null),
('column', 'datasets', 'en', 'Datasets', 'Datasets', null),
('column', 'packet_types', 'en', 'Packets', 'Packet types', null),
('column', 'models', 'en', 'Models', 'Hardware models', null),
('column', 'props', 'en', 'Props', 'Properties', 'Number of attached properties.'),
('column', 'assemblies', 'en', 'Assemblies', 'Assemblies', 'Number of assemblies this model has belonged to.'),
('column', 'members', 'en', 'Members', 'Member models', null),

-- Calibration ----------------------------------------------------------- --

('column', 'frame', 'en', 'Frame', 'Coordinate frame',
 'Our key for a frame entry, lower case.  The entry names the SPICE frame and, for positions, the origin.'),
('column', 'spkfrm', 'en', 'SPICE frame', 'SPICE frame name', 'The frame name output in das3 streams.'),
('column', 'origin', 'en', 'Origin', 'Origin body',
 'Set for positions, the body the values are measured from.  Null for free vectors.'),
('column', 'surface', 'en', 'Surface', 'Reference surface',
 'Ellipsoid for the detic and graphic systems, ex: WGS84 or BODY399_RADII.'),
('column', 'compsys', 'en', 'Comp. system', 'Component system',
 'Vector component system: cartesian, spherical ...  Null for scalars.'),
('column', 'dirs', 'en', 'Directions', 'Component directions', 'Which component of the system each value represents.'),
('column', 'caltype', 'en', 'Cal. type', 'Calibration type',
 'poly: polynomial.  mat_poly: polynomial with cross terms.  polyset: polynomial chosen by another variable''s raw value.  linerp: table interpolation.'),
('column', 'caldata', 'en', 'Cal. data', 'Calibration data', 'Coefficients or table name for the calibration type.'),
('column', 'extsrc', 'en', 'Source doc', 'External source',
 'Where the calibration came from: a document ID or a link.'),
('column', 'extdate', 'en', 'Source date', 'External source date', 'When the calibration was copied from its source.'),
('column', 'bodyfixed', 'en', 'Body fixed', 'Body fixed', 'True when the frame rotates with its reference body.'),
('column', 'refbody', 'en', 'Ref. body', 'Reference body', null),
('column', 'needref', 'en', 'Needs ref.', 'Needs a reference', null),

-- Level 2 table sets ---------------------------------------------------- --

('column', 'collection', 'en', 'Collection', 'Collection',
 'A named group of level 2 table datasets, e.g. SolarWind.'),
('column', 'instance', 'en', 'Instance', 'Instance', 'One realization of a collection, e.g. one spacecraft.'),
('column', 'dbschema', 'en', 'Schema', 'Database schema', 'PostgreSQL schema holding the collection''s tables.'),
('column', 'datable', 'en', 'Table', 'Data table', 'Table holding the rows of this dataset instance.'),

-- Assemblies ------------------------------------------------------------ --

('column', 'ttbeg', 'en', 'Begin', 'Member from (TT2000)', 'When the model joined the assembly, TT2000 nanoseconds.'),
('column', 'ttend', 'en', 'End', 'Member until (TT2000)', 'When the model left the assembly; far future if still a member.'),
('column', 'begin', 'en', 'Begin (UTC)', 'From', null),
('column', 'end', 'en', 'End (UTC)', 'Until', null),

-- Storage and merges ---------------------------------------------------- --

('column', 'tbl', 'en', 'Table', 'Storage table', 'The bulk table holding these packets.'),
('column', 'table', 'en', 'Table', 'Table', null),
('column', 'est_rows', 'en', 'Rows (est.)', 'Estimated rows',
 'The planner''s row estimate from the last ANALYZE.  0 can mean never analyzed.'),
('column', 'size', 'en', 'Size', 'Size on disk', 'Table plus indexes.'),
('column', 'tables', 'en', 'Tables', 'Storage tables', null),
('column', 'instances', 'en', 'Instances', 'Collection instances', 'Realizations of the collection, typically one per spacecraft.'),
('column', 'schema', 'en', 'Schema', 'Database schema', 'PostgreSQL schema holding the table.'),
('column', 'kind', 'en', 'Kind', 'Relation kind', 'r table, v view, m materialized view.'),
('column', 'first', 'en', 'First (UTC)', 'Earliest packet time', null),
('column', 'last', 'en', 'Last (UTC)', 'Latest packet time', null),
('column', 'run_id', 'en', 'Run', 'Merge run', null),
('column', 'src_db', 'en', 'Source DB', 'Source database', null),
('column', 'mode', 'en', 'Mode', 'Merge mode', null),
('column', 'started_at', 'en', 'Started', 'Started (UTC)', null),
('column', 'completed_at', 'en', 'Completed', 'Completed (UTC)', null),
('column', 'status', 'en', 'Status', 'Status', null),
('column', 'error_msg', 'en', 'Error', 'Error message', null),
('column', 'cmdline', 'en', 'Command', 'Command line', null),
('column', 'target_table', 'en', 'Target', 'Target table', null),
('column', 'src_rows', 'en', 'Source rows', 'Rows in source', null),
('column', 'tgt_rows_pre', 'en', 'Rows before', 'Target rows before merge', null),
('column', 'rows_inserted', 'en', 'Inserted', 'Rows inserted', null),
('column', 'rows_updated', 'en', 'Updated', 'Rows updated', null),
('column', 'rows_skipped', 'en', 'Skipped', 'Rows skipped', 'Rows already present in the target.'),
('column', 'tt2k_0', 'en', 'TT2000 at', 'TT2000 at segment start', null),
('column', 'utc_0', 'en', 'UTC at', 'UTC at segment start', null),
('column', 'posix_0', 'en', 'POSIX at', 'POSIX seconds at segment start', null),

-- Catalog views in the table browser ----------------------------------- --

('column', 'column', 'en', 'Column', 'Column', null),
('column', 'type', 'en', 'Type', 'Data type', null),
('column', 'nullable', 'en', 'Nullable', 'Nullable', null),
('column', 'default', 'en', 'Default', 'Default value', null),
('column', 'name', 'en', 'Name', 'Name', null),
('column', 'definition', 'en', 'Definition', 'Definition', null),

-- Tables ---------------------------------------------------------------- --

('table', 'version_t', 'en', 'Versions', 'Component versions', 'Version stamps for the schema and each instrument configuration.'),
('table', 'mis_prop_t', 'en', 'Mission properties', 'Mission properties', 'Properties attached to every stream the mission produces.'),
('table', 'tt2k_seg_t', 'en', 'Leap seconds', 'Leap second segments', 'Piecewise TT2000 to UTC conversion table.'),
('table', 'merge_t', 'en', 'Merge runs', 'Merge runs', 'One row per dastlm_db_curate merge invocation.'),
('table', 'merge_tbl_t', 'en', 'Merge tables', 'Tables touched per merge run', null),
('table', 'inst_t', 'en', 'Instruments', 'Instruments', 'One row per instrument.'),
('table', 'inst_prop_t', 'en', 'Instrument properties', 'Instrument properties', null),
('table', 'inst_model_t', 'en', 'Hardware models', 'Instrument hardware models', 'Each physical or emulated unit of an instrument.'),
('table', 'inst_model_prop_t', 'en', 'Model properties', 'Hardware model properties', null),
('table', 'asm_t', 'en', 'Assemblies', 'Assemblies', 'Groups of instrument models operated together.'),
('table', 'asm_prop_t', 'en', 'Assembly properties', 'Assembly properties', null),
('table', 'asm_member_t', 'en', 'Assembly members', 'Assembly membership', 'Which model belonged to which assembly, and when.  The link between instruments and spacecraft.'),
('table', 'pkt_base_t', 'en', 'Packet conventions', 'Packet header conventions', null),
('table', 'pkt_hdr_t', 'en', 'Header fields', 'Packet header fields', 'Fields common to every packet of a convention: clocks, assembly ID, CRC.'),
('table', 'pkt_type_t', 'en', 'Packet types', 'Packet types', 'One row per level 0 packet ID.'),
('table', 'pkt_type_prop_t', 'en', 'Packet properties', 'Packet type properties', null),
('table', 'pkt_subcom_t', 'en', 'Sub-commutation', 'Sub-commutation ID fields', 'ID fields that select among alternative packet contents.'),
('table', 'ds_t', 'en', 'Datasets', 'Datasets', 'What readers produce: named sets of variables sharing a coordinate space.'),
('table', 'ds_prop_t', 'en', 'Dataset properties', 'Dataset properties', null),
('table', 'ds_dim_t', 'en', 'Dimensions', 'Dataset dimensions', 'Physical dimensions within a dataset.'),
('table', 'ds_dim_prop_t', 'en', 'Dimension properties', 'Dimension properties', null),
('table', 'ds_var_t', 'en', 'Variables', 'Variables', 'One row per variable role within a dimension.'),
('table', 'ds_var_prop_t', 'en', 'Variable properties', 'Variable properties', null),
('table', 'ds_var_chan_t', 'en', 'Channels', 'Extraction channels', 'How each variable is read out of each packet type.  The link between datasets and packets.'),
('table', 'cal_frame_t', 'en', 'Coordinate frames', 'Coordinate frames', 'Vector reference frames, tied to SPICE.'),
('table', 'cal_frame_prop_t', 'en', 'Frame properties', 'Coordinate frame properties', null),
('table', 'cal_compsys_t', 'en', 'Component systems', 'Vector component systems', 'cartesian, spherical, and the like.'),
('table', 'cal_var_t', 'en', 'Calibration rules', 'Quicklook calibration rules', 'How raw level 1 values become physical quicklook values.'),
('table', 'cal_var_prop_t', 'en', 'Calibration properties', 'Calibrated variable properties', null),
('table', 'cal_dim_prop_t', 'en', 'Calibrated dim. properties', 'Calibrated dimension properties', 'Overrides of dimension properties for calibrated output.'),
('table', 'tset_t', 'en', 'L2 collections', 'Level 2 table-set collections', null),
('table', 'tset_prop_t', 'en', 'L2 collection properties', 'Level 2 collection properties', null),
('table', 'tset_inst_t', 'en', 'L2 instances', 'Level 2 collection instances', null),
('table', 'tset_inst_prop_t', 'en', 'L2 instance properties', 'Level 2 instance properties', null),
('table', 'tset_ds_t', 'en', 'L2 datasets', 'Level 2 table datasets', null),
('table', 'tset_ds_inst_t', 'en', 'L2 dataset instances', 'Level 2 dataset instances', null),
('table', 'tset_ds_prop_t', 'en', 'L2 dataset properties', 'Level 2 dataset properties', null),
('table', 'tset_ds_dim_t', 'en', 'L2 dimensions', 'Level 2 dataset dimensions', null),
('table', 'tset_ds_dim_prop_t', 'en', 'L2 dimension properties', 'Level 2 dimension properties', null),
('table', 'tset_ds_var_t', 'en', 'L2 variables', 'Level 2 dataset variables', null),
('table', 'tset_ds_var_prop_t', 'en', 'L2 variable properties', 'Level 2 variable properties', null),
('table', 'ui_t', 'en', 'Interface text', 'User interface text', 'Labels, titles and tips for tools such as dastlm_admin, by language.')

on conflict (class, item, lang) do update
	set label = excluded.label, title = excluded.title, tip = excluded.tip;
