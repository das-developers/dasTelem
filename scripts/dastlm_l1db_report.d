#!/usr/bin/env dub
/+ dub.sdl:
	name "dastlm_l1db_report"
	dependency "das2" version="*" path="../../das2D"
   dependency "dpq2" version="*" path="../../dpq2"
   dependency "dastelem" version="*" path="../"
   subConfiguration "das2" "spice"
   subConfiguration "dpq2" "static"
+/

import std.algorithm: canFind, map;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.process:   environment;
import std.stdio:     writeln;
import std.string:    join, split, startsWith, strip, toLower, toUpper;

import das2.log:      loglevel, debugf, infof, errorf;
import das2.producer: getCmdOpts;
import das2.time:     DasTime;
import das2.units:    UNIT_TT2000;

import dastelem.dbase: as, rangify, Answer, Connection, isInstrument, 
                       QueryParams, setsByInst;

/* ************************************************************************ */

int main(string[] pArgs){
	const string name = "dastlm_l1db_skel";
	string sLevel = "info";
	string sL0Ids;
	bool bQuicklook = false;

	string sDbConn = "postgresql://tlm_ro@localhost/dastelem";
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getCmdOpts(pArgs,
		name, // name
		"Read Level 1 DB tables and report on export data structures", 
		name ~ " [options] ASSEMBLY AFTER INSTRUMENT DATASET1 [DATASET2 ...]", // usage
		//description
		name ~ " opens a connection to the database and reads level 1 parsing
		rules and then writes data structures that would result from running
		packets through these rules to standard output.  The required arguments
		are:\v
		\v
		\fASSEMBLY   - The name of the instrument assembly\v
		\fAFTER      - A datetime before which the assembly exists\v
		\fINSTRUMENT - An instrument name\v
		\fDATASET1   - The first dataset to report on\v
		\fDATASET2   - The second, etc. (optional)",

		"Author: Chris Piker <chris-piker@uiowa.edu>", // footer

		// getopt args
		"level|l",
		"The console logging level, one of debug, info, warning, error.  Defaults
		to info.", &sLevel,
		
		"database|d",
		"A postgres connection string.  Defaults to \""~sDbConn~"\" if not
		specified.", &sDbConn,
		
		"ids|I",
		"Only read parsing rules associated with these packet IDs.  The value is
		a comma separated list of *hexidecimal* Level 0 Packet Identifiers 
		(APIDs in CCSDS) to output.  IDs may be prefixed with 'x' or '0x' if desired,
		but all values will be interpreted as hexidecimal numbers even without
		a prefix.", &sL0Ids,

		"quicklook|q",
		"Also read quicklook data conversions and apply these parsing rules after
		the level 1 rules to determine the output formats.", &bQuicklook

	)) return 13;


	if(pArgs.length < 5){
		errorf("Instrument and dataset list were not supplied, use -h for help.");
		return 13;
	}

	if(bQuicklook){
		errorf("Quicklook output structures not yet implemented.");
		return 13;
	}

	string sHost  = pArgs[1].toLower();
	string sAfter = pArgs[2];
	string sInst  = pArgs[3].toUpper();
	ushort[] pL0Ids;
	string[] pSets;
	long   nAfter; 

	infof("Connecting to %s", sDbConn);
	Connection conn = new Connection(sDbConn);
	scope(exit) destroy(conn);

	try{
		if(!isInstrument(conn, sInst))
			throw new Exception(format!"Invalid instrument name %s"(sInst));

		if(sL0Ids.length != 0){
			pL0Ids = _parsePktIds(sL0Ids);
			if(pL0Ids.length == 0)
				throw new Exception(format!"Could not parse AppIDs in argument %s"(sL0Ids));
		}
		pSets = _getDatasets(conn, sInst, pArgs[4..$]);

		nAfter = cast(long) UNIT_TT2000.convert(DasTime(sAfter));
	}
	catch(Exception ex){
		errorf(ex.toString());
		return 13;
	}

	// Get the last leap second
	QueryParams p;
	p.sqlCommand = "select utc_0 from time_seg_t order by tt2k_0 desc limit 1;";
	string sLastLeap = conn.execParams(p)[0][0].as!string;

	// Get mission, assembly and instrument props
	
	p.sqlCommand = "select * from prop_t;";
	immutable Answer mProps = conn.execParams(p);

	p.sqlCommand = "select host,ttbeg from assembly_t where host = $1 and "~
		"ttbeg < to_tt2k($2::timestamp without time zone) order by ttbeg limit 1;";

	p.argsVariadic(sHost, sAfter);
	immutable Answer mAssembly = conn.execParams(p);
	if(mAssembly.length != 1){
		errorf("Could not find any instrument assemblies named %s @ %s", sHost, sAfter);
		return 13;
	}

	p.sqlCommand = "select pname, ptype, pval, punits from aprop_t where "~
		"host = $1 and ttbeg = $2";
	p.argsVariadic(mAssembly[0]["host"].as!string, mAssembly[0]["ttbeg"].as!long);

	immutable Answer mAProps = conn.execParams(p);

	p.sqlCommand = "select pname, ptype, pval, punits from iprop_t where "~
		"instrument = $1;";
	p.argsVariadic(sInst.toUpper());
	immutable Answer mIProps = conn.execParams(p);

	CdfVar[][string] mVars;

	foreach(sSet; pSets){

		mVars[sSet] = [];

		p.sqlCommand = "select pname, ptype, pval, punits from dprop_t where "~
			"instrument = $1 and dataset = $2;";
		p.argsVariadic(sInst.toUpper(), sSet);
		immutable Answer mDProps = conn.execParams(p);

		string sApidList;
		if(pL0Ids.length > 0){
			sApidList = format!" or apid in (%s)"(pL0Ids.map!(n => to!string(n)));
		}

		string sQuery = format!(
			"select \n"~
			"  instrument, 'x'||to_hex(apid::int) as apid, dataset, param, pdim,\n"~
			"  coord, use, comps, cnames, datasrc, valtype, units, shape, items,\n"~
			"  bytes, enc, isseq, seqinc\n"~
			"from\n"~
			"  param_t\n"~
			"  join var_t using (instrument, dataset, param)\n"~
			"  left join chan_t using (instrument, dataset, param, use)\n"~
			"where\n"~
			"  instrument = '%s' and dataset = '%s' and (apid is null%s)\n"~
			"order by\n"~
			"  instrument, apid, dataset, param, use;"
		)(sInst, sSet, sApidList);

		CdfVar[] pVars = mVars[sSet];

		p.sqlCommand = sQuery;
		foreach(row; conn.execParams(p).rangify()){

			string sParam = row["param"].as!string;

			p.sqlCommand = "select pname, ptype, pval, punits from pprop_t where "~
			"instrument = $1 and dataset = $2 and param = $3;";
			p.argsVariadic(sInst.toUpper(), sSet, sParam);
			immutable Answer mPProps = conn.execParams(p);

			pVars ~= [makeVar(mDProps, mPProps, row)];
		}
	}

	writeGlobalSkel(
		sLastLeap, mProps, sHost.toUpper(), mAProps, sInst, mIProps, mVars
	);
	writeVarsSkel(mVars);

	return 0;
}

/* ************************************************************************* */

struct Attrib{
	string sName;
	string sType;
	string sValue;
}

struct CdfVar {
	string sName;
	string sType;
	int    nElements;
	int    nDims;
	int[]  pSizes;
	bool   bRecVary;
	bool   bDimVary;
	Attrib[] pAttribs;
	double[] pNrvVals;
}

/* Das to CDF datatypes *************************************************** */

string cdfType(string sDasType)
{
	switch(sDasType){
		case "s": return "CDF_CHAR";
		default:
			enforce(false, format!"No conversion to CDF types defined for '%s'"(sDasType));
	}
	return "";
}

/* Das to CDF Properties *************************************************** */
string cdfProp(string sDasProp)
{
	switch(sDasProp){
		case "label": return "FIELDNAM";
		case "info":  return "CATDESC";
		case "pdim":  return "LABLAXIS";
		case "units": return "UNITS";
		default:
			return "";  // needs conversion
	}
}

/* ************************************************************************* */

string _getProp(ref immutable Answer mProps, string sKey, string sDefault)
{
	foreach(row; mProps.rangify()){
		if(row["pname"].as!string == sKey){
			return row["pval"].as!string;
		}
	}
	return sDefault;
}

void writeGlobalSkel(
	string sLastLeap, ref immutable Answer mProps, // All properties
	string sAssem, ref immutable Answer mAProps, // Assembly properties
	string sInstrument, ref immutable Answer mIProps, // Instrument properties
	ref CdfVar[][string] mVars   // The variables
){

	string sMission = _getProp(mProps, "Mission_group", "UNKNOWN");

	writeln(format!"! Skeleton table for Mission %s, Platform %s, Instrument %s, Datasets: %s."(
		sMission, sAssem, sInstrument, mVars.keys().join(", ")
	));
	DasTime dt = DasTime("now");
	writeln(format!"! Generated %s"( dt.isoc(0) ));
	writeln("! Skeleton table created by dastlm_l1db_report\n");

	writeln("#header");
	writeln(format!"%32s: %s"("DATA ENCODING", "IBMPC"));
	writeln(format!"%32s: %s"("MAJORITY","ROW"));
	writeln(format!"%32s: %s\n"("FORMAT","SINGLE"));

	// Output a variable summary here
	int nVars = 0;
	foreach(pVars; mVars.byValue) nVars += pVars.length;

	ulong uGAttribs = mProps.length + mAProps.length + mIProps.length;

	// Everything should have info, label, lablaxis, units, var_type
	// and fillval, so set to 6 for now.
	int nVAttribs = 6;
	
	writeln("
! Variables  G.Attributes  V.Attributes  Records  Dims  Sizes
! ---------  ------------  ------------  -------  ----  -----"
);
	writeln(format!"     0/%d          %d            %d         0/z      0"(
		nVars, uGAttribs, nVAttribs
	));

	writeln(format!"! CDF_LEAPSECONDLASTUPDATED: %s%s%s\n"(
		sLastLeap[0..4], sLastLeap[5..7], sLastLeap[8..10]
	));

	writeln("#GLOBALattributes\n
! Attribute         Entry       Data
! Name              Number      Type       Value
! ---------         ------      ----       -----
");

	foreach(m; [mProps, mAProps, mIProps]){
		foreach(row; m.rangify()){
		
			writeln(format!"%-20s   1:   %s   {\"%s\"} ."(
				format!"\"%s\""(row["pname"].as!string), cdfType(row["ptype"].as!string), 
				row["pval"].as!string
			));
		}
	}

	writeln("#VARIABLEattributes\n");

	foreach(s; ["label","info","pdim","units",""])
		writeln(format!"  \"%s\""(cdfProp(s)));
}

/* ************************************************************************* */

void writeVarsSkel(ref CdfVar[][string] mDsVars)
{
	foreach(sSet; mDsVars.keys()){
		foreach(ref var; mDsVars[sSet]){
			writeln(var.sName);
		}
	}
}

CdfVar makeVar(M, R)(M mDProps, M mPProps, R row)
{
	CdfVar var;

	string sPdim = row["pdim"].as!string;
	string sUse = row["use"].as!string;
	if(sUse == "center"){
		var.sName = sPdim;
	}
	else{
		var.sName = format!"%s%s%s"(sPdim, sUse[0..1].toUpper(), sUse[1..$]);
	}

	return var;
}

/* *************************************************************************** 
 * Check the given categories with the database, also if the cats string is
 * empty, just return everything (lower cased)
 */
string[] _getDatasets(ref Connection conn, string sInst, string[] pSelSets)
{
	string[] pAllSets = setsByInst(conn, sInst.toUpper());

	if(pAllSets.length == 0)
		throw new Exception(format!("Instrument '%s' is unknown.")(sInst));

	if(pSelSets.length == 0)
		return pAllSets;

	foreach(sSet; pSelSets){
		if(! pAllSets.canFind(sSet)){
			errorf(format!(
				"'%s' is not a valid dataset for %s, expected one or "~
				"more of %s")(sSet, sInst.toUpper(), pSelSets.join(","))
			);
			enforce(false);
		}
	}

	return pSelSets;
}

/* ************************************************************************ */

ushort[] _parsePktIds(string sL0Id)
{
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

