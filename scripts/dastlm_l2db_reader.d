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

import das2.producer: getRdrOpts;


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

int main(string[] pArgv){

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

	if(! getRdrOpts!DASVER(pArgv,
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
	if(pArgv.length > 1)
		sCat = pArgv[1];
	if(pArgv.length > 2)
		pDs = pArgv[2].split(",").map!(s => s.strip()).array;
	if(pArgv.length > 3)
		dtBeg = DasTime(pArg[3]);
	if(pArgv.length > 4)
		dtEnd = Dastime(pArgv[4]);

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
	string sName;
	string sTitle;
	string sSummary;
	Item[] pSub;     // Sub items
}

int listInfo(ref Connection, string sCat, string[] pDs)
{
	string pCats = (sCat.length > 0) ? [sCat] : [];
	Item[] pCats;

		

	if(pCats.length == 0){
		// Get just this one category's properties
		sQuery = 

	}
	if(pCats.length == 0){
		// Get a list of categories if none provided
		string sQuery = "

		"


	}

}





