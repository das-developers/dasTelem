#!/usr/bin/env bash
# l2db_reader_high-rank.sh -- STUB / reference point, NOT YET IMPLEMENTED.
#
# Tests the encoding of data SHAPES (beyond rank-1 scalars) and the das2-vs-das3
# divergence: das3 carries shapes das2 cannot, so the same dataset must EMIT
# under das3 and HARD STOP under das2 where das2 has no representation.  Per the
# ground-data policy (see apps/dastlm_l2db_reader.d), a shape das2 can't express
# is a structural fault -> client-visible |Ex| + non-zero exit, never a silent
# short stream.  Design notes: docs/l2db_reader/60_vectors_and_waveforms.md and
# 70_high_rank.md.
#
# ---------------------------------------------------------------------------
# Buildable NOW (against a future UT_L2_RANK fixture in test_setup.sql):
#
#   * geometric vector as DATA (comps<=3, e.g. b_gsm):
#       das3 -> one <vector components=3>;  das2 -> split into named <y> planes
#       (b_gsm_Bx/By/Bz).  BOTH emit (different forms).  Two storage layouts to
#       cover: N scalar columns (bx,by,bz) and one real[3] array column.
#
#   * geometric vector as COORDINATE (e.g. a GSE position):
#       das3 -> <coord><vector>;  das2 -> HARD STOP (no vector-coordinate form).
#       This is the canonical "das3 gets it right, das2 fails" case.
#
# ---------------------------------------------------------------------------
# Deferred (true rank >= 2 -- a new milestone, see 70_high_rank.md):
#
#   The ionospheric sounder ../das2C/test/ex12_sounder_xyz.d3t -- rank-3,
#   index="*;160;80": each record is a 160 (frequency) x 80 (altitude) array
#   (12800 values).  Only time + an altitude reference are per-record columns;
#   frequency is a constant <values> and the altitude offset a <sequence> (both
#   metadata, datasrc 'vals'/'seq', not per-row).  The reader today HARD STOPS
#   on any inner shape axis > 0 (the milestone-1 safeguard), so this stays red
#   until rank>=2 emit + datasrc seq/vals + a bulk multi-axis array column land.
#   DB expectation (70_high_rank.md): store the bulk as one row-major array
#   column whose innermost/contiguous PG subscript is the fastest das axis, so
#   it streams in place; int2 storage (1/6 the utf8 size) only if the value is
#   meaningful as an integer in its declared unit (e.g. dB), since the reader
#   applies no scale/offset.
# ---------------------------------------------------------------------------

echo "l2db_reader_high-rank.sh: not yet implemented (reference stub)." >&2
exit 0
