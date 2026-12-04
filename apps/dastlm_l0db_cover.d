#!/usr/bin/env dub
/+ dub.sdl:
	dependency "das3d" version="*" path="../deps/das3d"
   dependency "dpq2" version="*" path="../deps/dpq2"
   dependency "dastelem" version="*" path="../"
   subConfiguration "das3d" "dft"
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

// Copyright (C) 2023-2026 Chris Piker <chris-piker@uiowa.edu>
//
// This file is part of dasTelem, a space mission telemetry handling system
//
// dasTelem is free software: you can redistribute it and/or modify it
// under the terms of the GNU General Public License version 3 as
// published by the Free Software Foundation.
//
// dasTelem is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License
// for more details.
//
// You should have received a copy of the GNU General Public License
// version 3 along with dasTelem; see the file COPYING.  If not, see
// <https://www.gnu.org/licenses/>.
//
// SPDX-License-Identifier: GPL-3.0-only

import std.algorithm: canFind;
import std.conv:      to;
import std.format:    format;
import std.process:   environment;
import std.stdio:     stdout, stderr;
import std.string:    join, toLower, toUpper, representation;

import das3.log:      loglevel, debugf, infof, errorf;
import das3.producer: getRdrOpts, PktBuf, Property, StreamFmt, StreamExc, 
                      TagType, writeStreamHeader, writeException, USE_HEAP;
import das3.time:     DasTime;
import das3.units:    UNIT_TT2000, UNIT_US2000, UNIT_DIMENSIONLESS;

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
		time range BEGIN to END. In addition to the total packet count the
		counts by Level 0 packet ID are provided as well.",

		// footer
		"ENVIRONMENT\v
		The environment variable DASTELEM is present it provides the default
		database connection string.  If DASTELEM is not in your environment,
		the compiled in default is \""~DBCONN~"\".\v
		\v
		SEE ALSO\v
		dastlm_l0db_reader - Stream Level 0 packets from the database\v
		\v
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
	string sInter = pArgs[3];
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

	// Get the integer bin width and the 1/2 bin width  
	// For now this depends on all packet times being TT2K
	// TODO: Generalize to not TT2K DB storage in order to handle planetary 
	//       missions what use Solar System Barycenter times.
	if( sInter.to!float < 1.0){
		writeStreamHeader!DASVER();
		return writeException!DASVER(StreamExc.Query, 
			"Coverage bins must be at least 1 second long"
		);
	}

	long nBinLen = cast(int)(sInter.to!float) * 1_000_000_000L;
	long nBinHalf = nBinLen / 2; //<--sane truncation, not python3 type change insanity

	_sendStreamHdr(pConn, sInst, sModel, nBinLen);

	// The number of nano seconds to subtract from  a post 2017-01-01 leap-second time
	// to get to the beginning of a even minute for nice bin boundaries
	immutable long nEvenMinute = 9184000000L;  

	// Construct the query over all Level 0 Packet IDs
	string[] pCols; // The pkt_type_t columns to select. 
	string   sColJoin = ", ";
	string[] pSum;  // The sum column, 
	string   sSumJoin = " + ";
	string[] pWith; // The sub queries in the with section
	string   sWithJoin = ",\n  ";
	string[] pJoin; // The full join section
	string   sJoinJoin = " ";
	short[]  pPktIds;
	PktTypeProps mPktProps = _getPktProps(pConn);

	QueryParams p;
	p.sqlCommand = "select l0id,label from pkt_type_t where instrument = $1 order by l0id";
	p.argsVariadic(sInst);
	immutable Answer mIds = pConn.execParams(p);
	foreach(row; mIds.rangify()){
		short nPktId = row["l0id"].as!short;  // database doesn't have unsigned types :-(
		string sL0Tbl = getL0Table(pConn, nPktId, aModel);

		if(sL0Tbl.length == 0) continue;

		pPktIds ~= nPktId;
		pCols ~= format!"coalesce(x%03x, 0) as rate_x%03x"(nPktId, nPktId);
		pSum ~= format!"coalesce(x%03x, 0)"(nPktId);

		pWith ~= format!(
"  x%03x_t as (
    select   ((tt2k-%d)/%d)*%d + %d + %d as center, count(*) as x%03x
    from     %s
    where    tt2k >= %d and tt2k < %d
    group by (tt2k-%d)/%d
  )"  
		)(
			nPktId, nEvenMinute, nBinLen, nBinLen, nEvenMinute, nBinHalf, nPktId,
			sL0Tbl, 
			ttBeg, ttEnd, 
			nEvenMinute, nBinLen
      );

		pJoin ~= (pJoin.length == 0 ? format!"x%03x_t"(nPktId) : 
			format!"full join x%03x_t using(center)"(nPktId)
		);
	}

	if(pPktIds.length == 0){
		return writeException!DASVER(StreamExc.NoData, format!(
			"No Level 0 packets found for %s - %s data from %s to %s"
			)(sInst, sModel, sBeg, sEnd)
		);
	}

	// Send the packet header
	_sendPktHdr(sInst, sModel, pPktIds, mPktProps, nBinLen);

	// Finish the query string, and send the packet header
	string sQuery = format!(
"with
  %s
select 
  center, %s as total, %s
from
  %s
order by center;
"	)(
		pWith.join(sWithJoin), pSum.join(sSumJoin), pCols.join(sColJoin), 
		pJoin.join(sJoinJoin)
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
				packet.write(to!int(row["total"].as!long));
				foreach(i; 2..row.length)
					packet.write(to!int(row[i].as!long));
			}
			else{
				double fTime = UNIT_US2000.convert(
					to!double(row["center"].as!long), UNIT_TT2000
				);
				packet.write(fTime);
				packet.write( to!float(row["total"].as!long) );
				foreach(i; 2..row.length)
					packet.write( to!float(row[i].as!long) );
			}

			packet.send(stdout);
			++nPkts;
		}
	}

	// If 
	if(nPkts == 0)
		writeException!DASVER(StreamExc.NoData, format!"No data in range %s to %s"(sBeg, sEnd));
	else
		infof("%d packets output for range %s to %s", nPkts, sBeg, sEnd);

	return 0;
}

/* ************************************************************************ */
int _listInstInfo(ref Connection pConn, string sInst)
{
	stderr.writef!("TODO: List %s models & L0 packet IDs\n")(sInst);
	return 0;
}

/* ************************************************************************ */
string _getUnits(long nBinNano){
	string sUnits = "packets/bin";
	
	if(nBinNano ==           1_000_000_000L)
		sUnits = "packets/sec";
	else if(nBinNano ==     60_000_000_000L)
		sUnits = "packets/min";
	else if(nBinNano ==  3_600_000_000_000L)
		sUnits = "packets/hour";
	else if(nBinNano == 86_400_000_000_000L)
		sUnits = "packets/day";
	
	return sUnits;
}

/* ************************************************************************ */

// Get the mission, instrument & model properties and send them down
// the line in a stream header
void _sendStreamHdr(
	ref Connection pConn, string sInst, string sModel, long nBinNano
){
	string[] aQueries = [
		"select pname, ptype, pval, punits from mis_prop_t order by pname;",
		format!(
			"select pname, ptype, pval, punits from inst_prop_t where instrument = '%s'"~
			" order by pname;"
		)(sInst.toUpper()),
		format!(
			"select pname, ptype, pval, punits from inst_model_prop_t where instrument = '%s'"~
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

	// Get the yLabel in there at the top or autoplot won't show it at all.
	// inclusion in the packet header isn't enough
	string sYLabel = _getUnits(nBinNano);
	pProps ~= Property("yLabel", "s", sYLabel, UNIT_DIMENSIONLESS.toString());
	pProps ~= Property("title",format!"%s - %s Coverage by Packet ID"(
		sInst, sModel.toUpper()
	));

	writeStreamHeader!DASVER(pProps);
}


/* ************************************************************************ */

alias PktTypeProps = Property[string][short];

/++ Convert the table of packet properties into two nested dictionaries
 +  for easy lookup +/

PktTypeProps _getPktProps(ref Connection pConn){
	PktTypeProps mProps;

	QueryParams p;
	p.sqlCommand = "select l0id, pname, ptype, pval, punits from pkt_type_prop_t"~
	  " order by l0id,pname;";
	foreach(row; pConn.execParams(p).rangify()){
		short l0id = row["l0id"].as!short;
		string pname = row["pname"].as!string;
		if( !(l0id in mProps))
			mProps[l0id] = new Property[string];

		mProps[l0id][pname] = Property( 
			row["pname"].as!string, row["ptype"].as!string, 
			row["pval"].as!string, row["punits"].as!string
		);
	}
	return mProps;
}

void _sendPktHdr(
	string sInst, string sModel, short[] pPktIds, PktTypeProps mProps, long nBinNano
){

	string sUnits = _getUnits(nBinNano);

	PktBuf!(USE_HEAP, DASVER) packet;
	packet.tag(TagType.Hx, 1);

	static if (DASVER == StreamFmt.v30){  // Das3 Version

		packet.writef!("
<dataset name=\"%s_%s_coverage\" plot=\"cartesian2d\" rank=\"1\" index=\"*\">
  <coord axis=\"x\" physDim=\"time\" >
    <properties><p name=\"label\">UTC</p></properties>
    <scalar use=\"center\" semantic=\"datetime\" index=\"*\" units=\"TT2000\">
      <packet numItems=\"1\" itemBytes=\"8\" encoding=\"LEint\" />
    </scalar>
  </coord>
")(sInst.toLower(), sModel.toLower());

		// First send the summary
		packet.writef!(
"  <data name=\"rate_total\" physDim=\"rate\" >
    <properties>
      <p name=\"label\">Total Rate</p>
      <p name=\"info\">Total rate for all %s - %s packets</p>
    </properties>
    <scalar use=\"center\" semantic=\"integer\" index=\"*\" units=\"%s\" >
      <packet numItems=\"1\" itemBytes=\"4\" encoding=\"LEint\" />
    </scalar>
  </data>
")(sUnits, sInst, sUnits);

		// Now each 
		foreach(i, nPktId; pPktIds){
			packet.writef!("  <data name=\"rate_x%03x\" physDim=\"rate\" >\n")(nPktId);
			if((nPktId in mProps)&&(mProps[nPktId].length > 0)){
				packet.write("    <properties>\n".rep);
				foreach(ref pProp; mProps[nPktId])
					packet.writef!("      %s\n")(pProp.toString!DASVER);
				packet.write("    </properties>\n".rep);
			}
		
			packet.writef!(
"    <scalar use=\"center\" semantic=\"integer\" index=\"*\" units=\"%s\" >
      <packet numItems=\"1\" itemBytes=\"4\" encoding=\"LEint\" />
    </scalar>
  </data>
"			)(sUnits);
		}
		
		packet.write("</dataset>\n".rep);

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
"  <y name=\"rate_total\" units=\"%s\" type=\"little_endian_real4\" >
    <properties yLabel=\"Total Rate\" ySummary=\"Total rate for all %s - %s packets\" />
  </y>")(sUnits, sInst, sModel.toUpper());

		// Now each id
		foreach(i, nPktId; pPktIds){
			packet.writef!(
				"  <y name=\"rate_x%03x\" units=\"%s\" type=\"little_endian_real4\" >\n"
			)(nPktId, sUnits);

			if((nPktId in mProps)&&(mProps[nPktId].length > 0)){
				packet.write("    <properties\n".rep);
				foreach(ref pProp; mProps[nPktId])
					packet.writef!("      %s\n")(pProp.toString!DASVER("y"));
				packet.write("    />\n".rep);
			}
			packet.write("  </y>\n".rep);
		}
   
		packet.write("</packet>\n".rep);
	}

	packet.send(stdout);
}



