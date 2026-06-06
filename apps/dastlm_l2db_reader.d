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

import std.algorithm: map;
import std.ascii:     isAlphaNum;
import std.array:     array;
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
		can also be found using the listing (-L) option.  If a collection only
		has one instance, this parameter may be omitted.  The purpose of a 
		collection instance is not pre-defined, but each instance often
		corresponds to a specific satellite in a multi-satellite formation.\v
		\v
		The third and fourth (or second and third) parameters are the BEGIN time
		and the END time for the data query.  ISO-8601 style strings are prefered,
		but other time formats may work depending on the capabilities of the
		linked das2C library.\v
		\v
		Filtering:  By default all tables in a collection are queried sequentially.
		To select data from fewer tables use `-D`.  Also, all parameters for all
		tables are output by default. To restrict output parameters use `-P`. Only
		data parameters may be filtered.  Coordinates (such as time) are always
		output.",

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
		"Don't actually output any data, just print collections, instances, datasets,
		and parameters from the telemetery database to stderr. BEGIN and END aren't
		used when listing datasets.  Note: If the COLLECTION parameter is present, 
		then the output will be restricted to just a single collection.",  &bListInfo,

		"datasets|D",
		"Instead of streaming all datasets in the collection, only output datasets
		in the given comma separated list.", &sDatasets,

		"params|P",
		"Select the parameters (variables) that should be output using a comma separated
		list. The parameters available in each dataset vary greatly.  To get a list of
		parameters in a dataset use -L.", &sParams,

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
	// reader at that point
	if(bListInfo)
		return listInfo(conn, sColl, pDs);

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
	string[string] mTables; // Table by instance
	DimInfo[string] mDims;

	void print(string sName, string sIndent){
		writeln(format!"\n%s%s - %s"(sIndent, sName, sTitle));

		if(sSummary.length > 1)
			writeln(format!"%s   %s"(sIndent, sSummary));
		if(sSource.length > 1)
			writeln(format!"%s   From:   %s"(sIndent, sSource));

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

		foreach(sDim, ref DimInfo dim; mDims)
			dim.print(sDim, sIndent ~ "   ");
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

		writeln(format!"\n%s - %s"(sName, sTitle));
		if(sSummary.length > 0) writeln(format!"    %s"(sSummary));

		foreach(sDs, ref DsInfo ds; mDs)
			ds.print(sDs, "   ");
	}
}

int listInfo(ref Connection pConn, string sOnlyCat, string[] pDs)
{
	CollInfo[string] mColls;
	if(sOnlyCat.length > 0) mColls[sOnlyCat] = CollInfo();

	// Get plot data axis, bi-directional map
	// TODO: Make the printout find the next axis given all the 
	//       coords in a dataset
	// string[int] mOrder;

	string sQuery;
	QueryParams p;
	if(mColls.length == 1){
		// Get just this one collection's properties
		p.query("select collection, dbschema, pval 
from tset_t left join tset_prop_t using(collection) 
where pname = 'title' and collection = $1", sOnlyCat);

		immutable Answer mTbl = pConn.execParams(p);
		if(mTbl.length == 0){
			errorf("Level 2 data collection '%s' does not exist", sOnlyCat);
			return 3;
		}

		mColls[sOnlyCat].sSchema = _s(mTbl[0]["dbschema"]);

		// The WHERE clause already filters to pname='title', so a surviving
		// row's pval IS the title.  Guard on pval (the left join can yield a
		// NULL pval if the collection has no title property at all).
		if(! mTbl[0]["pval"].isNull)
			mColls[sOnlyCat].sTitle = _s(mTbl[0]["pval"]);
	}
	else{
		// Get a list of collections if none provided
		p.query("select collection, pval 
  from tset_t left join tset_prop_t using(collection) 
  where pname = 'title' order by collection;");

		foreach(row; pConn.execParams(p).rangify()){
			mColls[ row["collection"].as!string ] = CollInfo(row["pval"].as!string);
		}
		if(mColls.length == 0){
			errorf("No level 2 data collections defined!");
			return 3;
		}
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

	// Make the dataset level info
	foreach(sColl, ref CollInfo coll; mColls){
		
		// The basic dataset info
		p.query("select dataset,pname,pval 
  from tset_ds_t left join tset_ds_prop_t using(collection,dataset)
  where collection = $1 order by dataset, pname;", sColl);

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
			case "source": coll.mDs[sDs].sSource = sPropVal; break;
			default: break;
			}
		}

		// Now link in the tables
		p.query("select dataset,instance,datable 
  from tset_ds_t left join tset_ds_inst_t using (collection,dataset)
  where collection = $1 order by dataset, instance;", sColl);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			string sInst = _s(row["instance"]);
			string sTable  = _s(row["datable"]);

			coll.mDs[sDs].mTables[sInst] = sTable;
		}
	}

	// Make the dimension level
	foreach(sColl, ref CollInfo coll; mColls){

		p.query("select dataset,param,pdim,axis,pname,pval 
from tset_ds_dim_t left join tset_ds_dim_prop_t using (collection,dataset,param)
where collection = $1 order by dataset, param, pname;", sColl);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			string sDim = _s(row["param"]);
			if(!(sDim in coll.mDs[sDs].mDims))
				coll.mDs[sDs].mDims[sDim] = DimInfo(_s(row["pdim"]) );

			DimInfo* pDim = &(coll.mDs[sDs].mDims[sDim]);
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
from tset_ds_var_t where collection = $1 and datasrc = 'col' 
order by dataset,param,use;", sColl);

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
