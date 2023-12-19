#!/usr/bin/env dub
/+ dub.sdl:
	name "dastlm_l1db_report"
	dependency "das2" version="*" path="../../das2D"
   dependency "dpq2" version="*" path="../../dpq2"
   dependency "dastelem" version="*" path="../"
   subConfiguration "das2" "spice"
   subConfiguration "dpq2" "static"
+/


import das2.log:      loglevel, debugf, infof, errorf;
import das2.time:     DasTime;
import das2.units:    UNIT_TT2000;

import dastelem.dbase: as, rangify, Answer, Connection, isInstrument, setsByInst;

/* ************************************************************************ */

int main(string[] pArgs){
	const string name = "dastlm_l1db_skel";
	string sLevel = "info";
	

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


	if(argv.length < 5){
		errorf("Instrument and dataset list were not supplied, use -h for help.");
		return 13;
	}

	string sHost  = argv[1].toLower();
	string sAfter = argv[2];
	string sInst  = argv[3].toUpper();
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
			pL0Ids = _parseL0Ids(sL0Ids);
			if(pL0Ids.length == 0)
				throw new Exception(format!"Could not parse AppIDs in argument %s"(sL0Ids));
		}
		pSets = _getDatasets(conn, sInst, argv[4..$]);

		nAfter = cast(long) UNIT_TT2000.convert(DasTime(sAfter));
	}
	catch(Exception ex){
		errorf(ex.toString());
		return 13;
	}

	// Get mission, assembly and instrument props
	QueryParams p;
	p.sqlCommand = "select * from prop_t;";
	immutable Answer mProps = conn.execParams(p);

	p.sqlCommand = "select host,ttbeg from assembly_t where host = $1 and "~
		"ttbeg < to_tt2k($2) order by ttbeg limit 1;";

	p.argsVariadic(sHost, sAfter);
	immutable Answer mAssembly = conn.execParams(p);
	if(mAssembly.length != 1){
		errorf("Could not find any instrument assemblies named %s @ %s", sHost, sAfter);
		return 13;
	}

	p.sqlCommand = "select pname, ptype, pval, punits from aprop_t where "~
		"host = $1 and ttbeg = $2";
	p.argsVariadic(mAssembly[0]["host"], mAssembly[0]["ttbeg"]);

	immutable Answer mAProps = conn.execParams(p);

	p.sqlCommand = "select pname, ptype, pval, punits from iprop_t where "~
		"instrument = $1;";
	p.argsVariadic(sInst.toUpper());
	immutable Answer mIProps = conn.execParams(p);

	CdfVar[][string] mVars;

	foreach(sSet; pSets){

		p.sqlCommand = "select pname, ptype, pval, punits from dprop_t where "~
			"insturment = $1 and dataset = $2;";
		p.argsVariadic(sInst.toUpper(), sSet);
		immutable Answer mDProps = conn.execParams(p);

		sApidList;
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
		)(sApidList);

		CdfVar[] pVars = mVars[sSet];

		p.sqlCommand = sQuery;
		foreach(row; conn.execParams(p).rangify()){

			string sParam = row["param"].as!string;

			p.sqlCommand = "select pname, ptype, pval, punits from pprop_t where "~
			"insturment = $1 and dataset = $2 and param = $3;";
			p.argsVariadic(sInst.toUpper(), sSet, sParam);
			immutable Answer mPProps = conn.execParams(p);

			pVars ~= [makeVar(mDProps, mPProps, row)];
		}
	}

	writeGlobal(mProps, mAProps, mIProps, mVars);
	writeVars(mVars);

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

/* ************************************************************************* */
void writeGlobal(M, R)(M mProps, M mAProps, M mIProps, R row)
{

}

/* ************************************************************************* */

void writeVars(CdfVar[] pVars)
{

}

CdfVar makeVar(M, R)(M mDProps, M mPProps, R row)
{

}

/* *************************************************************************** 
 * Check the given categories with the database, also if the cats string is
 * empty, just return everything (lower cased)
 */
string[] _getDatasets(ref Connection conn, string sInst, string[] pSelSets)
{
	string[] pAllDs = setsByInst(conn, sInst.toUpper());

	if(pAllDs.length == 0)
		throw new Exception(format!("Instrument '%s' is unknown.")(sInst));

	if(sSets.length == 0)
		return pAllStreams;
	
	string[] pSelSets = sSets.split(",");

	foreach(sSet; pSelSets){
		if(! pAllSets.canFind(sSet)){
			throw new ProdException(StreamExc.Query, format!(
				"'%s' is not a valid dataset for %s, expected one or "~
				"more of %s")(sSet, sInst.toUpper(), pSelSets.join(","))
			);
		}
	}

	return pSelSets;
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

