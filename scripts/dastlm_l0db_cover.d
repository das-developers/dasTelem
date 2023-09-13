#!/usr/bin/env dub
/+ dub.sdl:
	dependency "das2" version="*" path="../../das2D"
   dependency "dpq2" version="*" path="../../dpq2"
   dependency "dastelem" version="*" path="../"
   subConfiguration "das2" "spice"
   subConfiguration "dpq2" "static"

   configuration "das3" {
		targetName "dastlm_l0db_cover"
		targetType "executable"
		versions   "das3"
	}

	configuration "das2" {
		targetName "dastlm_l0db_cover2"
		targetType "executable"
		versions   "das2"
	}
+/

import std.conv:      to;
import std.format:    format;
import std.process:   environment;
import std.stdio:     stdout, stderr;
import std.string:    join, toLower, toUpper, representation;

import das2.log:      loglevel, debugf, infof, errorf;
import das2.producer: getRdrOpts, PktBuf, Property, StreamFmt, StreamExc, 
                      TagType, writeStreamHeader, writeException, USE_HEAP;
import das2.time:     DasTime;
import das2.units:    UNIT_TT2000, UNIT_US2000, UNIT_DIMENSIONLESS;

import dastelem.dbase: as, rangify, Answer, Result, Connection, QueryParams, 
                       checkModel, isInstrument, getL0Table;

alias rep = representation;

/* Static ***************************************************************** */

string DBCONN = "postgresql://tlm_ro@localhost/dastelem";

version(das2){
	immutable(StreamFmt) DASVER = StreamFmt.v22;

	const string PROG = "tis_l0db_cover2";
	const string STREAM_VER = "v2.2";
}
version(das3){
	immutable(StreamFmt) DASVER = StreamFmt.v30;

	const string PROG = "tis_l0db_cover";
	const string STREAM_VER = "v3.0";
}

/* ************************************************************************ */

int main(string[] pArgs){

	string sLevel = "info";
	bool bSum = false;
	bool bListInfo = false;

	string sDbConn = DBCONN;
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getRdrOpts!DASVER(
		pArgs, // program arguments

		PROG, // name
		"Write L0 packet counts per time bin as a das "~STREAM_VER~" stream", // summary
		PROG ~ " [options] INST MODEL BIN_SECONDS BEGIN END", // Usage

		// description
		PROG ~ " opens a connection to the database and reads packet counts
		per bin of INTERVAL seconds for a given INSTrument MODEL over the
		time range BEGIN to END. By default output is broken out by Level 0
		packet ID, though this can be changed using the options below.",

		// footer
		"ENVIRONMENT\v
		The environment variable DASTELEM is present it provides the default
		database connection string.  If DASTELEM in not in your environment,
		the compiled in default
		is \""~DBCONN~"\".\v
		\v
		SEE ALSO\v
		dastlm_l0db_reader - Stream Level 0 packets from the database\v
		AUTHOR\v
		Chris Piker <chris-piker@uiowa.edu>",

		// options
		"list|L",
		"Don't actually output any data, just print instrument models, and 
		packet IDs from the telemetery database for the given instrument to 
		stderr.",  &bListInfo,

		"level|l",
		"The console logging level, one of debug, info, warning, error.  Defaults
		to info.", &sLevel,

		"database|d",
		"A postgres connection string.  Defaults to \""~sDbConn~"\" if not
		specified.", &sDbConn

	)) return 13;

	loglevel(sLevel);

	infof("Connecting to %s", sDbConn);
	Connection pConn = new Connection(sDbConn);
	scope(exit) destroy(pConn);

	// The -L opiton takes us down a whole different path, we're not even a das
	// reader at that point
	if(bListInfo){
		if(pArgs.length < 2){
			errorf("Instrument name not specified, use -h for more help.");
			return 7;
		}
		return _listInstInfo(pConn, pArgs[1]);
	}

	if(pArgs.length < 6){  // Have enough args for regular ops?
		errorf("Required command line parameters missing, use -h for help.");
		return 7;
	}

	string sInst = pArgs[1].toUpper();
	string sModel = pArgs[2].toLower();
	string sIntr = pArgs[3];
	string sBeg = pArgs[4];
	string sEnd = pArgs[5];
	long ttBeg, ttEnd;
	char[3] aModel;
	ubyte   uModel;

	try{
		if(!isInstrument(pConn, sInst))
			throw new Exception(format!"Invalid instrument name %s"(sInst));

		auto model = checkModel(pConn, sInst, sModel);
		aModel = model[0];
		uModel = model[1];

		ttBeg = cast(long) UNIT_TT2000.convert(DasTime(sBeg));
		ttEnd = cast(long) UNIT_TT2000.convert(DasTime(sEnd));
	}
	catch(Exception ex){
		writeStreamHeader!DASVER();
		return writeException!DASVER(StreamExc.Query, ex.msg /* ex.toString()*/);
	}

	_sendStreamHdr(pConn, sInst, sModel);

	// Get the integer bin width and the 1/2 bin width  
	// For now this depends on all packet times being TT2K
	// TODO: Generalize to not TT2K DB storage in order to handle planetary 
	//       missions what use Solar System Barycenter times.
	if( sInst.to!float < 1.0){
		return writeException!DASVER(StreamExc.Query, 
			"Coverage bins must be at least 1 second long"
		);
	}

	long nBinLen = cast(int)(sInst.to!float) * 1_000_000_000L;
	long nBinHalf = nBinLen / 2; //<--sane truncation, not python3 type change insanity

	// The number of nano seconds to subtract from  a post 2017-01-01 leap-second time
	// to get to the beginning of a even minute for nice bin boundaries
	immutable long nTt2k2017EvenMin = 9184000000L;  

	// Construct the query over all APIDs
	string[] pCols = ["center"];
	string[] pSum = []; 
	string[] pSubQuery = [];
	short[] pPktIds = [];
	string[] pInfo = [];

	QueryParams p;
	p.sqlCommand = "select apid,label from apid_t where instrument = $1 order by apid";
	p.argsVariadic(sInst);
	immutable Answer mApid = pConn.execParams(p);
	foreach(row; mApid.rangify()){
		short nPktId = row["apid"].as!short;  // database doesn't have unsigned types :-(
		pInfo ~= row["label"].as!string;
		pPktIds ~= nPktId;
		string sL0Tbl = getL0Table(pConn, nPktId, aModel);
		if(sL0Tbl.length == 0) continue;

		pCols ~= format!"coalesce(x%03x, 0) as num_x%03x"(nPktId, nPktId);
		pSum ~= format!"coalesce(x%03x, 0)"(nPktId);

		pSubQuery ~= format!("
  (
    select   ((tt2k-%d)/%d)*%d + %d + %d as center, count(*) as x%03x
    from     l0mag_fm1_x%03x_t
    group by (tt2k-%d)/%d
  ) x%03x_t
"     )(nTt2k2017EvenMin, nBinLen, nBinLen, nTt2k2017EvenMin, nBinHalf, 
        nPktId, nPktId, nTt2k2017EvenMin, nBinLen, nPktId
      );
	}

	if(mApid.length == 0){
		return writeException!DASVER(StreamExc.NoData, format!(
			"No Level 0 packets found for %s - %s data from %s to %s"
			)(sInst, sModel, sBeg, sEnd)
		);
	}

	string sOpen = "";
	string sClose = "";
	if(mApid.length > 1){
		sOpen = "("; sClose = ")";
	}

	// Send the packet header
	_sendPktHdr(sInst, sModel, pPktIds, pInfo, nBinLen);

	// Finish the query string, and send the packet header
	string sQuery = format!(
"select %s as total, %s
from %s 
  %s 
%s where 
  center >= %d and center < %d order by center;
"	)(
		pSum.join(" + "), pCols.join(", "), sOpen, pSubQuery.join("full outer join"),
		sClose, ttBeg, ttEnd
	);

	int nPkts = 0;

	// Since this query is rather special purpose, we're doing this the 
	// old-fashioned way since it's less code if used once.

	debugf("Sending...\n%s", sQuery);
	QueryParams pd; pd.sqlCommand = sQuery;
	pConn.sendQueryParams(pd);
	pConn.setSingleRowMode();

	PktBuf!(8+32*4, DASVER) packet;
	bool bCont = true;
	while(bCont){
		immutable(Result) pResult = pConn.getResult();  // blocks on a result
		if(pResult is null)
			break;

		immutable(Answer) mTbl = pResult.getAnswer();
		if(mTbl.length == 0)
			break;

		foreach(row; mTbl.rangify()){
			packet.tag(TagType.Pd, 1);   // Format and send data

			static if (DASVER == StreamFmt.v30){
				packet.write(row["center"].as!long);
				packet.write(row["total"].as!int);
				foreach(i; 2..row.length)
					packet.write(row[i].as!int);
			}
			else{
				double fTime = UNIT_US2000.convert(
					to!double(row["center"].as!long), UNIT_TT2000
				);
				packet.write(fTime);
				packet.write( to!float(row["total"].as!int) );
				foreach(i; 2..row.length)
					packet.write( to!float(row[i].as!int) );
			}

			packet.send(stdout);
		}
	}

	return 0;
}

/* ************************************************************************ */
int _listInstInfo(ref Connection pConn, string sInst)
{
	stderr.writef!("TODO: List %s models & L0 packet IDs\n")(sInst);
	return 0;
}

/* ************************************************************************ */

// Get the mission, instrument & model properties and send them down
// the line in a stream header
void _sendStreamHdr(ref Connection pConn, string sInst, string sModel)
{
	string[] aQueries = [
		"select pname, ptype, pval, punits from prop_t order by pname;",
		format!(
			"select pname, ptype, pval, punits from iprop_t where instrument = '%s'"~
			" order by pname;"
		)(sInst.toUpper()),
		format!(
			"select pname, ptype, pval, punits from iprop_t where instrument = '%s'"~
			" and model = '%s' order by pname;"
		)(sInst.toUpper(), sModel.toLower())
	];

	string[] aPre = ["", "inst_", "model_"];

	Property[] pProps;
	foreach(i, sQuery; aQueries){
		QueryParams p; p.sqlCommand = sQuery;
		foreach(row; pConn.execParams(p).rangify()){
			
			pProps ~= Property(
				format!"%s%s"(aPre[i],  row["pname"].as!string),
				row["ptype"].as!string, row["pval"].as!string, 
				row["punits"].isNull() ? 
					UNIT_DIMENSIONLESS.toString() : row["punits"].as!string
			);
		}
	}

	writeStreamHeader!DASVER([
		Property("title",format!"%s - %s Coverage by Packet ID"(sInst, sModel.toUpper())),
	]);
}


/* ************************************************************************ */

void _sendPktHdr(
	string sInst, string sModel, short[] pPktIds, string[] pInfo, long nBinNano
){

	string sUnits;
	if(nBinNano ==           1_000_000_000L)
		sUnits = "Hz";
	else if(nBinNano ==     60_000_000_000L)
		sUnits = "minute**-1";
	else if(nBinNano ==  3_600_000_000_000L)
		sUnits = "hour**-1";
	else if(nBinNano == 86_400_000_000_000L)
		sUnits = "day**-1";
	else
		sUnits = "time bin**-1";

	PktBuf!(USE_HEAP, DASVER) packet;
	packet.tag(TagType.Hx, 1);

	static if (DASVER == StreamFmt.v30){  // Das3 Version

		packet.writef!("
<dataset name=\"%s_%s_coverage\" plot=\"cartesian2d\" rank=\"1\" shape=\"*\">
  <coord axis=\"x\" physDim=\"time\" >
    <properties><p name=\"label\">UTC</p></properties>
    <scalar use=\"center\" valType=\"datetime\" shape=\"*\" units=\"TT2000\">
      <packet numItems=\"1\" itemBytes=\"8\" encoding=\"LEint\" />
    </scalar>
  </coord>
")(sInst.toLower(), sModel.toLower());

		// First send the summary
		packet.writef!(
"  <data name=\"total\" physDim=\"rate\" >
    <properties>
      <p name=\"label\">Total Rate</p>
      <p name=\"info\">Total rate for all %s - %s packets</p>
    </properties>
    <scalar use=\"center\" valType=\"int\" shape=\"*\" units=\"%s\" >
      <packet numItems=\"1\" itemBytes=\"4\" encoding=\"LEint\" />
    </scalar>
  </data>
")(sUnits, sInst, sModel.toUpper());

		// Now each 
		foreach(i, nPktId; pPktIds){
			packet.writef!(
"  <data name=\"num_x%03x\" physDim=\"rate\" >
    <properties>
      <p name=\"label\">0x%03x Rate</p>
      <p name=\"info\">%s</p>
    </properties>
    <scalar use=\"center\" valType=\"int\" shape=\"*\" units=\"%s\" >
      <packet numItems=\"1\" itemBytes=\"4\" encoding=\"LEint\" />
    </scalar>
  </data>
")(nPktId, nPktId, pInfo[i], sUnits);
		}

		packet.write("</dateset>\n".rep);
	}
	else{                              // Das2 Version 

		packet.write("
<packet>
  <x name=\"time\" units=\"us2000\" type=\"little_endian_real8\">
    <properties xLabel=\"UTC\" />
  </x>
".rep);

		// First send the summary
		packet.writef!(
"  <y name=\"total\" units=\"%s\" type=\"little_endian_real4\" >
    <properties yLabel=\"Total Rate\" ySummary=\"Total rate for all %s - %s packets\" />
  </y>
")(sUnits, sInst, sModel.toUpper());

		// Now each 
		foreach(i, nPktId; pPktIds){
			packet.writef!(
"  <y name=\"num_x%03x\" units=\"%s\" type=\"little_endian_real4\" >
    <properties yLabel=\"0x%03x Rate\" ySummary=\"%s\" />
  </y>
")(nPktId, sUnits, nPktId, pInfo[i]);

		}

		packet.write("</packet>\n".rep);
	}

	packet.send(stdout);
}



