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

int main(string[] argv){

	string sLevel = "info";

	bool bRealTime = false;
	bool bWait     = false;
	bool bListInfo = false;
	float rPad = 1.0;

	string DBCONN = "postgresql://tlm_ro@localhost/dastelem";
	string sDbConn = DBCONN;
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getRdrOpts!DASVER(argv,
		PROG, // name
		"Read calibrated table data from PostgreSQL and write a das "~STREAM_VER~
		" stream", // summary
		// description
		PROG ~ " opens a connection to the database and reads Level 2 table
		data for a given CATegory and over the time range BEGIN to END.  General
		Table data is converted using metadata in cat_* tables into a das stream.\v
		\v
		The first manditory parameter is the category which can be found using
		the listing (-L) option.\v
		\v
		The second and third are the BEGIN time and the END time for the data
		query.  ISO-8601 style strings are prefered, but other time formats may
		work depending on the capabilities of the linked das2C library.\v
		\v
		Filtering:  By default all tables in a category are queried at once 

