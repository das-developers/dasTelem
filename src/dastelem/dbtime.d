// Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
//
// This file is part of dasTelem, a space mission telemetry handling system
//
// dasTelem is free software: you can redistribute it and/or modify it
// under the terms of the GNU General Public License version 3 as
// published by the Free Software Foundation.
//
// dasTelem is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License
// for more details.
//
// You should have received a copy of the GNU General Public License
// version 3 along with dasTelem; see the file COPYING.  If not, see
// <https://www.gnu.org/licenses/>.
//
// SPDX-License-Identifier: GPL-3.0-only

/++ Time-coordinate handling for the L2 DB reader.
 +
 +  Three jobs, all keyed on a time column's (das Units, PG storage type):
 +    1. format a range / high-water bound (a DasTime) as a SQL param value,
 +    2. read a row's time back as the next ">" continuation bound,
 +    3. build a cross-table comparison key for the k-way merge.
 +
 +  Within one table no unit conversion is needed (compare the column to itself);
 +  across tables a common standard is required.  das time units bake the epoch
 +  into the unit -- and for UTC, the data type (string) too -- a quirk inherited
 +  from das2 that we live with.
 +
 +  Precision: a TT2000 nanosecond for 2025 (~8e17) overflows a double's 2^53
 +  integer-exact range, so a tt2k must NEVER round-trip through a double for
 +  ordering.  DasTime is broken-down (seconds-of-minute easily fits a double),
 +  so it is ns-exact for any epoch -- the safe cross-unit key.  A US2000
 +  microsecond (~8e14) does fit a double, so das2's common epoch is double-safe;
 +  tt2k is the one that is not.  Hence: when every table shares one integer
 +  epoch (the all-tt2k collection, today's 100% case) compare raw longs (exact,
 +  zero conversion); only fall back to DasTime when units actually differ or a
 +  PG-timestamp / UTC-text column is present.
 +
 +  STATUS 2026-06-04: the asLong path is exercised by the live reader.  The
 +  asDouble and DasTime *Row-extraction* arms (dtOf/keyOf/boundOfRow for
 +  non-i8epoch columns) are written but NOT yet tested against a real non-tt2k
 +  time column -- no such L2 table is loaded.  The unittests below cover the
 +  DB-free logic (key ordering incl. DasTime, variant selection, tt2k bound
 +  formatting, storage mapping).
 +
 +  AUTHOR: Chris Piker <chris-piker@uiowa.edu> via Claude Opus 4.8 (1M context)
 +/

module dastelem.dbtime;

import std.conv:      to;
import std.datetime:  DateTime;
import std.sumtype:   SumType, match;

import das3.time:     DasTime;
import das3.units:    Units;

import dastelem.dbase: Row, as;


/* ************************************************************************* */
/* Storage shape of a backing-table time column. */

enum TimeStore { i8epoch, f8epoch, pgTimestamp, utcText }

/// Map an information_schema.columns udt_name to a TimeStore.
TimeStore timeStoreOf(string sUdtName){
	switch(sUdtName){
	case "int8":                                return TimeStore.i8epoch;
	case "float8":                              return TimeStore.f8epoch;
	case "timestamp": case "timestamptz":       return TimeStore.pgTimestamp;
	case "text": case "varchar": case "bpchar": return TimeStore.utcText;
	default:
		throw new Exception(
			"Unsupported time-column storage type (udt_name): " ~ sUdtName);
	}
}


/* ************************************************************************* */
/* Cross-table comparison key.  ONE variant is chosen for the whole stream
 + (see chooseVariant), so every reader emits the same variant and comparisons
 + are always same-variant -- the mixed arms in keyLess are unreachable. */

alias TimeKey = SumType!(long, double, DasTime);

enum KeyVariant { asLong, asDouble, asDasTime }

private bool _mix(){ assert(false, "TimeKey variant mismatch within one stream"); }

/// a < b for two keys of the same variant.
bool keyLess(TimeKey a, TimeKey b){
	return a.match!(
		(long x)    => b.match!((long y)    => x < y, _ => _mix()),
		(double x)  => b.match!((double y)  => x < y, _ => _mix()),
		(DasTime x) => b.match!((DasTime y) => x < y, _ => _mix())
	);
}


/* ************************************************************************* */
/* All time handling for one table's time column. */

struct TimeCoord {
	Units     unit;     // das units of the column (TT2000, US2000, UTC, ...)
	TimeStore store;
	int       colIdx;   // position of the time column within the SELECT row
	bool      isTt2k;   // TT2000 gets the exact int<->DasTime path

	/++ SQL cast applied to bound params.  Bounds travel as text params, so PG
	 + needs an explicit cast to the column type (`bigint >= $1` with a text $1
	 + has no operator).  Cast to the column type and PG parses the text. +/
	string sqlCast() const {
		final switch(store){
		case TimeStore.i8epoch:     return "::bigint";
		case TimeStore.f8epoch:     return "::double precision";
		case TimeStore.pgTimestamp: return "::timestamp";
		case TimeStore.utcText:     return "::text";
		}
	}

	/++ SQL param value for a bound given as a DasTime (range edges and the
	 + ">" continuation high-water).  Sent as a text param; PG casts it to the
	 + column type.  A bound only needs to be correct to ~the data cadence, so a
	 + sub-100ns double round-trip for non-tt2k epochs is harmless *here* (it is
	 + not harmless for ordering -- see keyOf/dtOf, which avoid it). +/
	string boundOf(const ref DasTime dt) const {
		final switch(store){
		case TimeStore.i8epoch:
			if(isTt2k){
				// tt2k is int64 ns since 2000 and only spans ~year 1707..2292; a
				// bound past that (e.g. 'forever' = year 3000) would silently wrap
				// the int64.  Saturate on a comfortably-in-range year gate: an
				// upper bound past range means +inf (include everything), a lower
				// bound means -inf.  (We gate on the year rather than the converted
				// value because the conversion itself overflows.)  In range we
				// still emit the exact integer toTt2k(), never a double.
				if(dt.year >= 2250) return to!string(long.max);
				if(dt.year <= 1750) return to!string(long.min);
				return to!string(dt.toTt2k());                   // exact
			}
			return to!string(cast(long) unit.convert(dt));       // UNTESTED arm
		case TimeStore.f8epoch:
			return to!string(unit.convert(dt));                  // UNTESTED arm
		case TimeStore.pgTimestamp:
		case TimeStore.utcText:
			return dt.isoc(9);                                   // UNTESTED arm
		}
	}

	/++ A row's time formatted as the next ">" continuation bound. +/
	string boundOfRow(Row row) const {
		final switch(store){
		case TimeStore.i8epoch:     return to!string(row[colIdx].as!long);
		case TimeStore.f8epoch:     return to!string(row[colIdx].as!double); // UNTESTED
		case TimeStore.pgTimestamp: return dtOf(row).isoc(9);               // UNTESTED
		case TimeStore.utcText:     return row[colIdx].as!string;           // UNTESTED
		}
	}

	/++ Cross-table comparison key in the stream's chosen variant. +/
	TimeKey keyOf(Row row, KeyVariant kv) const {
		final switch(kv){
		case KeyVariant.asLong:    return TimeKey(row[colIdx].as!long);
		case KeyVariant.asDouble:  return TimeKey(row[colIdx].as!double);
		case KeyVariant.asDasTime: return TimeKey(dtOf(row));
		}
	}

	/++ Row time -> DasTime.  Exact for tt2k (dt_from_tt2k inside Units.toTime);
	 + calendar-exact for the rest. +/
	DasTime dtOf(Row row) const {
		final switch(store){
		case TimeStore.i8epoch:
			return unit.toTime(row[colIdx].as!long);   // tt2k path is exact
		case TimeStore.f8epoch:
			return unit.toTime(row[colIdx].as!double);                     // UNTESTED
		case TimeStore.pgTimestamp:                                        // UNTESTED
			auto d = row[colIdx].as!DateTime;  // drops sub-second; see status note
			return DasTime(d.year, d.month, d.day, d.hour, d.minute, cast(double)d.second);
		case TimeStore.utcText:
			return DasTime(row[colIdx].as!string);                         // UNTESTED
		}
	}
}


/++ Pick one comparison-key variant for the whole stream.  Raw native compare
 + when every table shares one bare-numeric epoch (the fast, exact common case);
 + DasTime otherwise. +/
KeyVariant chooseVariant(const(TimeCoord)[] coords){
	if(coords.length == 0) return KeyVariant.asLong;
	const u0 = coords[0].unit;
	const s0 = coords[0].store;
	foreach(c; coords[1 .. $])
		if(c.store != s0 || c.unit != u0)
			return KeyVariant.asDasTime;   // heterogeneous -> safe calendar key
	final switch(s0){
	case TimeStore.i8epoch:     return KeyVariant.asLong;
	case TimeStore.f8epoch:     return KeyVariant.asDouble;
	case TimeStore.pgTimestamp:
	case TimeStore.utcText:     return KeyVariant.asDasTime;
	}
}


/* ************************************************************************* */
/* Unittests -- the DB-free logic.  The Row-driven arms (dtOf/keyOf/boundOfRow
 + for non-i8epoch columns) need a fixture table and are covered at close-out. */

unittest {  // keyLess, same-variant ordering (pure, no das2 init needed)
	assert( keyLess(TimeKey(1L), TimeKey(2L)));
	assert(!keyLess(TimeKey(2L), TimeKey(1L)));
	assert(!keyLess(TimeKey(5L), TimeKey(5L)));
	assert( keyLess(TimeKey(1.0), TimeKey(2.0)));
	assert(!keyLess(TimeKey(2.0), TimeKey(1.0)));
}

unittest {  // timeStoreOf mapping
	assert(timeStoreOf("int8")        == TimeStore.i8epoch);
	assert(timeStoreOf("float8")      == TimeStore.f8epoch);
	assert(timeStoreOf("timestamp")   == TimeStore.pgTimestamp);
	assert(timeStoreOf("timestamptz") == TimeStore.pgTimestamp);
	assert(timeStoreOf("text")        == TimeStore.utcText);
	bool threw = false;
	try { timeStoreOf("jsonb"); } catch(Exception) { threw = true; }
	assert(threw);
}

unittest {  // DasTime ordering through a TimeKey, and variant selection
	auto a = DasTime(2025, 11, 20);
	auto b = DasTime(2025, 11, 21);
	assert( keyLess(TimeKey(a), TimeKey(b)));
	assert(!keyLess(TimeKey(b), TimeKey(a)));

	auto tt = TimeCoord(Units("TT2000"), TimeStore.i8epoch, 0, true);
	auto us = TimeCoord(Units("us2000"), TimeStore.f8epoch, 0, false);
	auto ts = TimeCoord(Units("UTC"),    TimeStore.pgTimestamp, 0, false);

	assert(chooseVariant([tt, tt]) == KeyVariant.asLong);     // all tt2k -> raw long
	assert(chooseVariant([us, us]) == KeyVariant.asDouble);   // all us2000 -> double
	assert(chooseVariant([tt, us]) == KeyVariant.asDasTime);  // mixed -> calendar
	assert(chooseVariant([ts, ts]) == KeyVariant.asDasTime);  // pg ts -> calendar
	assert(chooseVariant([])       == KeyVariant.asLong);     // degenerate

	assert(tt.sqlCast() == "::bigint");
	assert(us.sqlCast() == "::double precision");
	assert(ts.sqlCast() == "::timestamp");
}

unittest {  // tt2k bound formatting is exact and matches DasTime.toTt2k
	auto tt = TimeCoord(Units("TT2000"), TimeStore.i8epoch, 0, true);
	auto dt = DasTime(2025, 11, 20, 1, 19, 0.0);
	assert(tt.boundOf(dt) == to!string(dt.toTt2k()));

	// Out-of-range bounds saturate instead of overflowing the int64.  'forever'
	// (year 3000) is past the tt2k ceiling (~2292), so an end bound there must
	// become long.max (include everything), not a wrapped negative.
	auto dtForever = DasTime("forever");
	assert(tt.boundOf(dtForever) == to!string(long.max));
	auto dtAncient = DasTime(1000, 1, 1, 0, 0, 0.0);
	assert(tt.boundOf(dtAncient) == to!string(long.min));
}
