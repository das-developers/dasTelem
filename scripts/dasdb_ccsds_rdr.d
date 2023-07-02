#!/usr/bin/env dub
/+ dub.sdl:
	name "tis_l0db_ccsds"
	dependency "das2" version="*" path="../../deps/das2D"
   dependency "dpq2" version="*" path="../../deps/dpq2"
   dependency "vibe-d" version="*"
   dependency "l0tracers" version="*" path=".."
   subConfiguration "das2" "spice"
   subConfiguration "dpq2" "static"
+/

import core.stdc.stdlib: exit;

import std.algorithm: canFind, copy, map;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.range:     tee;
import std.stdio:     stdout;
import std.string:    join, split, startsWith, strip, toLower, toUpper;

import das2.log:      loglevel, infof, errorf;
import das2.time:     DasTime;
import das2.units:    UNIT_TT2000;
import das2.producer:  getCmdOpts;

import das2sql.ccsds;
import das2sql.dbutil;

/* ************************************************************************ */

enum string DEF_CONN = "postgresql://soc_reader@localhost/tracers_tlm";

int main(string[] pArgs){
	const string name = "tis_l0db_ccsds";
	string level = "info";
	string sLevel = "info";
	string sStreams;
	string sApids;
	string sDbConn = DEF_CONN;
	string streamStd = "3.0";
	bool bRealTime = false;
	bool bAllPkts = false;
	bool bListModels = false;
	
	if(! getCmdOpts(pArgs,
		name, // name
		"Read CCSDS packets from postgresql and write a stream to standard output",
		name ~ " [options] INST MODEL UTC_BEGIN UTC_END", // USAGE
		// description
		name ~ " opens a connection to the database and reads Level 0 packets for
		a given INSTrument and MODEL over the time range BEGIN to END.  Packets
		are transmitted to the output as a pure CCSDS stream, or if the -i option
		is specified each packet is embedded in an ITF frame which adds a 4-byte 
		SYNC pattern of [0xc8, 0x30, 0xfa, 0xfe] followed by a 2-byte CRC.\v
		\v
		The first manditory parameter is the INSTrument which is one of:\v
		\v
		.. cdpu ace aci efi mag msc magic\v 
		The second manditory parameter is the MODEL abbreviation.  Hardware model
		abbreviations are provided in the tracers database table 'model_t' in 
		column 'instance'.  Run which tis_l0db_meta to get a list of all 
		instrument models for the TRACERS mission, or use the -M argument for 
		this program to list models for a single instrument.\v
		\v
		The last two parameters are the UTC time strings for the BEGIN and END times of
		the packets. NOTE: Times are in UTC, not your local timezone.\v
		",
		
		"Author: Chris Piker <chris-piker@uiowa.edu>", // footer
		
		// getopt args
		"level|l",
		"The console logging level, one of debug, info, warning, error.  Defaults
		to info.", &sLevel,
		
		"database|d",
		"A postgres connection string.  Defaults to \""~DEF_CONN~"\" if not
		specified.", &sDbConn,
		
		"apids|a",
		"A comma separated list of *hexidecimal* CCSDS Application Identifiers 
		(AppIDs) to output.  AppIDS may be prefixed with 'x' or '0x' if desired,
		but all values will be interpreted as hexidecimal numbers even without
		a prefix. By default all AppIDs are output in a heterogeneous stream.
		To print a list of AppIDs by instrument use the -L option.", &sApids,
		
		"keep|k",
		"Since the same exact packet can come from multiple AppID tables, 
		non-monotonically increasing data are normally dropped.  Use this option
		to pass all packets to the output.  Note this will result in time revisions!",
		&bAllPkts,
		
		"wait|w",
		"Instead of closing the output after a single query, continue to wait
		for new data within the given range.", &bRealTime,

		"models|L",
		"A whole other path.  Instead of outputting data, connect to the database
		and get a list of current model abbreviations for a given INSTrument.",
		&bListModels

	)) return 13;

	loglevel(sLevel);

	if(pArgs.length < 4){
		errorf(format!(
			"Usage: %s INST MODEL BEGIN END [opitons].  Use -h for more help."
		)(name));
		return 13;
	}

	string sInst  = pArgs[1].toLower();
	string sModel;
	string sBeg; 
	string sEnd;

	if(bListModels){
		if(pArgs.length < 2){
			errorf(format!("Provide an instrument name in order to get a list of models."));
			return 13;
		}
	}
	else{
		sModel = pArgs[2].toLower();
		sBeg   = pArgs[3];
		sEnd   = pArgs[4];

		// Convert the special times, now and forever
		if(sBeg == "now")
			sBeg = DasTime("now").isoc(3);

		if(sEnd == "forever"){
			DasTime dtTmp = DasTime("now");
			dtTmp.year = dtTmp.year + 1;
			sEnd = dtTmp.isoc(0);
		}
	}

	// Covert the human readable options to query values
	char[3]  aModel;
	long     ttBeg, ttEnd;

	string[] pStreams;
	ushort[] pApids;
	
	infof("Connecting to %s", sDbConn);
	Connection conn = new Connection(sDbConn);
	scope(exit) destroy(conn);

	// The -L option takes us down a whole different path, we're not even a das
	// reader at that point
	if(bListModels){
		return listModels(conn, sInst);
	}

	try{
		TrInst inst = instByName(sInst);
		if(inst == TrInst.INVALID)
			throw new Exception(format!"Invalid instrument name %s"(sInst));

		// Get the list of AppIDs for the expected stream types, or just read
		// a specific list.
		if(sApids.length == 0){
			pApids = apidsByInst(conn, sInst);
			if(pApids.length == 0)
				throw new Exception(format!(
					"No APIDS in for stream type(s) %s for instrument %s"
				)(sStreams, sInst));
		}
		else{
			pApids = _parseApids(sApids);
			if(pApids.length == 0)
				throw new Exception(format!"Could not parse AppIDs in argument %s"(sApids));
		}

		if(sModel.length != 3){
			throw new Exception(format!(
				"Invalid model, %s.  Model abbreviations are always 3-letters "~
				"long. Use -M "
			)(sModel));
		}
		copy(sModel, aModel[0..$]);

		ttBeg = cast(long) UNIT_TT2000.convert(DasTime(sBeg));
		ttEnd = cast(long) UNIT_TT2000.convert(DasTime(sEnd));
	}
	catch(Exception ex){
		errorf(ex.msg);
		return 13;
	}

	size_t uPktsIn = 0;
	ubyte[] data;  // Need a place to store the lvalue during iteration

	try{
		l0DbReader(conn, aModel, pApids, ttBeg, ttEnd, bRealTime, !bAllPkts)
			.tee!(_ => uPktsIn++)
			.map!(row => data = row.pkt.data[0 .. row.pkt.valid])
			.copy(stdout.lockingBinaryWriter());
	}
	catch(Exception ex){
		errorf(ex.msg);
		return 7;
	} 

	infof("%d CCSDS packets output", uPktsIn);
	return 0;
}

/* ************************************************************************ */

ushort[] _parseApids(string sApid){
	ushort[] a;
	foreach(s; sApid.split(",").map!(s => s.strip())){
		switch(s.startsWith("x","X","0x","0X")){
		case 1: s = s[1..$]; break;
		case 2: s = s[1..$]; break;
		case 3: s = s[2..$]; break;
		case 4: s = s[2..$]; break;
		default: break;
		}
		a ~= to!ushort(s);
	}
	return a;
}
