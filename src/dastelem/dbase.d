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

/+ Utilities for interacting with a das-telem postgres database +/

module dastelem.dbase;

import core.time:     Duration, MonoTime, dur;
import core.thread:   Thread;
import std.algorithm: all, copy, map;
import std.array:     array, join;
import std.ascii:     isAlphaNum;
import std.bitmanip:  write;
import std.conv:      to;
import std.datetime:  DateTime;
import std.exception: enforce;
import std.format:    format;
import std.socket:    Socket, SocketSet;
import std.stdio:     stderr;
import std.string:    join, representation, indexOf, split, toLower, toUpper;
import std.typecons:  Tuple, tuple;

import das3.log:      debugf, infof, errorf;
import das3.time:     DasTime;
import das3.units:    UNIT_TT2000;

import dastelem.packet;

public import dpq2:  Answer, Array, as, asArray, Connection, ResponseException, 
                     PGbytea, QueryParams, Result, Row, rangify,
                     ConnectionException, Value;
//public import dpq2.connection: ConnectionException;

/* ************************************************************************ */
/* Something is in the database was unexpected */

class DBContentException : Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) pure @safe
	{
		super(msg, file, line);
	}	
}

/* ************************************************************************ */
/* Makes query code with debugging shorter, ment to be used as a "memeber" 
   function for QueryParams objects as follows:

   QueryParams p;

   p.query("select dbschema from tset_t where collection = $1", sCollection);

*/

ref QueryParams query(Targs ...)(ref QueryParams p, string sQuery, Targs t_args){
	string[] pArgs;
	pArgs.length = t_args.length;

	static foreach(i, T; Targs){
		pArgs[i] = format!"%s"(t_args[i]);
	}

	debugf("%s [%s]", sQuery,  pArgs.join(","));
	p.sqlCommand = sQuery;

	static if(t_args.length > 0){
		p.argsVariadic(t_args);
	}
	return p;
}

/* ************************************************************************ */
/* Connection Help */

string addPassword(string sDbConn, bool bPrompt=false)
{
	
	// Get the user portion from things like:
	// "postgresql://soc_logger@localhost/tracers_tlm"

	ptrdiff_t iBeg = sDbConn.indexOf("//");
	ptrdiff_t iEnd = sDbConn.indexOf("@");
	if(iBeg == -1 || iEnd == -1 || (iBeg + 2) == (iEnd -1))
		throw new Exception(format(
			"Couldn't find userspec portion of connection string '%s'"
		));
	iBeg += 2;

	// See if there's already a password
	ptrdiff_t iColon = sDbConn[iBeg..iEnd].indexOf(':');
	if(iColon == -1){

		// For now always insert "derp", will get from prompt later
		string sUserSpec = format!"%s:%s"(sDbConn[iBeg..iEnd], "derp");

		return format!"%s%s%s"(sDbConn[0..iBeg], sUserSpec, sDbConn[iEnd..$]);
	}
	else
		return sDbConn;
}

/++ Check the given string to see if it matches a defined instrument name +/
bool isInstrument(ref Connection conn, string sInst)
{
	QueryParams p;
	p.sqlCommand = "select count(*) from inst_t where instrument = $1;";
	p.argsVariadic(sInst.toUpper());
	long n = conn.execParams(p)[0][0].as!long;
	return (n == 1);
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
	p.sqlCommand = "select model,mid from inst_model_t where instrument = $1 and model = $2";
	p.argsVariadic(_inst, _model);
	immutable Answer mTbl = pConn.execParams(p);
	if(mTbl.length == 0){
		throw new Exception(format!"%s is not a recognized %s model."(_model, _inst));
	}
	char[3] aRet = _model[0..3];
	ubyte nRet = (mTbl[0][1].as!ushort).to!ubyte;
	return tuple!(char[3], ubyte)(aRet, nRet);
}


/* ************************************************************************ */
/* General Information */

/++ Ask the database for the stream types produced by an instrument 
 +/
string[] setsByInst(ref Connection conn, string sInst)
{
	QueryParams p;
	p.sqlCommand = "select distinct l0id, dataset from ds_var_chan_t where instrument = $1 order by l0id;";
	p.argsVariadic(sInst.toUpper());

	string[] pRet = conn.execParams(p).rangify().map!(row => row[1].as!string).array;
	return pRet;
}

/++ Ask the database for the Level 0 Pkt ID associated with a channel for this instrument
 +/
ushort[] lv1ToLv0ByInst(ref Connection conn, string sInst, string[] pStreams = [])
{
	QueryParams p;
	
	// Input validation
	foreach(sStream; pStreams){
		enforce(
			sStream.all!( c => (isAlphaNum(c) || c == '_')), 
			format!"Invalid data stream '%s'"(sStream)
		);
	}

	string sQuery;
	if(pStreams.length == 0){
		sQuery = "select distinct l0id from ds_var_chan_t where instrument = $1;";	
	}
	else{
		sQuery = "select distinct l0id from ds_var_chan_t where instrument = $1 "~
		                "and ( lower(dataset) =  ";
		for(int i = 0; i < pStreams.length; ++i){
			if(i > 0)
				sQuery ~= " or lower(dataset) = ";
			sQuery ~= format!" lower('%s')"(pStreams[i]);
		}
		sQuery ~= ");";
	}

	debugf("Query: %s [%s]", sQuery, sInst.toUpper());
	
	p.sqlCommand = sQuery;
	p.argsVariadic(sInst.toUpper());

	immutable Answer aTbl = conn.execParams(p);
	if(aTbl.length == 0)
		return [];

	ushort[] pRet;  // Dynamic array, hence the 'p'ointer mnemonic
	foreach(row; aTbl.rangify()){
		pRet ~= row[0].as!ushort;
	}
	return pRet;
}

/++ Ask the database for the AppID associated with with an instrument, even
 + if no specific channels are defined
 +/
ushort[] lv0IdsByInst(ref Connection conn, string sInst)
{
	QueryParams p;
	p.sqlCommand = "select l0id from pkt_type_t where instrument = $1 order by l0id;";	
	
	p.argsVariadic(sInst.toUpper());
	immutable Answer aTbl = conn.execParams(p);
	if(aTbl.length == 0)
		return [];

	ushort[] pRet;  // Dynamic array, hence the 'p'ointer mnemonic
	foreach(row; aTbl.rangify()){
		pRet ~= row[0].as!ushort;
	}
	return pRet;
}


/++ Print Packet IDs for an instrument in a way that's useful for command line programs +/
int listL0Ids(ref Connection pConn, string sInst){
	int nIds = 0;
	QueryParams p;

	stderr.write( format!("%s Packet IDs:\n")(sInst.toUpper()) );	

	p.sqlCommand = "select 'x'||to_hex(l0id::int) as l0id,label from pkt_type_t where instrument = $1;";
	p.argsVariadic(sInst.toUpper());

	foreach(row; pConn.execParams(p).rangify()){
		stderr.write(format!("   %s: %s\n")(row[0].as!string, row[1].as!string));
		++nIds;
	}

	if(nIds == 0){
		errorf(format!"%s has no listed level 0 packet IDs."(sInst.toUpper()));
		return 6;
	}

	return 0;
}

/++ Print instrument models in a way that's useful for command line programs +/

int listModels(ref Connection pConn, string sInst)
{
	QueryParams p;
	int nModels = 0;

	stderr.write(format!"%s Models:\n"(sInst.toUpper()));

	// Could use a fancy crosstab for this, will just handle it the easy way

	p.sqlCommand = 
		"select model, mid, _comment from inst_model_t "~
		"where instrument = $1 "~
		"order by model";
	p.argsVariadic(sInst.toUpper());
	
	foreach(row; pConn.execParams(p).rangify()){
		string sInfo = row[2].isNull ? "" : row[2].as!string;

		stderr.write(format!("   %s_%s:  MID %02d  NOTE %s\n")(
			sInst.toLower(), row[0].as!string, row[1].as!short, sInfo
		));
		++nModels;
	}
	if(!nModels){
		errorf(format!("%s has no listed hardware models.")(sInst.toUpper()));
		return 6;
	}

	return 0;
}

/++ Print assemblies in a way that's useful for command line programs +/
int listAssemblies(ref Connection pConn /* var name is nuts */)
{
	QueryParams p;
	int nAssem = 0;

	stderr.write("Instrument models in named assemblies:\n");

	p.sqlCommand = "select
  assembly,instrument,model,from_tt2k(ttbeg) as ttbeg,from_tt2k(ttend) as ttend,notes
from
  asm_member_t left join asm_t using(assembly)
order by 
  assembly,instrument,model";


	immutable Answer aTbl = pConn.execParams(p);

	if(aTbl.length == 0){
		stderr.write("No insturment assemblies defined in the database\n");
		return 0;
	}

	enum sFmt = "%-8s  %11s  %12s  %12s  %s\n";

	stderr.writef(sFmt,
		"Assembly", "Member", "Attached", "Detached", "Description"
	);
	stderr.writef(sFmt,
		"--------", "-----------", "------------", "-------------",
		"------------------------------"
	);

	string sLastAsm = "";

	foreach(row; aTbl.rangify()){
		string sAsm = row[0].as!string;
		string sMember = format!"%s-%s"(
			row[1].as!string.toLower(),row[2].as!string.toLower(),
		);
	
		DateTime dt;
		string sBeg = "";
		if(!row[3].isNull){
			dt = row[3].as!DateTime;
			sBeg = format!"%04d-%02d-%02d"(dt.year,dt.month,dt.day);
		}
		string sEnd = "";
		if(!row[4].isNull){
			dt = row[4].as!DateTime;
			sEnd = format!"%04d-%02d-%02d"(dt.year,dt.month,dt.day);
		}
		string sDesc = row[5].isNull ? "(no description)" : row[5].as!string;
		
		if(sLastAsm == sAsm){
			sAsm = "";
			sDesc = "";
		}
		else{
			sLastAsm = sAsm;
		}
		stderr.write(format!sFmt(sAsm, sMember, sBeg, sEnd, sDesc));
	}

	return 0;
}

/* ************************************************************************ */
/* Database Input */


/+ Get the table for a given instrument, model and packet ID, if it exits 
 +
 + Params:
 +   conn  = A postgresql connection
 +
 +   l0id  = A packet identifier (called APID CCSDS land)
 +
 +   model = A model ID, where 0 = determine by craft, 7 = sim and other values
 +           vary by instrument
 +
 +   platform = A platform Id in the range 0 to 3, where 1 = tracers leader and
 +              2 = tracers follower, 0 = bench and 3 = flatsat
 +   
 +   ttAfter = A TT2000 time for which the platform configuration is known
 +/
string getL0Table(ref Connection conn, ushort uPktId, char[3] aModel){
	QueryParams p;

	// Convert the model name to an ID in the range of 1-15
	p.sqlCommand = "select getl0table($1, $2);";
	p.argsVariadic(cast(int)uPktId, cast(string)aModel[]);

	try{
		immutable Answer tbl = conn.execParams(p); // If a table exists, if so return it...
		if(tbl[0][0].isNull) return [];
		return tbl[0][0].as!string;
	}
	catch(ResponseException){                     // if not return empty string
		stderr.writeln(format!"ERROR: No DB table exists for l0id=x%X, model=%s"(
			uPktId, cast(string) aModel[]
		));
		return [];
	}
}

/* ************************************************************************ */
/* Database Output */

private union IDIO {
	ulong u;
	char[8] c;   // Ignore vals 4..8, they are used for the packet ID
	ushort[4] s; // Ignore vals 0..2, they are used for the model
}

/++ Identifies a packet store, aka a table +/
public struct PktSrcId {
	// Saves both the model and the packet ID in one hashable item
	ulong _id = 0L;

	this(char[3] model, ushort id){
		IDIO b;
		b.c[0..3] = model[0..3];
		b.s[2]    = id;
		_id = b.u;
	}

	@property char[3] model() const {
		IDIO b;
		b.u = _id;
		return b.c[0..3];
	}

	@property void model(char[3] model){
		IDIO b;
		b.u = _id;
		b.c[0..3] = model[0..3];
		_id = b.u;
	}

	@property ushort pktId() const {
		IDIO b;
		b.u = _id;
		return b.s[2];
	}

	@property void pktId(ushort id){
		IDIO b;
		b.u = _id;
		b.s[2] = id;
		_id = b.u;
	}
}

/++ A potentially long running DB reader.
 +
 + The DB reader has two modes, realtime and not realtime.  
 + 
 + In regular mode it will initially issue a query for all data in range.
 + After reading out all data from a single query the .empty property will
 + be true.
 +
 + In real-time mode the reader will issue a query for all data in range.
 + Once the initial query has been read, the high-water mark for the ttCal
 + parameter will be saved.  A new query will be issued for any data
 + 1 nanosecond after the highwater mark up to the given end time.
 +
 + TODO: This reader has a bug in that IF a needed table is created After
 +       the program starts it will NOT detect the new addition.
 +/
struct Lv0DbReader
{

	Connection _cConn;  // connection is a class, uses reference semantics
	
	bool   _empty;
	L0Pkt!()  _row;     // The current output row
	bool   _wait;
	bool   _realTime;
	bool   _monotonic;  // Skip packets that aren't increasing in time
	long   _ttHighest;  // The highest time that has been returned
	long   _ttLimit;    // The highest time to return, stop querying if get this
	PktSrcId[16] _aSrc;
	ushort _validId;

	// zero points for pseudo-realtime output
	long _ttFirst;      // Units of TT2K (aka nanoseconds)
	MonoTime _mtFirst;  // System-ticks at first packet
	bool _hasTime0;     // Has the initial time zero been set?

	immutable Duration _durMinSleep = dur!"msecs"(100); // 1/10th second
	
	// Side effects: Can set empty
	void _issueQuery(long ttBeg, long ttEnd)
	{
		// For each inst, model and L0 Pkt ID get the proper table
		string[PktSrcId] mTbl;
		
		for(ushort i = 0; i < _validId; ++i){
			string sTbl = 	getL0Table(_cConn, _aSrc[i].pktId, _aSrc[i].model);
			if(sTbl.length > 0) 
				mTbl[ _aSrc[i] ] = sTbl;
		}

		// If there are no tables for the given request, just set empty
		if(mTbl.length == 0){
			_empty = true;
			return;	
		}

		// Given the tables, build the inner query.  Ignore the copy out part
		// the following code is ineffcient, should use a string builder but
		// this only runs every great now and then

		string[] aSubQueries;
		foreach(store; mTbl.byKey()){

			aSubQueries ~= format!
"(select '%s' as mtok, tt2k, segno, crc, packet from \"%s\" where tt2k >= %d and tt2k <= %d)"
			(store.model, mTbl[store], ttBeg, ttEnd);
		}

		string sQuery = aSubQueries.join("\nunion all\n");
		sQuery ~= " order by tt2k;";

		QueryParams p;
		p.sqlCommand = sQuery;  // TODO make this a params version

		//stderr.writefln("INFO:  Sending Query:\n%s", sQuery);
		infof("Sending:\n%s", sQuery);

		_cConn.sendQueryParams(p);
		_cConn.setSingleRowMode();
	}

	// Side effects: Can set empty
	void _setNotifications(){

		// For each inst, model and L0 pkt ID get the proper table
		string[PktSrcId] mTbl;
		ushort id;
		for(ushort i = 0; i < _validId; ++i){
			
			// TODO: Add platform lookup by date 

			string sTbl = 	getL0Table(_cConn, _aSrc[i].pktId, _aSrc[i].model);
			if(sTbl.length > 0){
				// trig_notify emits `notify "<schema>.<table>"`; L0 bulk tables
				// live in public, so listen on the schema-qualified channel.
				string sChan = format!`"public.%s"`(sTbl);
				infof(format!"listen %s;"(sChan));
				_cConn.exec(format!"listen %s;"(sChan));
			}
		}
	}

	// Listen on the postgres socket for readable information
	void _listen(){
		auto socket = _cConn.socket();
		auto set = new SocketSet;

		auto notify = _cConn.getNextNotify();

		while(notify is null){
			infof("Waiting for input on socket");
			if(!set.isSet(socket)) set.add(socket);
			size_t sockNum = socket.select(set, null, set, dur!"seconds"(58));
			if(sockNum > 0){
				_cConn.consumeInput();
				notify = _cConn.getNextNotify();
				infof(format!"Async notify of '%s' received from pid %d, info: '%s'"(
					notify.name(), notify.pid(), notify.extra()
				));
			}
		}
	}

	bool _setFront(){
		// Assumes query rows are tt2k, segno, crc, packet in THAT ORDER

		// for monotonic operations, we may have to skip packets
		bool bCont = true;
		while(bCont){

			immutable(Result) result = _cConn.getResult();
			if( result is null)
				return false;
		
			immutable(Answer) aTbl = result.getAnswer();
			if( aTbl.length == 0)
				return false;

			if( aTbl.length != 1){
				stderr.writefln("ERROR: More then one row returned!");
			}

			_row.mtok  = '\0';
			string sTmp = aTbl[0][0].as!(string);
			size_t n = (sTmp.length < 3) ? sTmp.length : 3;
			_row.mtok[0..n] = sTmp[0..n];

			_row.ttCal = aTbl[0][1].as!long;
			
			if(_row.ttCal > _ttHighest){ 
				_ttHighest = _row.ttCal;
				bCont = false;  // Always stop the loop if new highest row
			}
			else{
				if(_monotonic) continue; // New is not highest, if monotonic, try again.
				else bCont = false;
			}

			// Maybe hold up setting the front packet if in realtime mode
			if(_realTime){

				if(!_hasTime0){  // Initialize realtime system if needed
					_ttFirst = _row.ttCal;
					_mtFirst = MonoTime.currTime();
					_hasTime0 = true;
					//infof(format!"Monotonic setting is: %s"(_monotonic));
					//infof(format!"Packet time %s"(UNIT_TT2000.toTime(_row.ttCal).isoc(3)));
					//infof(format!"Right now %s"(_mtFirst));
				}
				else{
					Duration durExpect = dur!"nsecs"(_row.ttCal - _ttFirst);
					MonoTime mtNow  = MonoTime.currTime();
					Duration durElapsed = mtNow - _mtFirst;
					Duration durSleep = durExpect - durElapsed;

					if(durSleep > _durMinSleep){  // Sleep if over the minimum sleep time
						//infof("----------------------");
						//infof(format!"Packet time %s"(UNIT_TT2000.toTime(_row.ttCal).isoc(3)));
						//infof(format!"Right now %s"(mtNow));

						//infof(format!"Duration expected %s"(durExpect));
						//infof(format!"Duration ellapsed %s"(durElapsed));
						//infof(format!"Sleeping for      %s"(durSleep));
						Thread.sleep(durSleep);
					}
				}
			}

			if(!aTbl[0][2].isNull)
				_row.segno = aTbl[0][2].as!short;
			else
				_row.segno = NOT_SEGMENTED;

			if(!aTbl[0][3].isNull)
				_row.crc = aTbl[0][3].as!int;
			else
				_row.crc = -1;

			auto src = aTbl[0][4].as!PGbytea;
			src.copy(_row.pkt.data[]);
			//ushort id = _row.pkt.id;
			//_log.infof("Read ID 0x%03X", id);

		}

		return true;  // Front was set
	}

	void popFront(){
		if(_empty) return;

		// Get the next result, if it's null, this query is over, maybe we
		// start a new one.

		while(!_setFront()){
			if(_wait && ((_ttHighest+1) < _ttLimit )){
				_listen();
				_issueQuery(_ttHighest+1, _ttLimit);
			}
			else{
				_empty = true;
				return;
			}
		}
	}

	this(
		ref Connection pConn, char[3] aModel, const(ushort[]) pIds, 
		long ttBeg, long ttEnd, bool bWait = false, bool bRealTime = false, 
		bool bMonotonic = true
	){
		_cConn = pConn;
		_realTime = bRealTime;
		_wait = bWait;
		_monotonic = bMonotonic;
		_ttHighest = ttBeg;
		_ttLimit   = ttEnd;
		_hasTime0  = false;

		for(int i = 0; i < pIds.length; ++i){ 
			_aSrc[i].pktId = pIds[i];
			_aSrc[i].model = aModel;

			enforce( i < 16, "More than 16 table joins are not supported. Use "~
				"multiple connections and split the request into multiple streams."
			);
		}

		_validId = to!ushort(pIds.length);
		_empty = false;

		// If we're going to be realtime setup a listener, if there
		// are no tables that match our request, then
		if(_wait) _setNotifications();

		if(!_empty) _issueQuery(ttBeg, ttEnd);
		if(!_empty) popFront();
	}

	this(
		ref Connection pConn, const(PktSrcId[]) pIds, long ttBeg, long ttEnd, 
		bool bWait = false, bool bRealTime = false, bool bMonotonic = true
	){
		_cConn = pConn;
		_realTime = bRealTime;
		_wait = bWait;
		_monotonic = bMonotonic;
		_ttHighest = ttBeg;
		_ttLimit   = ttEnd;
		_hasTime0  = false;

		for(int i = 0; i < pIds.length; ++i){ 
			_aSrc[i].pktId = pIds[i].pktId;
			_aSrc[i].model = pIds[i].model;
			
			enforce( i < 16, "More than 16 table joins are not supported. Use "~
				"multiple connections and split the request into multiple streams."
			);
		}

		_validId = to!ushort(pIds.length);
		_empty = false;

		// If we're going to be realtime setup a listener, if there
		// are no tables that match our request, then
		if(_wait) _setNotifications();

		if(!_empty) _issueQuery(ttBeg, ttEnd);
		if(!_empty) popFront();		
	}

	@property ref L0Pkt!() front() return { return _row;}

	@property bool empty(){return _empty;}

}

/+ Return binary rows from one of the L0 tables +/

Lv0DbReader lv0DbReader(
	Connection conn, char[3] aModel, const(ushort[]) pL0Ids, 
	long ttBeg, long ttEnd, bool bWait, bool bRealTime, bool bMonotonic = true
){
	return Lv0DbReader(conn, aModel, pL0Ids, ttBeg, ttEnd, bWait, bRealTime, bMonotonic);
}

Lv0DbReader lv0DbReader(
	Connection conn, const(PktSrcId[]) pIds, long ttBeg, long ttEnd,
	bool bWait, bool bRealTime, bool bMonotonic = true
){
	return Lv0DbReader(conn, pIds, ttBeg, ttEnd, bWait, bRealTime, bMonotonic);
}

/++ The individual items returned by a table reader +/
struct TblRow {
	/++ A stack variable containing the name of the schema for the row +/
	char[32] schema;

	/++ A stack variable containing the name of the table in the schema +/
	char[32] table; 

	/++ A plot stream ID (L2 ID) for transmitting this row onward +/
	short l2id;

	/++ A stack based container that has a reference to a Answer class object +/
	Row row;
}

/* ************************************************************************* */

enum TimeFormat {Unknown=0, TT2K, J2000};


struct TimeQueryInfo {
	int nRowTag;      // Returned with rows for linkage to emitters
	string sQuery;
	string sTimeCol;
	TimeFormat timeformat;
	DasTime dtBeg;
	DasTime dtEnd;
}

/++ A pontentially long runing DB reader.
 +
 + The DB reader has two modes, real-time and not realtime
 +
 + In regular made it will issue a query for all data in range and then
 + after all are read, .empty is set.
 +
 + In real-time mode the reader never finishes.  Once the initial query
 + has been read, the high-water mark for whatever time column exists
 + will be saved and a new query will be issued for new data 1 nanosec after
 + the high-water mark. All tables in the query must have a time column for
 + or real-time processing requests will result in a error.
 +/
class RtDbReader
{
	Connection _pConn;  // connection is a class, use reference semantics

	bool _wait;         // Activates re-query mode
	bool _realtime;     // Slows responses in re-query mode to the real-time rate
	bool _empty;

	string _pAllTbl;    // The full set of tables to query, keep for real-time
	                    // opts where I get more data after it arrives.

	string _pNeedTbls;  // The tables I still need to query for this iteration
	                    // over all tables

	TblRow _curRow;     // The current row to transmit downstream

	this(
		TimeQueryInfo qi, ref Connection pConn, DasTime dtBeg, DasTime dtEnd, bool bWait = false, bool bRealTime = false 
	){

		
	}

	@property ref TblRow front() return { return _curRow; }

	@property bool empty(){return _empty; }

}
