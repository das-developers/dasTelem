#!/usr/bin/env bash

# Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
# SPDX-License-Identifier: MIT-0

# l2db_reader_high-rank.sh -- exercise the L2 reader's rank>=2 path against the
# UT_L2_RANK fixture (an EPD-shaped rank-3 dataset) registered by test_setup.sql.
#
# AUTHOR: Chris Piker <chris-piker@uiowa.edu> via Claude Opus 4.8 (1M context)
#
# Prereq: the unittest schema + UT_L2_RANK metadata exist (run `make test_setup`
# once as the DB admin).  This script loads/streams/clears data as tlm_reader.
#
# What it checks:
#   1. das3: the rank-3 stream validates (das_verify) and the |Hx| header carries
#      the right shapes -- dataset index="*;4;3", flux numItems="12", the energy
#      <values> list, and the anode/time-offset <sequence> elements.  The latter
#      two prove the seq/vals (header-constant) sources and the reference+offset
#      time composition (offset sweeps with the energy index, like real EPD).
#      The binary flux payload is re-decoded by das3_text and value-checked
#      against the wire-order pattern flux = record*100 + energy*10 + anode.
#   2. das2: dastlm_l2db_reader2 HARD STOPS (|Ex| + non-zero exit) -- das2.2 has
#      no rank>=2 representation, and per the ground-data policy that is a
#      structural fault, never a silent short stream.
#
# The binary flux payload IS now value-checked below: das3_text (das2C's das3
# text dumper) re-encodes the binary values to text so we can compare them to
# the known wire-order pattern.  That check was deferred until das3_text existed.
# Still deferred (separate sessions, per the high-rank plan): ragged (variable
# items/packet) emit; the d3x document form.

set -u

BD="${BD:-build.$(uname -m)}"
READER="${READER:-$BD/dastlm_l2db_reader}"
READER2="${READER2:-$BD/dastlm_l2db_reader2}"
: "${DASTELEM:?set DASTELEM to a connection string with read+write on unittest}"

DAS_VERIFY="${DAS_VERIFY:-../das2py/test_venv/bin/das_verify}"
DAS3_TEXT="${DAS3_TEXT:-../das2C/$BD/das3_text}"   # das3 binary->text dumper

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/l2hr.XXXXXX")"
cleanup(){
	psql "$DASTELEM" -q -c "delete from unittest.rank_epd_t; delete from unittest.vrank_epd_t;" >/dev/null 2>&1
	rm -rf "$TMPD"
}
trap cleanup EXIT

FAILED=0
check(){  # check "label" <test-command...>
	local label="$1"; shift
	if "$@"; then printf '  ok   %s\n' "$label"
	else          printf '  FAIL %s\n' "$label"; FAILED=1; fi
}

T0='2026-05-11T06:00:00'
T1='2026-05-11T06:02:00'   # half-open: [T0, T1) catches both rows below

# ---------------------------------------------------------------------------
# Load two records.  flux value = record*100 + energy*10 + anode, in das3 WIRE
# order (anode contiguous, the innermost axis): element index = energy*3 + anode.
# So the pattern is trivially eyeball-checkable once a text dumper exists.
# ---------------------------------------------------------------------------
echo "# loading 2 records into unittest.rank_epd_t"
psql "$DASTELEM" -q <<SQL || { echo "load failed"; exit 1; }
delete from unittest.rank_epd_t;
insert into unittest.rank_epd_t(t_ref, flux) values
  (to_tt2k(timestamp '2026-05-11T06:00:00'),
     '{0,1,2, 10,11,12, 20,21,22, 30,31,32}'::smallint[]),
  (to_tt2k(timestamp '2026-05-11T06:01:00'),
     '{100,101,102, 110,111,112, 120,121,122, 130,131,132}'::smallint[]);
SQL

# ---------------------------------------------------------------------------
# 1. das3
# ---------------------------------------------------------------------------
echo "# das3 (rank-3) stream"
D3="$TMPD/rank.d3b"
"$READER" UT_L2_RANK "$T0" "$T1" > "$D3" 2> "$TMPD/r3.err"
rc=$?
check "das3 reader exits 0"            test "$rc" -eq 0
HDR="$(strings "$D3" | sed -n '1,80p')"
check "dataset index=*;4;3 rank=3"     grep -q 'rank="3" index="\*;4;3"' <<<"$HDR"
check "flux packet numItems=12"        grep -q 'numItems="12"' <<<"$HDR"
check "energy <values> list emitted"   grep -q '<values>10.0 20.0 40.0 80.0</values>' <<<"$HDR"
check "anode/offset <sequence> emitted" grep -q '<sequence ' <<<"$HDR"
check "flux index=*;4;3 on the var"    grep -q 'index="\*;4;3"' <<<"$HDR"
if [ -x "$DAS_VERIFY" ]; then
	check "das3 validates (das_verify)" sh -c '"$0" "$1" 2>&1 | grep -q "validates as a das-basic-stream version 3.0"' "$DAS_VERIFY" "$D3"
else
	echo "  skip das_verify (no das2py venv at $DAS_VERIFY)"
fi

# Value-check the binary flux payload by re-encoding it to text with das3_text,
# then collapsing all whitespace so the fixed-width text fields reduce to single
# space-separated tokens.  Each record's values are laid down in das3 WIRE order
# (anode innermost/contiguous, then energy): flux = record*100 + energy*10 +
# anode.  So record 0 is 0,1,2,10,11,12,20,21,22,30,31,32 and record 1 is the
# +100 mirror.  This is the payload check the header-only das_verify can't do.
if [ -x "$DAS3_TEXT" ]; then
	FLUX="$("$DAS3_TEXT" < "$D3" 2>/dev/null | tr -s '[:space:]' ' ')"
	check "flux rec0 payload (wire order 0..32)" \
		grep -qF ' 0 1 2 10 11 12 20 21 22 30 31 32' <<<"$FLUX"
	check "flux rec1 payload (wire order 100..132)" \
		grep -qF ' 100 101 102 110 111 112 120 121 122 130 131 132' <<<"$FLUX"
else
	echo "  skip das3_text value-check (no das3_text at $DAS3_TEXT)"
fi

# ---------------------------------------------------------------------------
# 2. das2 must HARD STOP (no rank>=2 representation in v2.2)
# ---------------------------------------------------------------------------
echo "# das2 (must hard-stop)"
D2="$TMPD/rank.d2s"
"$READER2" UT_L2_RANK "$T0" "$T1" > "$D2" 2> "$TMPD/r2.err"
rc=$?
check "das2 reader exits non-zero"     test "$rc" -ne 0
check "das2 emits a rank>=2 |Ex|"      grep -q 'das2.2 cannot represent' "$D2"

# ===========================================================================
# MULTI-COLUMN HIGH-RANK (UT_L2_VRANK): a rank-2 3-vector flux whose bulk is
# stored as one array column PER component (vfx/vfy/vfz).  The reader must
# interleave them component-innermost into the SAME wire order as the single-
# array UT_L2_RANK bulk -- so the payload bytes are byte-identical to section 1.
# ===========================================================================
echo "# loading 2 records into unittest.vrank_epd_t"
psql "$DASTELEM" -q <<SQL || { echo "load failed"; exit 1; }
delete from unittest.vrank_epd_t;
insert into unittest.vrank_epd_t(t_ref, vfx, vfy, vfz) values
  (to_tt2k(timestamp '2026-05-11T06:00:00'),
     '{0,10,20,30}'::smallint[], '{1,11,21,31}'::smallint[], '{2,12,22,32}'::smallint[]),
  (to_tt2k(timestamp '2026-05-11T06:01:00'),
     '{100,110,120,130}'::smallint[], '{101,111,121,131}'::smallint[], '{102,112,122,132}'::smallint[]);
SQL

# ---------------------------------------------------------------------------
# 3. das3 -- the vector must carry rank=2 *;4, a 3-component <vector>, and the
#    interleaved payload identical to the scalar-axis UT_L2_RANK form.
# ---------------------------------------------------------------------------
echo "# das3 (rank-2 vector) stream"
DV3="$TMPD/vrank.d3b"
"$READER" UT_L2_VRANK "$T0" "$T1" > "$DV3" 2> "$TMPD/v3.err"
rc=$?
check "vec das3 reader exits 0"        test "$rc" -eq 0
VHDR="$(strings "$DV3" | sed -n '1,80p')"
check "vec dataset index=*;4 rank=2"   grep -q 'rank="2" index="\*;4"' <<<"$VHDR"
check "vec <vector components=3>"      grep -q '<vector components="3"' <<<"$VHDR"
check "vec flux numItems=12"           grep -q 'numItems="12"' <<<"$VHDR"
check "vec flux index=*;4 on the var"  grep -q 'index="\*;4"' <<<"$VHDR"
if [ -x "$DAS_VERIFY" ]; then
	check "vec das3 validates (das_verify)" sh -c '"$0" "$1" 2>&1 | grep -q "validates as a das-basic-stream version 3.0"' "$DAS_VERIFY" "$DV3"
else
	echo "  skip das_verify (no das2py venv at $DAS_VERIFY)"
fi

# Byte-parity: the multi-column interleave must reproduce the single-array wire
# order -- so the SAME payload greps as section 1 must hit (vfx/vfy/vfz hopped
# component-innermost = 0,1,2,10,11,12,...).
if [ -x "$DAS3_TEXT" ]; then
	VFLUX="$("$DAS3_TEXT" < "$DV3" 2>/dev/null | tr -s '[:space:]' ' ')"
	check "vec rec0 payload == scalar wire order" \
		grep -qF ' 0 1 2 10 11 12 20 21 22 30 31 32' <<<"$VFLUX"
	check "vec rec1 payload == scalar wire order" \
		grep -qF ' 100 101 102 110 111 112 120 121 122 130 131 132' <<<"$VFLUX"
else
	echo "  skip das3_text value-check (no das3_text at $DAS3_TEXT)"
fi

# ---------------------------------------------------------------------------
# 4. das2 must HARD STOP on the vector high-rank too (rank>=2, no v2.2 rep)
# ---------------------------------------------------------------------------
echo "# das2 vector (must hard-stop)"
DV2="$TMPD/vrank.d2s"
"$READER2" UT_L2_VRANK "$T0" "$T1" > "$DV2" 2> "$TMPD/v2.err"
rc=$?
check "vec das2 reader exits non-zero" test "$rc" -ne 0
check "vec das2 emits a rank>=2 |Ex|"  grep -q 'das2.2 cannot represent' "$DV2"

echo
if [ "$FAILED" -eq 0 ]; then echo "l2db_reader_high-rank.sh: PASS"; else echo "l2db_reader_high-rank.sh: FAIL"; fi
exit "$FAILED"
