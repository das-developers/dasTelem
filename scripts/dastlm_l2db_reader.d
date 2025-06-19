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

import std.algorithm: map;
import std.array:     array;
import std.process:   environment;
import std.string:    format, split, strip;
import std.stdio:     writeln;

import das2.log:      loglevel, debugf, infof, errorf;
import das2.producer: getRdrOpts, StreamFmt;
import das2.time:     DasTime;

import dastelem.dbase: as, rangify, Answer, Connection, QueryParams;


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

struct Item{
	string sTitle;
	string sSummary;
	Item[string] mSub;     // Sub items
	this(string t, string s = []){
		sTitle = t; sSummary = s;
	}
}

int listInfo(ref Connection pConn, string sOnlyCat, string[] pDs)
{
	Item[string] mCats;
	if(sOnlyCat.length > 0) mCats[sOnlyCat] = Item();

	string sQuery;
	QueryParams p;
	if(mCats.length == 1){
		// Get just this one category's properties
				sQuery = "select category, pval from 
cat_t left join cat_prop_t using(category) 
where pname = 'title' and category = $1";
		debugf("Query: %s [%s]", sQuery, sOnlyCat);
		p.sqlCommand = sQuery;
		p.argsVariadic(sOnlyCat);
		immutable Answer mTbl = pConn.execParams(p);
		if(mTbl.length == 0){
			errorf("Level 2 data category '%s' does not exist", sOnlyCat);
			return 3;
		}
		if(! mTbl[0]["pname"].isNull)
			mCats[sOnlyCat].sTitle = mTbl[0]["pval"].as!string;
	}
	else{
		// Get a list of categories if none provided
		sQuery = "select category, pval 
from cat_t left join cat_prop_t using(category) 
where pname = 'title' order by category;";
		debugf("Query: %s", sQuery);
		p.sqlCommand = sQuery;
		foreach(row; pConn.execParams(p).rangify()){
			mCats[ row["category"].as!string ] = Item(row["pval"].as!string) ;
		}
		if(mCats.length == 0){
			errorf("No level 2 data categories defined!");
			return 3;
		}
	}

	// Get category properties
	foreach(sCat, ref Item cat; mCats){
		writeln(format!"%s - %s\n"(sCat, cat.sTitle));

		// Get all the datasets

	}

	return 0;
}





