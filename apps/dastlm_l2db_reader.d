#!/usr/bin/env dub
/+ dub.sdl:

	name "dastlm_l2db_reader"
	dependency "das2" version="*" path="../../das2D"
	dependency "dpq2" version="*" path="../../dpq2"
   dependency "dastelem" version="*" path="../"
   subConfiguration "das2" "spice"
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

import core.stdc.stdlib: exit;

import std.algorithm: map, sort, any;
import std.ascii:     isAlphaNum;
import std.array:     array, replicate;
import std.conv:      to;
import std.process:   environment;
import std.range:     tee;
import std.string:    format, join, split, strip, toUpper;
import std.stdio:     writeln;

import das2.log:      loglevel, debugf, infof, errorf;
import das2.producer: getRdrOpts, StreamExc, StreamFmt, writeStreamHeader, 
                      flushBinWriter, writeException;
import das2.time:     DasTime;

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

struct VarInfo{
	short nComps;
	int[] pShape;
	string[] pComps;
	string[] pCol;
	string sFrame;
	string sCompSys;
	string sUnits;

	void print(string sUse, string sIndent){

		string sShape = format!"[*;%s]"(pShape.map!(n => format!"%s"(n)).join(";").array);
		string sFrom  = to!string(pCol.join(";").array);
		if(pComps.length > 0){
			writeln(format!"%s %s values from col \"%s\" as %s in %s with shape %s"(
				sIndent,sUse,sFrom,sUnits,sFrame,sShape
			));
		}
		else{
			writeln(format!"%s %s values from col \"%s\" as %s with shape %s"(sIndent,sUse,sFrom,sUnits,sShape));
		}
	}
}

struct DimInfo{
	string sPhysDim;
	string sTitle;
	string sAxis;
	int    iSeq;
	VarInfo[string] mVars;
	this(string _pdim){ sPhysDim = _pdim; }

	void print(string sName, string sIndent){
		if(sAxis.length > 0)
			writeln(format!"\n%s%s: %s [%s] - %s"(sIndent, sAxis.toUpper(), sName, sPhysDim, sTitle));

		// TODO: actually calculate the data axis, don't assume it's Y!
		else
			writeln(format!"\n%sY: %s [%s] - %s"(sIndent, sName, sPhysDim, sTitle));

		foreach(sUse, ref VarInfo var; mVars){
			var.print(sUse, sIndent ~ "  ");
		}

	}
}

struct DsInfo{
	string sTitle;
	string sSummary;
	string sSource;
	string sSourceSep;      // separator if source is a stringArray, else ""
	string[string] mTables; // Table by instance
	DimInfo[string] mDims;

	void print(string sName, string sIndent){
		writeln(format!"\n%s%s - %s"(sIndent, sName, sTitle));

		if(sSummary.length > 1)
			writeln(format!"%s   %s"(sIndent, sSummary));
		if(sSource.length > 1)
			writeListVal(sIndent, "   From:   ", sSource, sSourceSep);

		// If this is a single instance table set only print the lone
		// table
		if(mTables.length == 1){
			foreach(sInst, sTable; mTables){
				writeln(format!"%s   Table:  %s"(sIndent, sTable));
				break;
			}
		}
		else{
			writeln(format!"%s   Tables: %s"(sIndent, mTables.byValue().join( ", ")));
		}

		// The mDims AA is unordered; print coords first, then data, each by seq,
		// mirroring the das3 stream's element order.
		auto aDims = mDims.keys;
		aDims.sort!((a, b){
			bool ca = mDims[a].sAxis.length > 0;
			bool cb = mDims[b].sAxis.length > 0;
			if(ca != cb)                       return ca;
			if(mDims[a].iSeq != mDims[b].iSeq) return mDims[a].iSeq < mDims[b].iSeq;
			return a < b;
		});
		foreach(sDim; aDims)
			mDims[sDim].print(sDim, sIndent ~ "   ");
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
			case "title":  coll.mDs[sDs].sTitle = sPropVal; break;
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
		p.query("select
dataset,param,use,comps,cnames::text[],vardata as col, units, shape, frame, compsys, dirs
from tset_ds_var_t where collection = $1 and ($2 = '' or dataset = $2)
  and datasrc = 'col' order by dataset,param,use;", sColl, filter.sDataset);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			string sDim = _s(row["param"]);
			string sUse = _s(row["use"]);

			if(!(sUse in coll.mDs[sDs].mDims[sDim].mVars))
				coll.mDs[sDs].mDims[sDim].mVars[sUse] = VarInfo();
			VarInfo* pInfo = &(coll.mDs[sDs].mDims[sDim].mVars[sUse]);

			pInfo.pCol   = row["col"].as!(string[]);
			pInfo.pShape = row["shape"].as!(int[]);
			pInfo.nComps = row["comps"].isNull() ? 1 : row["comps"].as!short;
			pInfo.sUnits = _s(row["units"]);
			if(!row["dirs"].isNull()){
				pInfo.pComps = row["cnames"].as!(string[]);
				pInfo.sFrame = _s(row["frame"]);
				pInfo.sCompSys = _s(row["compsys"]);
			}
		}
	}

	// Now write out the merged info
	foreach(sColl, ref CollInfo coll; mColls)
		coll.print(sColl);

	return 0;
}
