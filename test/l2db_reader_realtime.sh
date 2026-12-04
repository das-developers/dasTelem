#!/usr/bin/env bash

# Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
# SPDX-License-Identifier: MIT-0

# l2db_reader_realtime.sh -- exercise the L2 reader against the live-fed
# 'unittest' schema, in two phases:
#
#   Phase 1 (batch sanity): insert a block of deterministic history rows,
#     stream them with a bounded query, das_verify the result, then remove the
#     rows.  This validates the tset_* metadata and works TODAY.
#
#   Phase 2 (real-time): start the reader streaming live (-w), run the 5 Hz /
#     1 Hz feeder, then stop the reader and check what arrived.  This exercises
#     the -w path that is under construction; while -w still throws, the phase
#     reports that cleanly instead of failing the run.
#
# Prereqs:
#   * `make test_setup` has been run (creates unittest, grants tlm_reader write).
#   * DASTELEM points at a role that can read+write unittest (tlm_reader, post
#     setup).  The reader and feeder both read DASTELEM themselves.
#   * Binaries located via $BD (the Makefile passes it); $READER / $FEEDER
#     override individually if needed.
#
# AUTHOR: Chris Piker <chris-piker@uiowa.edu> via Claude Opus 4.8 (1M context)

set -u

BD="${BD:-build.$(uname -m)}"
READER="${READER:-$BD/dastlm_l2db_reader}"
FEEDER="${FEEDER:-$BD/TestRealtime}"
: "${DASTELEM:?set DASTELEM to a connection string with read+write on unittest}"

# das_verify is optional; skip with a warning if the das2py venv isn't built.
DAS_VERIFY="${DAS_VERIFY:-../das2py/test_venv/bin/das_verify}"

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/l2rt.XXXXXX")"
READER_PID=""

cleanup(){
	[ -n "$READER_PID" ] && kill "$READER_PID" 2>/dev/null
	# Always clear the rows we inserted, even on failure -- the schema stays up.
	psql "$DASTELEM" -q -c "delete from unittest.rt1_t; delete from unittest.rt2_t;
		delete from unittest.tt_tt2k_t; delete from unittest.tt_mj_t;
		delete from unittest.tt_utc_t; delete from unittest.tt_ts_t;
		delete from unittest.tt_text_t;" >/dev/null 2>&1
	rm -rf "$TMPD"
}
trap cleanup EXIT

say(){ printf '\n========== %s ==========\n' "$*"; }

verify(){  # verify <stream-file>
	if [ -x "$DAS_VERIFY" ]; then
		if "$DAS_VERIFY" "$1"; then echo "das_verify: OK"
		else echo "das_verify: FAIL"; fi
	else
		echo "das_verify not found at $DAS_VERIFY -- skipping stream validation"
	fi
}

# --------------------------------------------------------------------------- #
say "Phase 1: batch sanity"

psql "$DASTELEM" -q -c "delete from unittest.rt1_t; delete from unittest.rt2_t;"

# Deterministic pre-mission history so the query range is fixed and collides
# with nothing real: 60 rt1 rows at 1 s spacing, 12 rt2 rows at 5 s spacing.
psql "$DASTELEM" -v ON_ERROR_STOP=on -q <<'SQL'
insert into unittest.rt1_t(x_coord, y_data)
select to_tt2k('2020-01-01 00:00:00'::timestamp + (g || ' seconds')::interval),
       sin(g/5.0)
from generate_series(0,59) g;

insert into unittest.rt2_t(x_coord, y_data, z_data)
select to_tt2k('2020-01-01 00:00:00'::timestamp + (g*5 || ' seconds')::interval),
       sin(g/10.0), cos(g/10.0)
from generate_series(0,11) g;
SQL

BATCH="$TMPD/batch.d3b"
if "$READER" UT_L2_RT 2020-01-01 2020-01-02 >"$BATCH" 2>"$TMPD/batch.err"; then
	echo "reader (batch) wrote $(wc -c <"$BATCH") bytes"
	[ -s "$TMPD/batch.err" ] && { echo "-- reader stderr --"; cat "$TMPD/batch.err"; }
	verify "$BATCH"
else
	echo "reader (batch) exited non-zero:"
	cat "$TMPD/batch.err"
fi

psql "$DASTELEM" -q -c "delete from unittest.rt1_t; delete from unittest.rt2_t;"

# --------------------------------------------------------------------------- #
say "Phase 2: real-time (-w)"

RT="$TMPD/realtime.d3b"
"$READER" -w UT_L2_RT now forever >"$RT" 2>"$TMPD/rt.err" &
READER_PID=$!
sleep 2   # let it LISTEN and finish the (empty) catch-up drain

if ! kill -0 "$READER_PID" 2>/dev/null; then
	READER_PID=""
	echo "reader (-w) exited immediately -- expected while -w is under construction."
	echo "-- stream text (the das exception, if any) --"
	tr -cd '[:print:]\n' <"$RT" | tail -c 400; echo
	[ -s "$TMPD/rt.err" ] && { echo "-- reader stderr --"; cat "$TMPD/rt.err"; }
else
	echo "reader (-w) is live; feeding ~15 s of data ..."
	"$FEEDER" 15
	sleep 2   # let the final NOTIFY round-trip
	kill "$READER_PID" 2>/dev/null; wait "$READER_PID" 2>/dev/null
	READER_PID=""
	echo "reader (-w) wrote $(wc -c <"$RT") bytes"
	[ -s "$TMPD/rt.err" ] && { echo "-- reader stderr --"; cat "$TMPD/rt.err"; }
	verify "$RT"
fi

# --------------------------------------------------------------------------- #
say "Phase 3: realtime pacing (-r) -- replay old data at natural cadence"

psql "$DASTELEM" -q -c "delete from unittest.rt1_t; delete from unittest.rt2_t;"

# 10 pre-mission rows spaced 200 ms apart (>100ms so each clears the pacing
# floor): an honest 1x replay should take ~1.8 s of wall time, where a plain
# batch read would finish near-instantly.
psql "$DASTELEM" -v ON_ERROR_STOP=on -q <<'SQL'
insert into unittest.rt1_t(x_coord, y_data)
select to_tt2k('2020-01-01 00:00:00'::timestamp + (g*200 || ' milliseconds')::interval),
       sin(g/3.0)
from generate_series(0,9) g;
SQL

RP="$TMPD/replay.d3b"
t0=$(date +%s.%N)
"$READER" -r UT_L2_RT 2020-01-01 2020-01-02 >"$RP" 2>"$TMPD/rp.err"
t1=$(date +%s.%N)
elapsed=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.2f", b-a}')
echo "reader (-r) wrote $(wc -c <"$RP") bytes in ${elapsed}s (expect ~1.8s at 1x)"
[ -s "$TMPD/rp.err" ] && { echo "-- reader stderr --"; cat "$TMPD/rp.err"; }
verify "$RP"

psql "$DASTELEM" -q -c "delete from unittest.rt1_t; delete from unittest.rt2_t;"

# --------------------------------------------------------------------------- #
say "Phase 4: time-column flavors (TDD) -- MJ1958 / UTC string / PG timestamp"

# Overlapping rows in every time representation of the same instants.  tt2k,
# UTC-string, timestamp and text land on whole seconds; MJ1958 is offset 0.5 s so
# a correct cross-epoch merge interleaves the two numeric datasets.
psql "$DASTELEM" -v ON_ERROR_STOP=on -q <<'SQL'
delete from unittest.tt_tt2k_t; delete from unittest.tt_mj_t;
delete from unittest.tt_utc_t;  delete from unittest.tt_ts_t;
delete from unittest.tt_text_t;

insert into unittest.tt_tt2k_t(t_tt2k, val)
select to_tt2k('2020-06-01 12:00:00'::timestamp + (g || ' s')::interval), g
from generate_series(0,9) g;

insert into unittest.tt_mj_t(t_mj, val)
select extract(epoch from ('2020-06-01 12:00:00'::timestamp + (g || ' s')::interval
                          + interval '0.5 s' - timestamp '1958-01-01')) / 86400.0, g
from generate_series(0,9) g;

insert into unittest.tt_utc_t(t_utc, val)
select to_char('2020-06-01 12:00:00'::timestamp + (g || ' s')::interval,
               'YYYY-MM-DD"T"HH24:MI:SS'), g
from generate_series(0,9) g;

insert into unittest.tt_ts_t(t_ts, val)
select '2020-06-01 12:00:00'::timestamp + (g || ' s')::interval, g
from generate_series(0,9) g;

insert into unittest.tt_text_t(t_text, val)
select to_char('2020-06-01 12:00:00'::timestamp + (g || ' s')::interval,
               'YYYY-MM-DD"T"HH24:MI:SS'), g
from generate_series(0,9) g;
SQL

# Part A -- EXPECT GREEN today: merging tt2k (i8epoch) + MJ1958 (f8epoch) forces
# the cross-epoch comparison key onto its DasTime variant (chooseVariant ->
# asDasTime), which the all-tt2k cases never exercise.
echo "-- Part A: tt2k + MJ1958 cross-epoch merge (expect GREEN: 10 + 10) --"
MERGE="$TMPD/time_merge.d3b"
if "$READER" UT_L2_TIME -D TimeTt2k,TimeMj1958 2020-06-01 2020-06-02 \
     >"$MERGE" 2>"$TMPD/tm.err"; then
	echo "wrote $(wc -c <"$MERGE") bytes"
	verify "$MERGE"
	[ -x "$DAS_VERIFY" ] && "$DAS_VERIFY" "$MERGE" 2>&1 | grep -E "data packets"
else
	echo "FAIL: cross-epoch merge exited non-zero"; cat "$TMPD/tm.err"
fi

# Part B -- EXPECT GREEN: the four emittable time flavors selected with -D --
# tt2k + MJ1958 + timestamp(->us2000) + varchar-UTC = 40 packets; mixed epochs
# force chooseVariant -> asDasTime, and a UTC string is echoed verbatim (varchar).
echo "-- Part B: tt2k+MJ1958+timestamp+varchar (expect GREEN: 4 x 10 = 40) --"
EMIT="$TMPD/time_emit.d3b"
"$READER" UT_L2_TIME -D TimeTt2k,TimeMj1958,TimeTs,TimeUtc 2020-06-01 2020-06-02 \
     >"$EMIT" 2>"$TMPD/te.err"
echo "exit=$?"
[ -s "$TMPD/te.err" ] && { echo "-- stderr --"; grep -v Connecting "$TMPD/te.err"; }
[ -x "$DAS_VERIFY" ] && "$DAS_VERIFY" "$EMIT" 2>&1 | grep -E "data packets|validates"
echo "-- UTC string echoed verbatim (varchar dataset): --"
tr -cd '[:print:]\n' <"$EMIT" | grep -oE '2020-06-01T12:00:0[0-9]' | head -1 || echo "(none found)"

# Part C -- EXPECT HARD STOP: the full collection includes TimeText (unbounded
# text time column).  A structural fault must abort the whole pull with a
# client-visible |Ex|, NOT silently skip TimeText and emit a short stream.
echo "-- Part C: full UT_L2_TIME incl text (expect HARD STOP / exception) --"
FULL="$TMPD/time_full.d3b"
"$READER" UT_L2_TIME 2020-06-01 2020-06-02 >"$FULL" 2>"$TMPD/tf.err"
rc=$?
has_ex=no; tr -cd '[:print:]\n' <"$FULL" | grep -qi "exception" && has_ex=yes
if [ "$has_ex" = yes ] && [ "$rc" -ne 0 ]; then
	echo "PASS: hard stop (exit=$rc, |Ex| in stream), no silent short stream"
	tr -cd '[:print:]\n' <"$FULL" | grep -oE 'message="[^"]*"' | head -1
else
	echo "FAIL: expected non-zero exit + exception; got exit=$rc exception=$has_ex $(wc -c <"$FULL") bytes"
fi

psql "$DASTELEM" -q -c "delete from unittest.tt_tt2k_t; delete from unittest.tt_mj_t;
	delete from unittest.tt_utc_t; delete from unittest.tt_ts_t;
	delete from unittest.tt_text_t;"

say "done"
