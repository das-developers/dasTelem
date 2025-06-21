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
import std.string:    format, join, split, strip;
import std.stdio:     writeln;

import das2.log:      loglevel, debugf, infof, errorf;
import das2.producer: getRdrOpts, StreamFmt;
import das2.time:     DasTime;

import dastelem.dbase: as, rangify, Answer, Connection, QueryParams, Value;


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
	float rPad = 1.0;

	string DBCONN = "postgresql://tlm_ro@localhost/dastelem";
	string sDbConn = DBCONN;
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getRdrOpts!DASVER(pArgs,
		PROG, // name
		"Read calibrated table data from PostgreSQL and write a das "~STREAM_VER~
		" stream", // summary
		PROG ~ " [options] CAT DS1[,DS2,DS3 ...] BEGIN END", // USAGE
		// description
		PROG ~ " opens a connection to the database and reads Level 2 table
		data for a given GROUP and over the time range BEGIN to END.  General
		table data is selected using metadata in cat_* tables into a das stream.\v
		\v
		PARAMETERS\v
		The first manditory parameter is the CATegory which can be found using
		the listing (-L) option.\v
		\v
		The second is a comma separated list of DataSets to output. The list
		should not contain spaces.\v
		\v
		The third and fourth are the BEGIN time and the END time for the data
		query.  ISO-8601 style strings are prefered, but other time formats may
		work depending on the capabilities of the linked das2C library.\v
		\v
		Filtering:  By default all tables in a category with matching coordinates
		are queried at once. To select data from a single table use `-D`.  Also
		all parameters for all tables are output. To restrict data parameter
		output use `-P`.",

		// Footer
		"ENVIRONMENT\v
		The environment variable DASTELEM is present it provides the default
		database connection string.  If DASTELEM in not in your environment,
		the compiled in default
		is \""~DBCONN~"\".\v
		\v
		SEE ALSO\v
		dastlm_l1db_reader - Stream Level 1 and Quicklook data\v
		AUTHOR\v
		Chris Piker <chris-piker@uiowa.edu>",

		// getopt args
		"level|l",
		"The console logging level, one of debug, info, warning, error.  Defaults
		to info.", &sLevel,

		"database|d",
		"A postgres connection string.  Defaults to \""~sDbConn~"\" if not
		specified.", &sDbConn,

		"list|L",
		"Don't actually output any data, just print categories, datasets, and
		parameters from the telemetery database to stderr. BEGIN and END aren't
		used when listing datasets.  Note if CAT or DS are present then the output
		parameter list will be restricted to just the associated categories and
		datasets.",  &bListInfo,

		"params|P",
		"Select the parameters (variables) that should be output. The parameter
		set available in each dataset varies greatly.  To get a list of parameters
		in each dataset use -L.", &sParams,

		"pad|p",
		"The amount of time to add to each requested time range so that long packet
		tails show up on plots.  Defaults to " ~ format!"%.2f"(rPad) ~ "seconds.",
		&rPad
	)) return 13;


	loglevel(sLevel);

	// Get the positional arguments available
	string sCat;
	string[] pDs;
	DasTime dtBeg = DasTime(1900,1,1);
	DasTime dtEnd = DasTime(1900,1,1);;
	if(pArgs.length > 1)
		sCat = pArgs[1];
	if(pArgs.length > 2)
		pDs = pArgs[2].split(",").map!(s => s.strip()).array;
	if(pArgs.length > 3)
		dtBeg = DasTime(pArgs[3]);
	if(pArgs.length > 4)
		dtEnd = DasTime(pArgs[4]);

	infof("Connecting to %s", sDbConn);
	Connection conn = new Connection(sDbConn);
	scope(exit) destroy(conn);
	
	// The -L opiton takes us down a whole different path, we're not even a das
	// reader at that point
	if(bListInfo)
		return listInfo(conn, sCat, pDs);
	
	// Now for other setup but do listings first.
	errorf("Not yet implemented, use -L to test existing code");

	return 2;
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

/* Make query code with debugging shorter */
ref QueryParams query(Targs ...)(ref QueryParams p, string sQuery, Targs t_args){
	string[] pArgs;
	pArgs.length = t_args.length;

	static foreach(i, T; Targs){
		pArgs[i] = format!"%s"(t_args[i]);
	}

	debugf("%s [%s]", sQuery,  pArgs.join(","));
	p.sqlCommand = sQuery;

	static if(t_args.length > 0){
		p.argsVariadic(t_args);
	}
	return p;
}


/* ************************************************************************ */

string _s(in Value v){ return v.as!(string); }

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
			writeln(format!"%s%s: from %s, as %s, in %s, with shape %s"(
				sIndent,sUse,sFrom,sUnits,sFrame,sShape
			));
		}
		else{
			writeln(format!"%s%s: from %s, as %s, with shape %s"(sIndent,sUse,sFrom,sUnits,sShape));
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
			writeln(format!"%sCoord %s: %s [%s]- %s"(sIndent, sAxis, sName, sPhysDim, sTitle));
		else
			writeln(format!"%sData:     %s [%s]- %s"(sIndent, sName, sPhysDim, sTitle));

		foreach(sUse, ref VarInfo var; mVars)
			var.print(sUse, sIndent ~ "   ");
	}
}

struct DsInfo{
	string sTitle;
	string sSummary;
	string sSource;
	string sTable;
	DimInfo[string] mDims;

	void print(string sName, string sIndent){
		writeln(format!"%s%s - %s"(sIndent, sName, sTitle));
		writeln(format!"%sTable: %s"(sIndent, sTable));
		if(sSource.length > 1)
			writeln(format!"%s%s"(sIndent, sSummary));
		if(sSource.length > 1)
			writeln(format!"%sSource: %s"(sIndent, sSource));

		foreach(sDim, ref DimInfo dim; mDims)
			dim.print(sDim, sIndent ~ "   ");
	}
}

struct CatInfo{
	string sTitle;
	string sSummary;
	DsInfo[string] mDs;
	this(string t){sTitle = t; }

	void print(string sName){

		writeln(format!"%s - %s"(sName, sTitle));
		if(sSummary.length > 0) writeln(format!"    %s"(sSummary));

		foreach(sDs, ref DsInfo ds; mDs)
			ds.print(sDs, "   ");
	}
}

int listInfo(ref Connection pConn, string sOnlyCat, string[] pDs)
{
	CatInfo[string] mCats;
	if(sOnlyCat.length > 0) mCats[sOnlyCat] = CatInfo();

	string sQuery;
	QueryParams p;
	if(mCats.length == 1){
		// Get just this one category's properties
		p.query("select category, pval from cat_t left join cat_prop_t using(category) 
where pname = 'title' and category = $1", sOnlyCat);

		immutable Answer mTbl = pConn.execParams(p);
		if(mTbl.length == 0){
			errorf("Level 2 data category '%s' does not exist", sOnlyCat);
			return 3;
		}
		if(! mTbl[0]["pname"].isNull)
			mCats[sOnlyCat].sTitle = _s(mTbl[0]["pval"]);
	}
	else{
		// Get a list of categories if none provided
		p.query("select category, pval 
  from cat_t left join cat_prop_t using(category) 
  where pname = 'title' order by category;");

		foreach(row; pConn.execParams(p).rangify()){
			mCats[ row["category"].as!string ] = CatInfo(row["pval"].as!string);
		}
		if(mCats.length == 0){
			errorf("No level 2 data categories defined!");
			return 3;
		}
	}

	// Make the dataset level info
	foreach(sCat, ref CatInfo cat; mCats){
		
		p.query("select dataset,datatbl,pname,pval 
  from cat_ds_t left join cat_ds_prop_t using(category,dataset)
  where category = $1 order by dataset, pname;", sCat);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			if(!(sDs in cat.mDs)){
				cat.mDs[sDs] = DsInfo(_s(row["datatbl"]));
			}

			string sPropVal  = _s(row["pval"]);
			switch(_s(row["pname"])){
			case "title":  cat.mDs[sDs].sTitle = sPropVal; break;
			case "source": cat.mDs[sDs].sSummary = sPropVal; break;
			default: break;
			}
		}
	}

	// Make the dimension level
	foreach(sCat, ref CatInfo cat; mCats){

		p.query("select dataset,param,pdim,axis,pname,pval 
from cat_ds_dim_t left join cat_ds_dim_prop_t using (category,dataset,param)
where category = $1 order by dataset, param, pname;", sCat);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			string sDim = _s(row["param"]);
			if(!(sDim in cat.mDs[sDs].mDims))
				cat.mDs[sDs].mDims[sDim] = DimInfo(_s(row["pdim"]) );

			DimInfo* pDim = &(cat.mDs[sDs].mDims[sDim]);
			if(_s(row["pname"]) == "title")
				pDim.sTitle = _s(row["pval"]);
			if(!row["axis"].isNull()) pDim.sAxis = _s(row["axis"]);
		}
	}

	// Fill in variable info
	// NOTE: We mhave postgresql casting the varchar(N)[] array as general text
	//       so that we can put data in string[] instead of char[32][].
	foreach(sCat, ref CatInfo cat; mCats){
		p.query("select
dataset,param,use,comps,cnames::text[],vardata as col, units, shape, frame, compsys, dirs 
from cat_ds_var_t where category = $1 and datasrc = 'col' 
order by dataset,param,use;", sCat);

		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			string sDim = _s(row["param"]);
			string sUse = _s(row["use"]);

			if(!(sUse in cat.mDs[sDs].mDims[sDim].mVars))
				cat.mDs[sDs].mDims[sDim].mVars[sUse] = VarInfo();
			VarInfo* pInfo = &(cat.mDs[sDs].mDims[sDim].mVars[sUse]);

			pInfo.pCol   = row["col"].as!(string[]);
			pInfo.pShape = row["shape"].as!(int[]);
			pInfo.nComps = row["comps"].isNull() ? 1 : row["comps"].as!short;
			if(!row["dirs"].isNull()){
				pInfo.pComps = row["cnames"].as!(string[]);
				pInfo.sFrame = _s(row["frame"]);
				pInfo.sCompSys = _s(row["compsys"]);
				pInfo.sUnits = _s(row["units"]);
			}
		}
	}

	// Now write out the merged info
	foreach(sCat, ref CatInfo cat; mCats)
		cat.print(sCat);

	return 0;
}





