#!/usr/bin/env dub
/+ dub.sdl:
	name "dastlm_l0db_reader"
	dependency "das2" version="*" path="../../das2D"
   dependency "dpq2" version="*" path="../../dpq2"
   dependency "dastelem" version="*" path="../"
   subConfiguration "das2" "spice"
   subConfiguration "dpq2" "static"
   dflags `-defaultlib=libphobos2.so`   
+/

import core.stdc.stdlib: exit;

import std.algorithm: canFind, copy, map;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.json:      JSONValue;
import std.process:   environment;
import std.range:     tee;
import std.stdio:     stdout, writeln;
import std.string:    join, split, startsWith, strip, toLower, toUpper,
                      toStringz, fromStringz;

import das2.log:      loglevel, infof, errorf;
import das2c.log:     daslog;
import das2.time:     DasTime;
import das2.units:    UNIT_TT2000, UNIT_DIMENSIONLESS;
import das2.producer:  getCmdOpts, Property, propType, PropType, StreamFmt;

import dastelem.packet;
import dastelem.dbase;
import dastelem.decomp: Plugin, plugDecomp, loadPlugins, LogFunc, PropFunc, DecompFunc;
import dastelem.config: decompConfig;

private alias JsonValue = JSONValue;  // Just a style thing

/* Thread local storage for property writes from plugins ****************** */

Property[] g_pProps;

extern(C) int prop_write(const char* name, const char* type, const char* value)
{
	string sName = cast(string) name.fromStringz();
	PropType ptype = propType(cast(string) type.fromStringz());
	string sValue = cast(string) value.fromStringz();
	g_pProps ~= [ Property(sName, ptype, sValue, UNIT_DIMENSIONLESS) ];

	return cast(int)(g_pProps.length);
}

extern(C) int log_write(int nLevel, const char* srcfile, int line, const char* msg)
{
	int nCurLevel = loglevel();
	if(nLevel > nCurLevel)
		daslog(nLevel, srcfile, line, msg);	
	
	return nCurLevel;
}

/* ************************************************************************ */

int main(string[] pArgs){
	const string name = "dastlm_l0db_reader";
	string sLevel = "info";
	string sStreams;
	string sL0Ids;
	bool bRealTime = false;
	bool bListModels = false;
	bool bDcmp = false;
	bool bPrnConf = false;

	string sDbConn = "postgresql://tlm_ro@localhost/dastelem";
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];
	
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
		"config",
		"A debug option.  Don't actually output any data, just print the decompression
		configuration that would have been used for packet translation.",
		&bPrnConf,

		"level|l",
		"The console logging level, one of debug, info, warning, error.  Defaults
		to info.", &sLevel,
		
		"database|d",
		"A postgres connection string.  Defaults to \""~sDbConn~"\" if not
		specified.", &sDbConn,
		
		"ids|I",
		"A comma separated list of *hexidecimal* Level 0 Packet Identifiers 
		(APIDs in CCSDS) to output.  IDs may be prefixed with 'x' or '0x' if desired,
		but all values will be interpreted as hexidecimal numbers even without
		a prefix. By default all AppIDs are output in a heterogeneous stream.
		To print a list of AppIDs by instrument use the -L option.", &sL0Ids,

		"expand|E",
		"If a compressed packet is encountered and a decompression plugin
		is provided for it, attempt to decompress the packet.", &bDcmp,
		
		"wait|w",
		"Instead of closing the output after a single query, continue to wait
		for new data within the given range.", &bRealTime,

		"models|L",
		"A whole other path.  Instead of outputting data, connect to the database
		and get a list of current model abbreviations for a given INSTrument.",
		&bListModels

	)) return 13;

	loglevel(sLevel);

	if(pArgs.length < 2){
		errorf(format!(
			"Usage: %s INST MODEL BEGIN END [options].\n"~
			"       %s -L INST\v Use -h for more help."
		)(name, name));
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

		if(pArgs.length < 4){
			errorf(format!(
				"Usage: %s INST MODEL BEGIN END [opitons].  Use -h for more help."
			)(name));
			return 13;
		}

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
	ushort[] pL0Ids;
	size_t uPktsIn = 0;
	int nRet = 0;
	
	infof("Connecting to %s", sDbConn);
	JsonValue jvDcmpConf;
	try{
		Connection conn = new Connection(sDbConn);
		scope(exit) destroy(conn);
	
		// The -L option takes us down a whole different path, we're not even a das
		// reader at that point
		if(bListModels){
			if((nRet = listL0Ids(conn, sInst)) !=0) return nRet;
			return listModels(conn, sInst);
		}
	
		try{
			if(!isInstrument(conn, sInst))
				throw new Exception(format!"Invalid instrument name %s"(sInst));
	
			// Get the list of AppIDs for the expected stream types, or just read
			// a specific list.
			if(sL0Ids.length == 0){
				pL0Ids = lv0IdsByInst(conn, sInst);
				if(pL0Ids.length == 0)
					throw new Exception(format!(
						"No L0 Pkts in for stream type(s) %s for instrument %s"
					)(sStreams, sInst));
			}
			else{
				pL0Ids = _parsePktIds(sL0Ids);
				if(pL0Ids.length == 0)
					throw new Exception(format!"Could not parse AppIDs in argument %s"(sL0Ids));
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

			jvDcmpConf = decompConfig(conn, pL0Ids);
		}
		catch(Exception ex){
			errorf(ex.toString());
			return 13;
		}

		// Just print config and bail
		if(bPrnConf){
			if(jvDcmpConf.isNull)
				infof(format!"Decompression not needed for packet IDs: %s"(
					pL0Ids.map!(n => format!"x%03x"(n)).join(", ")
				));
			else
				stdout.write(jvDcmpConf.toPrettyString());
			
			return 0;
		}
	
		ubyte[] data;  // Need a place to store the lvalue during iteration
		
		enum ALL_PKTS = false;

		Plugin[] plugins; 
		if(bDcmp)
			plugins = loadPlugins(jvDcmpConf, &prop_write, &log_write);
		
		// Could print properties here if desired
		//foreach(ref prop; g_pProps){
		//	writeln(prop.toString!(StreamFmt.v30)());
		//}

		try{
			if(bDcmp){
				lv0DbReader(conn, aModel, pL0Ids, ttBeg, ttEnd, bRealTime, ALL_PKTS)
					.tee!(_ => uPktsIn++)
					.plugDecomp(plugins, &log_write)
					.map!(row => data = row.pkt.data[0 .. row.pkt.valid])
					.copy(stdout.lockingBinaryWriter());
			}
			else{
				lv0DbReader(conn, aModel, pL0Ids, ttBeg, ttEnd, bRealTime, ALL_PKTS)
					.tee!(_ => uPktsIn++)
					.map!(row => data = row.pkt.data[0 .. row.pkt.valid])
					.copy(stdout.lockingBinaryWriter());
			}
		}
		catch(Exception ex){
			errorf(ex.toString());
			return 7;
		}
	}
	catch(ConnectionException ex){
		errorf(format!(
			"Could not connect to the telemetry database because:\n       %s"
		)(ex.msg));
		infof("Try changing your connection settings and check the pg_hba.conf file.");
	} 

	infof("%d CCSDS packets output", uPktsIn);
	return 0;
}

/* ************************************************************************ */

ushort[] _parsePktIds(string sL0Id){
	ushort[] a;
	foreach(s; sL0Id.split(",").map!(s => s.strip())){
		switch(s.startsWith("x","X","0x","0X")){
		case 1: s = s[1..$]; break;
		case 2: s = s[1..$]; break;
		case 3: s = s[2..$]; break;
		case 4: s = s[2..$]; break;
		default: break;
		}
		a ~= to!ushort(s, 16); // convert as hex
	}
	return a;
}


