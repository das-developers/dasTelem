#!/usr/bin/env dub
/+ dub.sdl:

	name "dastlm_l2db_reader"
	dependency "das3d" version="*" path="../deps/das3d"
	dependency "dpq2" version="*" path="../deps/dpq2"
   dependency "dastelem" version="*" path="../"
   subConfiguration "das3d" "dft"
   subConfiguration "dpq2" "static"
   dflags `-defaultlib=libphobos2.so`
   
	configuration "das3" {
		targetName "dastlm_l2db_reader"
		targetType "executable"
		versions   "das3"
	}

	configuration "das2" {
		targetName "dastlm_l2db_reader2"
		targetType "executable"
		versions   "das2"
	}
+/

// Copyright (C) 2025-2026 Chris Piker <chris-piker@uiowa.edu>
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

import core.stdc.stdlib: exit;

import std.algorithm: map, sort, any, countUntil;
import std.ascii:     isAlphaNum;
import std.array:     array, replicate;
import std.conv:      to;
import std.process:   environment;
import std.range:     tee;
import std.string:    format, join, split, strip, toUpper, rightJustify, leftJustify, indexOf, wrap;
import std.stdio:     write, writeln, writefln;

import das3.log:      loglevel, debugf, infof, errorf;
import das3.producer: getRdrOpts, StreamExc, StreamFmt, writeStreamHeader,
                      flushBinWriter, writeException, termSize;
import das3.time:     DasTime;

import dastelem.dbase;
import dastelem.dbstream;

// A single threaded das2/3 reader for calbirated table data

/* Static ***************************************************************** */

version(das2){
	immutable(StreamFmt) DASVER = StreamFmt.v22;

	const string PROG = "dastlm_l2db_reader2";
	const string STREAM_VER = "v2.2";
}
version(das3){
	immutable(StreamFmt) DASVER = StreamFmt.v30;

	const string PROG = "dastlm_l2db_reader";
	const string STREAM_VER = "v3.0";
}

/* ************************************************************************ */

int main(string[] pArgs){

	string sLevel = "info";

	bool bRealTime = false;
	bool bWait     = false;
	bool bListInfo = false;
	bool bTerse    = false;
	string sSets;
	string sParams;
	string sDatasets;
	float rPad = 1.0;

	string DBCONN = "postgresql://tlm_ro@localhost/dastelem";
	string sDbConn = DBCONN;
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getRdrOpts!DASVER(pArgs,
		PROG, // name
		"Read table data from PostgreSQL and write a das "~STREAM_VER~
		" stream", // summary
		PROG ~ " [options] COLLECTION [INSTANCE] BEGIN END", // USAGE
		// description
		PROG ~ " opens a connection to the database and reads Level 2 table
		data for a given INSTANCE of a COLLECTION from BEGIN to END times and
		outputs a das stream.  Upstream data storage is determined by the
		content of the tset_* tables in the dasTelem database.\v
		\v
		PARAMETERS\v
		The first manditory parameter is the table COLLECTION which can be found
		using the listing (-L) option.\v
		\v
		The optional second parameter is the INSTANCE of the collection, which 
		can also be found using the listing (-L) option. If a collection only
		has one instance, this parameter may be omitted. The purpose of a 
		collection instance is not pre-defined, but each instance often
		corresponds to a specific satellite in a multi-satellite formation.\v
		\v
		The third and fourth (or second and third) parameters are the BEGIN time
		and the END time for the data query. ISO-8601 style strings are prefered,
		but other time formats may work depending on the capabilities of the
		linked das2C library.\v
		\v
		Filtering:  By default all tables in a collection are queried sequentially
		which is usually not what you want. To select data from fewer tables use `-D`.
		Also, all parameters (coordinates and data) are output by default; restrict
		the output set with `-P`.  A das3 stream may drop any parameter including
		coordinates; a das2 stream always needs the time coordinate for its <x> axis.",

		// Footer
		"ENVIRONMENT\v
		The environment variable DASTELEM is present it provides the default
		database connection string.  If DASTELEM in not in your environment,
		the compiled in default
		is \""~DBCONN~"\".\v
		\v
		EXAMPLES\v
		* Read all data from a single day of the SolarWind collection:\v
		\v
		\f"~PROG~" SolarWind 2025-09-01 2025-09-02\v
		\v
		* Output all instances of the contact schedule dataset in the OPS (operations)
		collection for a month:\v
		\v
		\f"~PROG~" OPS -D Contact 2025-09-01 2025-10-01\v
		\v
		* Get one minute of TIS temperatures for instance SV2 of the BUS collection:\v
		\v
		\f"~PROG~" BUS SV2 -D TIS_Temps 2025-09-01T01:00 2025-09-01T01:01\v
		\v
		* Get only the main electronics box current and temperature, auto-selecting
		the required datasets:\v
		\v
		\f"~PROG~" BUS SV2 -P meb_cur,meb_temp 2025-08-05 2025-08-20\v
		\v
		* List the schemas, then a schema's collections, then a collection's datasets
		-- each extra path component drills one level deeper:\v
		\v
		\f"~PROG~" -L\v
		\f"~PROG~" -L sci\v
		\f"~PROG~" -L sci:SolarWind\v
		\v
		* Show full detail for one dataset:\v
		\v
		\f"~PROG~" -L sci:SolarWind:Mag\v
		\v
		* List the datasets in SolarWind regardless of which schema holds it (an empty
		component is a wildcard):\v
		\v
		\f"~PROG~" -L :SolarWind\v
		\v
		* Drive a shell loop over the dataset names in a collection (-t = terse, bare
		space separated names):\v
		\v
		\ffor ds in $("~PROG~" -L -t sci:SolarWind); do echo \"$ds\"; done\v
		\v
		SEE ALSO\v
		dastlm_l1db_reader - Stream Level 1 and Quicklook data\v
		\v
		AUTHOR\v
		Chris Piker <chris-piker@uiowa.edu>, Claude Opus 4.8",

		// getopt args
		"level|l",
		"The console logging level, one of debug, info, warning, error.  Defaults
		to info.", &sLevel,

		"database|d",
		"A PostgreSQL connection string.  Defaults to \""~sDbConn~"\" if not
		specified.", &sDbConn,

		"pad|p",
		"The amount of time to add to each requested time range so that line data
		are properly rendered on plots.  Defaults to " ~ format!"%.2f"(rPad) ~ " seconds.",
		&rPad,

		"list|L",
		"Don't output data; instead print what is defined in the telemetry database.
		BEGIN and END are ignored when listing.  Give an optional filter path in the
		COLLECTION argument position as a colon separated SCHEMA:COLLECTION:DATASET.
		Two things vary independently: the NUMBER of path components sets how deep the
		listing goes (no path lists schemas, one lists a schema's collections, two
		lists a collection's datasets, three prints a dataset's full detail), and the
		CONTENT of each component filters that level -- an empty component matches
		everything there (empty is the wildcard because no real name is ever empty,
		and it needs no shell escaping).  A trailing colon adds an empty component, so
		it descends one extra level.  See EXAMPLES.",
		&bListInfo,

		"terse|t",
		"Only meaningful with -L.  Print just the bare item names at the selected level
		(schemas, collections, or datasets) as a single space separated line, with no
		titles or grouping, for a shell `for` loop.  See EXAMPLES.",
		&bTerse,

		"datasets|D",
		"Instead of streaming all datasets in the collection, only output datasets
		in the given comma separated list.", &sDatasets,

		"params|P",
		"Select which parameters to OUTPUT as a comma separated list -- both
		coordinates and data may be named.  Without -P, every parameter is output.
		The time column is always read for ordering, but a das3 stream may drop the
		time coordinate (or any coordinate) from its output, since coordinates there
		are just annotations.  A das2 stream cannot: it must carry the time
		coordinate as its <x> axis, so excluding it from das2 is an error.  List the
		parameter names in a dataset with -L.", &sParams,

		"wait|w",
		"After the initial data are sent, keep the connection open and stream new
		rows as they are inserted (via LISTEN/NOTIFY) instead of exiting.", &bWait,

		"realtime|r",
		"Pace output to the data's natural cadence (1x real time) instead of
		emitting as fast as possible -- useful for replaying old data to a client
		at a live rate.  Independent of --wait: alone it paces a finite replay and
		exits; with --wait it paces a live tail.", &bRealTime

	)) return 13;


	loglevel(sLevel);

	string sColl;
	string sInst;
	string[] pDs;
	string[] pParams;
	DasTime dtBeg = DasTime(1900,1,1);
	DasTime dtEnd = DasTime(1900,1,1);

	if(pArgs.length > 1)
		sColl = pArgs[1];

	int nInst = (pArgs.length > 4) ? 1 : 0;
	if(nInst)
		sInst = pArgs[2];

	if(pArgs.length > (2 + nInst))
		dtBeg = DasTime(pArgs[2 + nInst]);
	if(pArgs.length > (3 + nInst))
		dtEnd = DasTime(pArgs[3 + nInst]);

	if(sDatasets.length > 0)
		pDs = sDatasets.split(",").map!(s => s.strip()).array;

	if(sParams.length > 0)
		pParams = sParams.split(",").map!(s => s.strip()).array;

	infof("Connecting to %s", sDbConn);
	Connection conn = new Connection(sDbConn);
	scope(exit) destroy(conn);
	
	// The -L opiton takes us down a whole different path, we're not even a das
	// reader at that point.  In list mode the COLLECTION positional is reused as
	// a colon separated SCHEMA:COLLECTION:DATASET filter path; BEGIN/END (and -D)
	// are not consulted.
	if(bListInfo)
		return listInfo(conn, parseListPath(sColl), bTerse);

	/* To read the DB the following are needed:
	 
	     1. The tables to query
	     2. The parameters to get for each table, including coordinates
	     3. The coordinate range to query
	   
	   To convert rows to packet data the following are needed:

	     1. The datasets and thier metadata and the input type of each param
	     2. The input type of each parameter and the order of output params

	   Unlike the L0 reader where all inputs are the same (a packet blob) 
	   There's a lot of overlap here.

	   To put one object in the driver seat, the DbStreamer produces
	   a TimeQueryInfo* structure.  Anything that can provide a range of 
	   compliant TblRows can by used by the streamer to produce data.

	   * Streamer could also provide a more generic QueryInfo() structure
	     that doesn't provide the extra fields needed for re-queries in 
	     coordinates.
	*/

	// -w (live re-query) and -r (natural-cadence pacing) are independent, like
	// the L1 reader: -r alone paces a finite replay and exits; -w alone tails
	// live; together they pace a live tail.  (NOT "-r implies -w".)

	// ====================================================================== //
	// FAIL LOUD ON STRUCTURAL ERRORS.  This is ground-data processing: a       //
	// metadata/configuration fault (a dataset with no vars, no time axis, or an //
	// unsupported time-column type) must HARD STOP, not skip-and-continue.  A   //
	// silently-short stream looks like success and the missing data "just isn't //
	// on the screen"; a thrown error becomes a client-visible |Ex| server error //
	// that gets immediate attention.  So any structural problem the streamer    //
	// hits at startup propagates here and is written as an exception (below).    //
	// Per-row DATA faults (NULLs, wrong-length arrays) are different -- those    //
	// fill+warn and keep streaming.  Rule: startup=structural=stop; row=data=go. //
	// ====================================================================== //

	// The streamer reads the tset_* metadata, builds the |Sx| + |Hx| headers
	// and one TableReader per dataset, then yields ubyte[] chunks: the header
	// blob first, then one |Pd| packet per row in global time order.
	size_t uPktsOut = 0;
	try{
		auto streamer = DbStreamer!DASVER(
			conn, sColl, sInst, pDs, pParams, dtBeg, dtEnd, rPad, bWait, bRealTime
		);
		streamer.tee!( _ => uPktsOut++).flushBinWriter;
	}
	catch(Exception ex){
		if(uPktsOut == 0)
			writeStreamHeader!DASVER();

		writeException!DASVER(StreamExc.Server, ex.toString() /* ex.msg */);
		// A server-side |Ex| is a real failure -> non-zero exit so the calling
		// server/shell/cron sees it.  (NoData below is a normal empty result -> 0.)
		return 1;
	}


	string sBeg = dtBeg.isoc();
	string sEnd = dtEnd.isoc();
	// uPktsOut counts the header blob (1) plus one element per packet.  Under
	// --wait, zero data is normal (keep listening), so only flag NoData in the
	// batch case.  The header element makes the data-present threshold 2.
	if(!bWait && uPktsOut < 2)
		writeException!DASVER(
			StreamExc.NoData, format!"No data in range %s to %s"(sBeg, sEnd)
		);
	else
		infof("%u stream elements output for range %s to %s", uPktsOut, sBeg, sEnd);

	return 0;
}

/* ************************************************************************ */
/* Utilities */

/* Keeping wierd stuff out of DB queries */
ref string tok_or_exit(ref string s){
	foreach(c; s){
		if(!isAlphaNum(c)){
			errorf("'%s' is not an ASCII alphanumeric value.", s);
			exit(3);
		}
	}
	return s;
}

/* ************************************************************************ */

/* Shorten "thing.as!(string) to just _s(thing)" */
string _s(in Value v){  return v.as!(string); }

/* Write a labeled value.  A stringArray (sSep set) whose items run long is broken
   one-per-line, aligned under the label; everything else prints inline.  sPrefix
   is the full label column, e.g. "   From:   ", and continuation lines indent to
   its width. */
void writeListVal(string sIndent, string sPrefix, string sValue, string sSep){
	string[] items = sSep.length ? sValue.split(sSep) : [sValue];
	if(items.length > 1 && items.any!(s => s.length > 30)){
		writeln(sIndent ~ sPrefix ~ items[0]);
		string sCont = sIndent ~ replicate(" ", sPrefix.length);
		foreach(it; items[1 .. $])
			writeln(sCont ~ it);
	}
	else
		writeln(sIndent ~ sPrefix ~ sValue);
}

/* --- -L gutter: an aligned left rail of das index shapes ------------------- *
 + Every shaped row (the dataset line + each var line) carries a fixed-width
 + "[ ... ]" gutter built from shapeTokens(); the column letters i,j,k,... label
 + the ARRAY indices (distinct from the X/Y/Z plot axes in the dim headers).
 + Reading a gutter column top-to-bottom shows which vars vary with which index
 + -- i.e. the dataset's broadcast/degeneracy structure at a glance. */

// Per-slot column widths across all shapes in a dataset (min 1; '-' and '*'
// are 1 wide, an extent like "48" is 2).
int[] slotWidths(const(int[])[] shapes, const(int)[] combined){
	int[] w; w.length = combined.length;
	foreach(ref x; w) x = 1;
	void acc(const(int)[] s){
		foreach(i, tok; shapeTokens(s))
			if(i < w.length && cast(int)tok.length > w[i]) w[i] = cast(int)tok.length;
	}
	acc(combined);
	foreach(s; shapes) acc(s);
	return w;
}

// Total rendered width of a gutter for the given slot widths.
int railW(const(int)[] w){
	int n = cast(int)w.length;
	int sum = 0; foreach(x; w) sum += x;
	return 2 + sum + (n > 0 ? n - 1 : 0);   // '[' + slots + (n-1) gaps + ']'
}

// Width of the internal-index marker column ([V3]/[S*]/...) that follows the
// external gutter on a var line.
enum INT_MARKER_W = 5;

// Column where ALL text (names, roles, descriptions) begins -- past the external
// shape gutter AND the internal marker, so prose never sits directly above or
// below the index depiction.  Every row type leads to this column.
int textLead(const(int)[] w){ return railW(w) + INT_MARKER_W + 2; }

// Render a shape into the aligned gutter; a short shape pads with '-'.
string gutter(const(int)[] pShape, const(int)[] aWidth){
	auto toks = shapeTokens(pShape);
	string s = "[";
	foreach(i, wd; aWidth)
		s ~= (i ? " " : "") ~ rightJustify(i < toks.length ? toks[i] : "-", wd);
	return s ~ "]";
}

// The "i j k ..." index-letter legend aligned over the gutter columns.
string gutterLegend(const(int)[] aWidth){
	string s = " ";   // under '['
	foreach(i, wd; aWidth)
		s ~= (i ? " " : "") ~ rightJustify("" ~ cast(char)('i' + i), wd);
	return s;
}

struct VarInfo{
	short nComps;
	int[] pShape;
	string[] pComps;
	string[] pCol;
	string sFrame;
	string sCompSys;
	string sUnits;
	string sDataSrc;   // col | seq | vals

	// A var line: <gutter>    <use>  <kind>  (units)  <source>.  The gutter (the
	// shared shapeTokens, aligned to aWidth) is the left rail; the source mirrors
	// the stream's element -- col backing column(s), seq min/step, vals list.
	void print(string sUse, const(int)[] aWidth){
		// Kind = the INTERNAL index marker (uppercase, per the das external/internal
		// convention: lowercase i,j,k = external gutter; uppercase = internal).  A
		// geometric vector is [V<comps>] -- the marker is compsys (a frame'd vector,
		// even 1-component like EFI-EHF [V1]), NOT comps>1.  Scalars have no internal
		// index, so no bracket (absence == plain scalar).  [S<N>]/[S*] string and
		// [B<N>] blob slot in here once the listing query carries semantic.
		string sKind = sCompSys.length ? format!"[V%d]"(nComps) : "";
		// () == units; dimensionless is the empty unit, shown as "( )" (CDAWeb style).
		string sUnit = sUnits.length ? "(" ~ sUnits ~ ")" : "( )";
		string sFrom;
		switch(sDataSrc){
		case "seq":
			sFrom = (pCol.length >= 2)
				? format!"seq   min=%s, step=%s"(pCol[0], pCol[1]) : "seq   (?)";
			break;
		case "vals":
			sFrom = format!"vals  %s"(pCol.join(", "));
			break;
		default: // col
			sFrom = format!"col   %s"(pCol.join(", "));
		}
		// external shape and internal marker ADJACENT == the item's full index
		// signature "[external][internal]"; then use, units, source, all starting
		// at textLead (past both index columns).
		writefln("%s%s  %-10s %-14s %s",
			gutter(pShape, aWidth), leftJustify(sKind, INT_MARKER_W), sUse, sUnit, sFrom);
	}
}

struct DimInfo{
	string sPhysDim;
	string sTitle;
	string sAxis;
	int    iSeq;
	VarInfo[string] mVars;
	this(string _pdim){ sPhysDim = _pdim; }

	// A dimension header (unshaped -- the gutter is a blank rail here; shapes ride
	// the var lines below).  sRole is coord/annot/data; sAxisLabel is the plot
	// axis letter (X..W) for coords/annotations, empty for data.
	void print(string sName, const(int)[] aWidth, string sRole, string sAxisLabel){
		// The plot axis joins the role word in {}: "{X} coord" / "{Y} annot", with
		// plain "data" when there's no axis.  It sits in the column right after the
		// index shape -- near enough to the array index to compare, but a distinct
		// column and a {} (plotting) vs [] (structure) enclosure, so the reader never
		// fuses "axis" with "index" (the ISTP DEPEND_n mistake das refuses).  {} also
		// wraps the physical dimension (the cross-dataset composability key).
		string sRoleAx = sAxisLabel.length ? format!"{%s} %s"(sAxisLabel, sRole) : sRole;
		string sFr;
		foreach(_, ref v; mVars) if(v.sFrame.length){ sFr = " frame " ~ v.sFrame; break; }
		string sT = sTitle.length ? "\"" ~ sTitle ~ "\"" : "";
		writefln("\n%s%-11s %-8s {%s}%s  %s",
			replicate(" ", textLead(aWidth)), sRoleAx, sName, sPhysDim, sFr, sT);

		foreach(sUse; orderedUses(mVars.keys))
			mVars[sUse].print(sUse, aWidth);
	}
}

// Order var roles for display: the composing pair first (reference, offset),
// then center, then derived aspects.  Unknown roles fall to the end, alphabetical.
string[] orderedUses(string[] uses){
	static immutable order = ["reference","offset","center","width","norm",
	                          "std_dev","min","max","average","count"];
	uses.sort!((a, b){
		auto ia = order.countUntil(a); auto ib = order.countUntil(b);
		if(ia < 0) ia = int.max; if(ib < 0) ib = int.max;
		if(ia != ib) return ia < ib;
		return a < b;
	});
	return uses;
}

struct DsInfo{
	string sTitle;
	string sSummary;
	string sSource;
	string sSourceSep;      // separator if source is a stringArray, else ""
	string[string] mTables; // Table by instance
	DimInfo[string] mDims;

	void print(string sName, string sIndent){
		// Gather every var shape, fold to the dataset shape, size the gutter.
		int[][] aShapes;
		foreach(_, ref dim; mDims) foreach(__, ref v; dim.mVars) aShapes ~= v.pShape;
		int[] aComb  = combineShapes(cast(const(int[])[])aShapes);
		int[] aWidth = slotWidths(cast(const(int[])[])aShapes, aComb);
		string sRail = replicate(" ", railW(aWidth));
		string sTab  = mTables.byValue().join(", ");

		// The i/j/k legend labels the array-index gutter columns; the plot axes
		// show as [X]/[Y]/... on the dim headers, so the letters alone carry the
		// distinction (no warning text needed).  Table is NOT parenthesized -- ()
		// is reserved for units.
		// Wrap prose to the real terminal width (0 on a pipe -> fall back to 80),
		// hanging-indented under the rail.  Descriptions ride in "double quotes" so
		// they stand out from the fixed structural elements; double (not single) so
		// an apostrophe in the prose ("Trattner's") doesn't collide with the quote.
		int nCols = termSize()[0]; if(nCols < 40) nCols = 80;
		string sHang = replicate(" ", textLead(aWidth));   // all text aligns here

		writeln("");
		writeln(gutterLegend(aWidth));
		writefln("%s%s%s   rank %d   \"%s\"",
			gutter(aComb, aWidth), replicate(" ", INT_MARKER_W + 2), sName,
			aComb.length, sTitle);
		if(sSummary.length > 1) write(wrap("\"" ~ sSummary ~ "\"", nCols, sHang, sHang));
		writefln("%stable %s", sHang, sTab);
		if(sSource.length > 1){
			if(sSourceSep.length) writeListVal(sHang, "from ", sSource, sSourceSep);
			else write(wrap("from \"" ~ sSource ~ "\"", nCols, sHang, sHang));
		}

		// Order: coords by plot axis (x,y,z,u,v,w) then seq, data last.  The first
		// coord on a given axis is the primary (coord X); later ones annotate it
		// (annot X) -- mirrors the stream's axis= vs annotation= split.
		auto aDims = mDims.keys;
		aDims.sort!((a, b){
			bool ca = mDims[a].sAxis.length > 0, cb = mDims[b].sAxis.length > 0;
			if(ca != cb) return ca;
			if(ca){
				auto ia = "xyzuvw".indexOf(mDims[a].sAxis[0]);
				auto ib = "xyzuvw".indexOf(mDims[b].sAxis[0]);
				if(ia != ib) return ia < ib;
			}
			if(mDims[a].iSeq != mDims[b].iSeq) return mDims[a].iSeq < mDims[b].iSeq;
			return a < b;
		});
		bool[string] mAxisSeen;
		foreach(sDim; aDims){
			string sAxis = mDims[sDim].sAxis;
			string sRole, sAxisLabel;
			if(sAxis.length){
				sAxisLabel = sAxis.toUpper();
				if(sAxis in mAxisSeen){ sRole = "annot"; }
				else { sRole = "coord"; mAxisSeen[sAxis] = true; }
			}
			else sRole = "data";
			mDims[sDim].print(sDim, aWidth, sRole, sAxisLabel);
		}
	}
}

struct InstInfo {
	string sTitle;
	string sSummary;
}

struct CollInfo{
	string sTitle;
	string sSummary;
	string sSchema;

	InstInfo[string] mInst;
	DsInfo[string] mDs;

	this(string t){sTitle = t; }

	void print(string sName){

		if(sSchema.length > 0)
			writeln(format!"\n[%s] %s - %s"(sSchema, sName, sTitle));
		else
			writeln(format!"\n%s - %s"(sName, sTitle));
		if(sSummary.length > 0) writeln(format!"    %s"(sSummary));

		foreach(sDs, ref DsInfo ds; mDs)
			ds.print(sDs, "   ");
	}
}

/* The optional -L filter, parsed from the colon separated path.  Two orthogonal
   axes ride in one string: `level` (how deep to list) comes from the COUNT of
   colon components; the s* values (how to filter each level) come from their
   CONTENT, where an empty value is the match-all wildcard. */
struct ListFilter{
	int    level;      // 0=schemas 1=collections 2=datasets 3=full dataset detail
	string sSchema;    // empty = match every schema
	string sColl;      // empty = match every collection
	string sDataset;   // empty = match every dataset
}

/* Parse the -L positional filter path "SCHEMA:COLLECTION:DATASET".  The number
   of colon-separated components sets `level` (0 for no path, up to 3); a
   trailing colon yields a trailing empty component and so bumps the level by one
   while wildcarding that deepest level.  An empty (or omitted) component is the
   match-all wildcard: the sentinel is empty precisely because a real name can
   never be the empty string, so there is no collision with a name like "all"
   and no wildcard metacharacter for the shell to expand.  More than three
   components is an error. */
ListFilter parseListPath(string sPath){
	ListFilter f;
	sPath = sPath.strip();
	if(sPath.length == 0)
		return f;   // level 0: list the schemas

	string[] parts = sPath.split(":");
	if(parts.length > 3){
		errorf("Too many ':' components in list path '%s'; expected at most "~
		       "SCHEMA:COLLECTION:DATASET", sPath);
		exit(3);
	}
	f.level = cast(int)parts.length;
	if(parts.length > 0) f.sSchema  = parts[0].strip();
	if(parts.length > 1) f.sColl    = parts[1].strip();
	if(parts.length > 2) f.sDataset = parts[2].strip();
	return f;
}

/* Dispatch the listing to the right depth.  `level` (from the path's component
   count) decides how deep we go; terse mode collapses any level to bare item
   names.  Filtering (the s* values) is applied uniformly at every depth via the
   `$N = '' OR col = $N` wildcard idiom -- an empty component matches all. */
int listInfo(ref Connection pConn, ListFilter filter, bool bTerse)
{
	switch(filter.level){
	case 0:  return listSchemas(pConn, filter, bTerse);
	case 1:  return listCollections(pConn, filter, bTerse);
	case 2:  return listDatasets(pConn, filter, bTerse);
	default: // level 3: full per-dataset detail, or just the names if terse
		if(bTerse) return listDatasets(pConn, filter, bTerse);
		return listDatasetDetail(pConn, filter);
	}
}

/* Level 0: the schemas that have any L2 collections, with a collection count. */
int listSchemas(ref Connection pConn, ListFilter filter, bool bTerse)
{
	QueryParams p;
	p.query("select dbschema, count(*) as ncoll from tset_t
  group by dbschema order by dbschema;");

	string[] aTerse;
	bool bAny = false;
	foreach(row; pConn.execParams(p).rangify()){
		bAny = true;
		string sSchema = _s(row["dbschema"]);
		// ncoll is count(*) -> int8 in BINARY format (execParams); .as!long works
		// directly, but _s/.as!string would trip the dpq2 text-format footgun.
		if(bTerse) aTerse ~= sSchema;
		else       writeln(format!"%s (%s collections)"(sSchema, row["ncoll"].as!long));
	}
	if(!bAny){
		errorf("No level 2 data schemas defined");
		return 3;
	}
	// Terse: one space-separated line (no per-item newlines -- vertical space is
	// precious and these names are space-free identifiers, so a shell `for` loop
	// word-splits the line cleanly).
	if(bTerse) writeln(aTerse.join(" "));
	return 0;
}

/* Level 1: collections in the matched schema(s), name [schema] - title. */
int listCollections(ref Connection pConn, ListFilter filter, bool bTerse)
{
	QueryParams p;
	// title via the join ON clause (not WHERE) so a titleless collection is not
	// silently demoted out of a LEFT JOIN -- see listDatasetDetail for the why.
	p.query("select tset_t.collection as collection, dbschema, pval
  from tset_t left join tset_prop_t
    on (tset_t.collection = tset_prop_t.collection and pname = 'title')
  where ($1 = '' or dbschema = $1)
    and ($2 = '' or tset_t.collection = $2)
  order by dbschema, collection;", filter.sSchema, filter.sColl);

	string[] aTerse;
	bool bAny = false;
	foreach(row; pConn.execParams(p).rangify()){
		bAny = true;
		string sColl = _s(row["collection"]);
		if(bTerse){ aTerse ~= sColl; continue; }
		string sTitle = row["pval"].isNull ? "" : _s(row["pval"]);
		// Schema before name: containers read big-to-small, left-to-right.
		writeln(format!"[%s] %s - %s"(_s(row["dbschema"]), sColl, sTitle));
	}
	if(!bAny){
		errorf("No level 2 data collections match the given filter");
		return 3;
	}
	if(bTerse) writeln(aTerse.join(" "));
	return 0;
}

/* Level 2: datasets under the matched collection(s).  Decorated output groups
   datasets beneath a collection header; terse output is the bare dataset names.
   tset_ds_t is LEFT joined so a collection with no datasets still prints its
   header (decorated) rather than vanishing. */
int listDatasets(ref Connection pConn, ListFilter filter, bool bTerse)
{
	QueryParams p;
	p.query("select tset_t.collection as collection, tset_t.dbschema as dbschema,
       tset_ds_t.dataset as dataset, tset_ds_prop_t.pval as pval
  from tset_t
    left join tset_ds_t on (tset_t.collection = tset_ds_t.collection)
    left join tset_ds_prop_t on (tset_ds_t.collection = tset_ds_prop_t.collection
       and tset_ds_t.dataset = tset_ds_prop_t.dataset and tset_ds_prop_t.pname = 'title')
  where ($1 = '' or tset_t.dbschema = $1)
    and ($2 = '' or tset_t.collection = $2)
    and ($3 = '' or tset_ds_t.dataset = $3)
  order by tset_t.dbschema, tset_t.collection, tset_ds_t.dataset;",
	        filter.sSchema, filter.sColl, filter.sDataset);

	string[] aTerse;
	bool bAny = false;
	string sCurKey = "\xff";   // a key no (schema,collection) can equal
	foreach(row; pConn.execParams(p).rangify()){
		bAny = true;
		string sColl = _s(row["collection"]);
		string sSchema = _s(row["dbschema"]);

		if(!bTerse){
			string sKey = sSchema ~ "\0" ~ sColl;
			if(sKey != sCurKey){
				// Schema before name: containers read big-to-small.
				writeln(format!"\n[%s] %s"(sSchema, sColl));
				sCurKey = sKey;
			}
		}

		// LEFT JOIN: a collection with no datasets yields a NULL dataset row.
		if(row["dataset"].isNull)
			continue;
		string sDs = _s(row["dataset"]);
		if(bTerse){ aTerse ~= sDs; continue; }
		string sTitle = row["pval"].isNull ? "" : _s(row["pval"]);
		writeln(format!"   %s - %s"(sDs, sTitle));
	}
	if(!bAny){
		errorf("No level 2 data collections match the given filter");
		return 3;
	}
	// A matched collection may legitimately have no datasets, leaving aTerse
	// empty -- emit nothing then (a clean zero-iteration `for` loop) rather than
	// a stray blank line.
	if(bTerse && aTerse.length > 0) writeln(aTerse.join(" "));
	return 0;
}

/* Level 3: full per-dataset detail (dims, vars, columns) for every dataset that
   matches the filter.  This is the original verbose listing. */
int listDatasetDetail(ref Connection pConn, ListFilter filter)
{
	CollInfo[string] mColls;

	// Get plot data axis, bi-directional map
	// TODO: Make the printout find the next axis given all the
	//       coords in a dataset
	// string[int] mOrder;

	QueryParams p;

	// Collections matching the schema + collection path components.  The
	// `$N = '' OR col = $N` idiom lets an empty filter component match every row
	// without building dynamic SQL -- an empty string is never a valid name, so
	// it is a safe wildcard sentinel.
	//
	// The pname='title' predicate lives in the JOIN's ON clause, NOT the WHERE:
	// a WHERE pname='title' after a LEFT JOIN silently demotes it to an inner
	// join and drops any collection that has no title property at all (the data
	// vanishes from the listing -- the very silent-short-output failure we guard
	// against elsewhere).  In the ON clause the outer join survives and a
	// titleless collection comes through with a NULL pval.
	p.query("select tset_t.collection as collection, dbschema, pval
  from tset_t left join tset_prop_t
    on (tset_t.collection = tset_prop_t.collection and pname = 'title')
  where ($1 = '' or dbschema = $1)
    and ($2 = '' or tset_t.collection = $2)
  order by dbschema, collection;", filter.sSchema, filter.sColl);

	foreach(row; pConn.execParams(p).rangify()){
		string sColl = _s(row["collection"]);
		auto coll = CollInfo();
		coll.sSchema = _s(row["dbschema"]);
		// WHERE pinned pname='title', so a non-null pval IS the title (the left
		// join yields a NULL pval for a collection with no title property).
		if(! row["pval"].isNull)
			coll.sTitle = _s(row["pval"]);
		mColls[sColl] = coll;
	}
	if(mColls.length == 0){
		errorf("No level 2 data collections match the given filter");
		return 3;
	}

	// make the instance info
	foreach(sColl, ref CollInfo coll; mColls){
		p.query("select collection, instance, pname, pval 
  from tset_inst_t left join tset_inst_prop_t using(collection,instance)
  where collection = $1 order by collection, instance, pname;", sColl);

		foreach(row; pConn.execParams(p).rangify()){
			string sInst = _s(row["instance"]);
			if(!(sInst in coll.mInst))
				coll.mInst[sInst] = InstInfo();
			
			if( row["pname"].isNull())
				continue;
			switch(_s(row["pname"])){
			case "title": coll.mInst[sInst].sTitle = _s(row["pval"]); break;
			case "summary": coll.mInst[sInst].sSummary = _s(row["pval"]); break;
			default: break;
			}
		}
	}

	// Make the dataset level info.  Every per-dataset query below carries the
	// same dataset-component filter ($2) so the dim/var/table loops only ever
	// reference datasets that survived into coll.mDs (a missing-key AA access
	// would otherwise throw).
	foreach(sColl, ref CollInfo coll; mColls){

		// The basic dataset info
		p.query("select dataset,pname,pval,psep
  from tset_ds_t left join tset_ds_prop_t using(collection,dataset)
  where collection = $1 and ($2 = '' or dataset = $2)
  order by dataset, pname;", sColl, filter.sDataset);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			if(!(sDs in coll.mDs))
				coll.mDs[sDs] = DsInfo();

			// Left join: a dataset with no properties yields NULL pname/pval.
			if(row["pname"].isNull())
				continue;

			string sPropVal  = _s(row["pval"]);
			switch(_s(row["pname"])){
			case "title":   coll.mDs[sDs].sTitle = sPropVal; break;
			case "summary": coll.mDs[sDs].sSummary = sPropVal; break;
			case "source":
				coll.mDs[sDs].sSource = sPropVal;
				coll.mDs[sDs].sSourceSep = row["psep"].isNull ? "" : _s(row["psep"]);
				break;
			default: break;
			}
		}

		// Now link in the tables
		p.query("select dataset,instance,datable
  from tset_ds_t left join tset_ds_inst_t using (collection,dataset)
  where collection = $1 and ($2 = '' or dataset = $2)
  order by dataset, instance;", sColl, filter.sDataset);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			string sInst = _s(row["instance"]);
			string sTable  = _s(row["datable"]);

			coll.mDs[sDs].mTables[sInst] = sTable;
		}
	}

	// Make the dimension level
	foreach(sColl, ref CollInfo coll; mColls){

		p.query("select dataset,param,pdim,axis,seq,pname,pval
from tset_ds_dim_t left join tset_ds_dim_prop_t using (collection,dataset,param)
where collection = $1 and ($2 = '' or dataset = $2)
order by dataset, param, pname;", sColl, filter.sDataset);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			string sDim = _s(row["param"]);
			if(!(sDim in coll.mDs[sDs].mDims))
				coll.mDs[sDs].mDims[sDim] = DimInfo(_s(row["pdim"]) );

			DimInfo* pDim = &(coll.mDs[sDs].mDims[sDim]);
			pDim.iSeq = row["seq"].isNull ? 0 : row["seq"].as!int;
			// pdim/axis come from tset_ds_dim_t (always present); pname/pval
			// come from the left-joined prop table and are NULL for a
			// property-less dimension.
			if(!row["pname"].isNull() && _s(row["pname"]) == "title")
				pDim.sTitle = _s(row["pval"]);
			if(!row["axis"].isNull()) pDim.sAxis = _s(row["axis"]);
		}
	}

	// Fill in variable info
	// NOTE: We have postgresql casting the varchar(N)[] array as general text
	//       so that we can put data in string[] instead of char[32][].
	foreach(sColl, ref CollInfo coll; mColls){
		// All datasrc kinds are listed: 'col' rides in the packet, 'seq'/'vals'
		// are header constants (sequence/values) the stream also emits, so the
		// overview must show them too (the old datasrc='col' filter hid them).
		p.query("select
dataset,param,use,comps,cnames::text[],datasrc,vardata as col, units, shape, frame, compsys, dirs
from tset_ds_var_t where collection = $1 and ($2 = '' or dataset = $2)
  order by dataset,param,use;", sColl, filter.sDataset);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			string sDim = _s(row["param"]);
			string sUse = _s(row["use"]);

			if(!(sUse in coll.mDs[sDs].mDims[sDim].mVars))
				coll.mDs[sDs].mDims[sDim].mVars[sUse] = VarInfo();
			VarInfo* pInfo = &(coll.mDs[sDs].mDims[sDim].mVars[sUse]);

			pInfo.sDataSrc = _s(row["datasrc"]);
			pInfo.pCol   = row["col"].as!(string[]);
			pInfo.pShape = row["shape"].as!(int[]);
			pInfo.nComps = row["comps"].isNull() ? 1 : row["comps"].as!short;
			pInfo.sUnits = _s(row["units"]);
			// compsys is the vector marker (read it even when dirs is null, so a
			// single-component vector like EFI-EHF still reads as [V1]); cnames/frame
			// are the labels/frame that ride along.
			if(!row["compsys"].isNull()) pInfo.sCompSys = _s(row["compsys"]);
			if(!row["frame"].isNull())   pInfo.sFrame   = _s(row["frame"]);
			if(!row["cnames"].isNull())  pInfo.pComps   = row["cnames"].as!(string[]);
		}
	}

	// Now write out the merged info
	foreach(sColl, ref CollInfo coll; mColls)
		coll.print(sColl);

	return 0;
}
