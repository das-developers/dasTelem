#!/usr/bin/env dub
/+ dub.sdl:

	name "tis_l1db_das"
	dependency "vibe-d" version="*"
	dependency "l0tracers" version="*" path="../../l0tracers"
	dependency "das2" version="*" path="../../deps/das2D"
	dependency "dpq2" version="*" path="../../deps/dpq2"
	dependency "l1tracers" version="*" path=".."

	configuration "das3" {
		targetName "tis_l1db_das"
		targetType "executable"
		versions   "das3"
	}

	configuration "das2" {
		targetName "tis_l1db_das2"
		targetType "executable"
		versions   "das2"
	}

	subConfiguration "dpq2" "static"
	subConfiguration "das2" "spice"
+/

// A single threaded das2 reader for L0 packets from the tracers telemetry database

import core.stdc.stdlib: exit;

import std.algorithm: copy, canFind, map;
import std.conv:      ConvException, to;
import std.exception: enforce;
import std.format:    format;
import std.range:     tee;
import std.stdio:     stdout, stderr;
import std.string:    join, replace, toLower, toUpper, split, startsWith, strip;
import std.typecons:  Tuple, tuple;

import das2.log:      loglevel, infof;
import das2.producer: Property, StreamFmt, StreamExc, getRdrOpts, flushBinWriter, 
                      writeStreamHeader, writeException;
import das2.time:     DasTime;
import das2.units:    UNIT_TT2000;

import tracers.l0.packet:  instByName, TrInst;
import tracers.l0.telemdb: Answer, apidsByInst, setsByInst, Connection,
                           QueryParams, l0DbReader, rangify, as;
import tracers.l1:         trL0ToDas, aceL0ToDas, aciL0ToDas, efiL0ToDas, 
                           magL0ToDas, mscL0ToDas, magicL0ToDas;

/* Static ***************************************************************** */

version(das2){
	immutable(StreamFmt) DASVER = StreamFmt.v22;

	const string PROG = "tis_l0db_das2";
	const string STREAM_VER = "v2.2";

	// List the APIDs that are going to need a renderer property for Autoplot 
	// compatability.  
	immutable(ushort[]) g_aNeedsRenderer = [0x267];
	
	bool _isRank2ScalarWaveform(ushort[] pApids){
		foreach(apid; g_aNeedsRenderer){
			if(pApids.canFind(apid)) return true;
		}
		return false;
	}
}
version(das3){
	immutable(StreamFmt) DASVER = StreamFmt.v30;

	const string PROG = "tis_l0db_das";
	const string STREAM_VER = "v3.0";
}

enum string DEF_CONN = "postgresql://soc_reader@localhost/tracers_tlm";

/* ************************************************************************ */

int main(string[] argv){

	string sLevel = "info";
	string sSets;
	string sApids;
	string sParams;
	string sDbConn = DEF_CONN;
	string streamStd = "3.0";
	bool bRealTime = false;
	bool bAllPkts = false;
	bool bListInfo = false;
	bool bQuicklook = false;

	if(! getRdrOpts!DASVER(argv,
		PROG, // name
		"Read CCSDS packets from postgresql and write a das "~STREAM_VER~" stream", // summary
		PROG ~ " [options] INST MODEL BEGIN END", // USAGE
		// description
		PROG ~ " opens a connection to the database and reads Level 0 packets for
		a given INSTrument and MODEL over the time range BEGIN to END.  Packets 
		are converted to Level 1 data and passed to standard output as a das 
		stream.\v
		\v
		The first manditory parameter the INSTrument which is one of:\v
		'cdpu', 'ace', 'aci', 'efi', 'mag', 'msc', or 'magic', \v
		\v
		The second parameter is the MODEL which varies by instrument.  To get a 
		list of all models for a particular instrument use the -L option below.\v
		\v 
		The last two parameters are the BEGIN time and END time for the data 
		query.\v
		\v
		Filtering: By default data for all CCSDS AppIDs from a particular
		instrument model over a given time range are output.  To filter the
		output, provide a list of stream types using -s or a list of AppIDs
		using -a, or both.  In addition some stream types have multiple channels,
		this is commonly the case with Housekeeeping data streams.  To output
		only a subset of channels us the -f option.
		",

		// footer
		"SEE ALSO\v
		tis_l0db_ccsds - Stream CCSDS packets from the database\v
		AUTHOR\v
		Chris Piker <chris-piker@uiowa.edu>", 

		// getopt args
		"list|L",
		"Don't actually output any data, just print instrument models, stream
		types, AppIDs and Channels from the telemetery database for the given
		instrument to stderr.",  &bListInfo,

		"level|l",
		"The console logging level, one of debug, info, warning, error.  Defaults
		to info.", &sLevel,

		"database|b",
		"A postgres connection string.  Defaults to \""~DEF_CONN~"\" if not
		specified.", &sDbConn,

		"datasets|S",
		"A comma separated list of datasets to output, for example 'MDC_Survey'
		will provide a back orbit vector magnetometer data created from all
		AppIDs that provide MAG survey science data.  By default, a time slice
		of all datasets from a single instrument model are output as a
		heterogeneous stream. To list an instrument's datasets use the -L option.",
		&sSets,

		"apids|a",
		"A comma separated list of *hexidecimal* CCSDS Application Identifiers 
		(AppIDs) to output.  AppIDS may be prefixed with 'x' or '0x' if desired,
		but all values will be interpreted as hexidecimal numbers even without
		a prefix. By default all AppIDs are output in a heterogeneous stream.
		To print a list of AppIDs by instrument use the -L option.", &sApids,

		"params|P",
		"Select the parameters (variables) that should be output. The parameters
		available in each dataset varies greatly.  To get a list of parameters in
		each dataset use -L.", &sParams,

		"keep|k",
		"Since the same exact data can come from multiple AppIDs, non-monotonically
		increasing data are normally dropped.  Use this option to pass all packets
		to the output.  Note this will *almost certianly* result in time revisions!",
		&bAllPkts,

		"wait|w",
		"Instead of closing the output after a single query, continue to wait
		for new data within the given range.", &bRealTime,

		"quicklook|q",
		"Output Quicklook data instead of Level 1 by prefroming simple conversions
		to physical units.  Quicklook data are similar to Level 2 data but are 
		a dead-end processing chain and will not be converted to higher level
		products.", &bQuicklook
		

	)) return 13;

	loglevel(sLevel);

	// The -L opiton takes us down a whole different path, we're not even a das
	// reader at that point
	if(bListInfo){
		if(argv.length < 2){
			stderr.writeln("Instrument name not specified, use -h for more help.");
			return 4;
		}
		return _listInstrumentInfo(argv[1], sDbConn);
	}

	if(argv.length < 4){
		writeStreamHeader!DASVER();
		return writeException!DASVER(StreamExc.Query,
			format!"Usage: %s [options] INST MODEL BEGIN END.  Use -h for more help."(PROG)
		);
	}

	string sInst  = argv[1].toLower();
	string sModel = argv[2].toLower();
	string sBeg   = argv[3];
	string sEnd   = argv[4];

	// Convert the special times, now and forever
	if(sBeg == "now")
		sBeg = DasTime("now").isoc(3);

	if(sEnd == "forever"){
		DasTime dtTmp = DasTime("now");
		dtTmp.year = dtTmp.year + 1;
		sEnd = dtTmp.isoc(0);
	}

	// Covert the human readable options to query values
	//aApids;
	char[3]  aModel;
	ubyte    iModel;
	long     ttBeg, ttEnd;
	string[] pSets;
	ushort[] pApids;
	string[] pVars = sParams.split(",");

	infof("Connecting to %s", sDbConn);
	Connection conn = new Connection(sDbConn);
	scope(exit) destroy(conn);
	
	try{
		TrInst inst = instByName(sInst);
		if(inst == TrInst.INVALID)
			throw new Exception(format!"Invalid instrument name %s"(sInst));

		// Get the output datasets for a given instrument, optionally filtered
		// by the user's preference
		pSets = _getDatasets(conn, sInst, sSets);

		// Get the list of AppIDs for the expected stream types, or just read
		// a specific list.
		if(sApids.length == 0){
			pApids = apidsByInst(conn, sInst, pSets);
			if(pApids.length == 0)
				throw new Exception(format!(
					"No APIDS in for dataset(s) %s for instrument %s"
				)(sSets, sInst));
		}
		else{
			pApids = _parseApids(sApids);
			if(pApids.length == 0)
				throw new Exception(format!"Could not parse AppIDs in argument %s"(sApids));
		}

		auto model = checkModel(conn, sInst, sModel);
		aModel = model[0];
		iModel = model[1];

		ttBeg = cast(long) UNIT_TT2000.convert(DasTime(sBeg));
		ttEnd = cast(long) UNIT_TT2000.convert(DasTime(sEnd));
	}
	catch(Exception ex){
		writeStreamHeader!DASVER();
		return writeException!DASVER(StreamExc.Query, ex.toString());
	}

	string sTitle;
	try{
		//sCal  = raw ? "Level 0" : "Level 1";
		string sSuffix;
		if(pSets.length)
			sSuffix = " - " ~ pSets.join(", ").replace('_', ' ');
		
		if(pApids.length){
			if(sSuffix.length) sSuffix ~= " - ";
			sSuffix ~= "APID " ~ pApids.map!(n => format!"x%X"(n)).join(", ");
		}
		string sDataLevel = "Level 1";
		if(bQuicklook) sDataLevel = "QuickLook";
		sTitle = format!"%s %s - %s - %s"(
			sInst.toUpper(), sModel.toUpper(), sDataLevel, sSuffix
		);
	}
	catch(ConvException ex){
		writeStreamHeader!DASVER;
		return writeException!DASVER(StreamExc.Query, ex.toString());
	}

	// Write a stream header with the given property set
	Property[] pProps;
	pProps ~= Property("title", sTitle);

version(das2){
	// Hack in waveform table setting for Autoplot compatibility
	if(_isRank2ScalarWaveform(pApids))
		pProps ~= Property("renderer","waveform");
}
	writeStreamHeader!DASVER(pProps);

	size_t uPktsIn = 0;

	// Any troubles that appear at this point should be sever errors
	try{
		switch(sInst){

		// Let's try the generic reader for the CDPU
		case "cdpu":
			l0DbReader(conn, aModel, pApids, ttBeg, ttEnd, bRealTime, !bAllPkts)
				.tee!(_ => uPktsIn++)
				.instL0ToDas!DASVER(conn, "cdpu", pSets, pVars, bQuicklook, iModel)
				.flushBinWriter();
			break;
		case "ace":
			l0DbReader(conn, aModel, pApids, ttBeg, ttEnd, bRealTime, !bAllPkts)
				.tee!(_ => uPktsIn++)
				.aceL0ToDas!DASVER(pSets, pVars, bQuicklook, iModel)
				.flushBinWriter();
			break;
		case "aci":
			l0DbReader(conn, aModel, pApids, ttBeg, ttEnd, bRealTime, !bAllPkts)
				.tee!(_ => uPktsIn++)
				.aciL0ToDas!DASVER(pSets, pVars, bQuicklook, iModel)
				.flushBinWriter();
			break;
		case "efi":
			l0DbReader(conn, aModel, pApids, ttBeg, ttEnd, bRealTime, !bAllPkts)
				.tee!(_ => uPktsIn++)
				.efiL0ToDas!DASVER(pSets, pVars, bQuicklook, iModel)
				.flushBinWriter();
			break;
		case "mag":
			l0DbReader(conn, aModel, pApids, ttBeg, ttEnd, bRealTime, !bAllPkts)
				.tee!(_ => uPktsIn++).magL0ToDas!DASVER(pSets, pVars, bQuicklook)
				.flushBinWriter();
			break;
		case "msc":
			l0DbReader(conn, aModel, pApids, ttBeg, ttEnd, bRealTime, !bAllPkts)
				.tee!(_ => uPktsIn++).mscL0ToDas!DASVER(pSets, pVars, bQuicklook)
				.flushBinWriter();
			break;
		case "magic":
			l0DbReader(conn, aModel, pApids, ttBeg, ttEnd, bRealTime, !bAllPkts)
				.tee!(_ => uPktsIn++).magicL0ToDas!DASVER(pSets, pVars, bQuicklook)
				.flushBinWriter();
			break;
		default:
			writeException!DASVER(
				StreamExc.Query, format!"Unknown instrument type %s"(sInst)
			);
			break;
		}
	}
	catch(Exception ex){
		return writeException!DASVER(StreamExc.Server, ex.toString());
	}

	// In the "wait for more" mode, we first read all data that matches the 
	// query recording the high-water mark for time.  Afterwards, if we get
	// a notification that here are new data, read as many as we can.  Again
	// recording the high-water mark.

	if(uPktsIn == 0)
		writeException!DASVER(StreamExc.NoData, format!"No data in range %s to %s"(sBeg, sEnd));
	else
		infof("%u packets processed for range %s to %s", uPktsIn, sBeg, sEnd);

	return 0;
}

/* ***************************************************************************
 * Given a list of strings, produce a list of numeric APIDs
 */
ushort[] _parseApids(string sApid)
{
	ushort[] a;
	foreach(s; sApid.split(",").map!(s => s.strip())){
		switch(s.startsWith("x","X","0x","0X")){
		case 1: s = s[1..$]; break;
		case 2: s = s[1..$]; break;
		case 3: s = s[2..$]; break;
		case 4: s = s[2..$]; break;
		default: break;
		}
		a ~= to!ushort(s, 16); // Convert as hex
	}
	return a;
}

/* *************************************************************************** 
 * Check a string to see if it's a valid model for a given instrument.  
 * If so returns the proper case token for the model, otherwise throws.
 */
Tuple!(char[3], ubyte) checkModel(ref Connection pConn, string sInst, string sModel)
{

	string _inst  = sInst.toUpper();
	string _model = sModel.toLower();

	QueryParams p;
	p.sqlCommand = "select mtoken,mid from model_t where instrument = $1 and mtoken = $2";
	p.argsVariadic(_inst, _model);
	immutable Answer mTbl = pConn.execParams(p);
	if(mTbl.length == 0){
		throw new Exception(format!"%s is not a recognized %s model."(_model, _inst));
	}
	char[3] aRet = _model[0..3];
	ubyte nRet = (mTbl[0][1].as!ushort).to!ubyte;
	return tuple!(char[3], ubyte)(aRet, nRet);
}

/* *************************************************************************** 
 * Check the given categories with the database, also if the cats string is
 * empty, just return everything (lower cased)
 */
string[] _getDatasets(ref Connection conn, string sInst, string sSets = [])
{
	string[] pAllStreams = setsByInst(conn, sInst);

	if(pAllStreams.length == 0)
		throw new Exception(format!("Instrument '%s' is unknown.")(sInst));

	if(sSets.length == 0)
		return pAllStreams;
	
	string[] pSelStreams = sSets.split(",");

	foreach(sStream; pSelStreams){
		if(! pAllStreams.canFind(sStream)){
			throw new Exception(format!(
				"'%s' is not a valid data category for %s, expected one or "~
				"more of %s")(sStream, sInst.toUpper(), pAllStreams.join(","))
			);
		}
	}

	return pSelStreams;
}

/* *************************************************************************** 
 * Get models, stream types, apids, etc. for an instrument from the DB
 */

int _listInstrumentInfo(string sInst, string sDbConn)
{
	infof("Connecting to %s", sDbConn);
	Connection conn = new Connection(sDbConn);
	scope(exit) destroy(conn);

	QueryParams p;
	string[] pModels;
	int nRet = 0;

	p.sqlCommand = "select mtoken from model_t where instrument = $1";
	p.argsVariadic(sInst.toUpper());
	
	foreach(row; conn.execParams(p).rangify()){
		pModels ~= row[0].as!string;
	}
	if(pModels.length){
		stderr.write(format!"\n%s Models:   %s"(sInst.toUpper(), pModels.join(", ")));
	}
	else{
		stderr.write(format!"ERROR: %s has no listed hardware models."(sInst.toUpper()));
		nRet = 6;
	}

	p.sqlCommand = "select "~
	"distinct dataset, dataset_t.label, 'x'||to_hex(apid::int) as apid "~
	"from "~
	"apid_t join ( "~
	  "chan_t join dataset_t using (dataset) "~
	") using(apid) where apid_t.instrument = $1 order by dataset;";

	int i = 0;
	string sLastDs = "";
	foreach(row; conn.execParams(p).rangify()){
		string sDs = row[0].as!string;
		string sApid = row[2].as!string;
		if(i == 0){
			stderr.write(format!"\n%s Datasets:"(sInst.toUpper()));
		}
		else{
			if(sDs != sLastDs)
				stderr.write(format!"\n   %s  \"%s\"  source: %s"(
					sDs, row[1].as!string, sApid
				));
			else
				stderr.write(format!", %s"(sApid));
		}
		sLastDs = sDs;
		++i;
	}
	if(i == 0){
		stderr.write(format!"\nERROR: %s has no listed AppIDs."(sInst));
		nRet = 7;
	}
	stderr.write("\n");

	return nRet;
}
