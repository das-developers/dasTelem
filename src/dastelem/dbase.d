/+ Utilities for interacting with a das-telem postgres database +/

module dastelem.dbase;

import core.time:     dur;
import std.algorithm: all, canFind, copy, countUntil, canFind, map;
import std.array:     array, join;
import std.ascii:     isAlphaNum;
import std.bitmanip:  write;
import std.conv:      to;
import std.datetime:  Date, DateTime;
import std.exception: enforce;
import std.format:    format;
import std.json:      JSONValue, parseJSON;
import std.socket:    Socket, SocketSet;
import std.stdio:     stderr, stdout;
import std.string:    chompPrefix, representation, indexOf, split, strip, 
                      toLower, toUpper, tr;
import std.typecons:  Tuple, tuple;

import das2.log:      errorf, infof;

import dastelem.packet;

public import dpq2:  Answer, Array, as, asArray, Connection, ResponseException, 
                     PGbytea, QueryParams, Result, Row, rangify,
                     ConnectionException, Value;
//public import dpq2.connection: ConnectionException;

alias JsonValue = JSONValue;  // Just a style thing
alias parseJson = parseJSON; 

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

/* ************************************************************************ */
/* General Information */

/++ Ask the database for the stream types produced by an instrument 
 +/
string[] setsByInst(ref Connection conn, string sInst)
{
	QueryParams p;
	p.sqlCommand = "select distinct apid, dataset from chan_t where instrument = $1 order by apid;";
	p.argsVariadic(sInst.toUpper());

	string[] pRet = conn.execParams(p).rangify().map!(row => row[1].as!string).array;
	return pRet;
}

/++ Ask the database for the AppIDs defined for an instrument 
 +/
ushort[] apidsByInst(ref Connection conn, string sInst, string[] pStreams = [])
{
	QueryParams p;
	
	// Input validation
	foreach(sStream; pStreams){
		enforce(
			sStream.all!( c => (isAlphaNum(c) || c == '_')), 
			format!"Invalid data stream '%s'"(sStream)
		);
	}

	if(pStreams.length == 0){
		p.sqlCommand = "select distinct apid from chan_t where instrument = $1;";	
	}
	else{
		string sQuery = "select distinct apid from chan_t where instrument = $1 "~
		                "and ( dataset ~~* ";
		for(int i = 0; i < pStreams.length; ++i){
			if(i > 0)
				sQuery ~= " or dataset ~~*";
			sQuery ~= format!" '%%%s%%'"(pStreams[i]);
		}
		sQuery ~= ");";

		p.sqlCommand = sQuery;
	}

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

/++ Print APIDs for an instrument in a way that's useful for command line programs +/
int listApids(ref Connection pConn, string sInst){
	int nApids = 0;
	QueryParams p;

	stderr.write( format!("%s Packet IDs:\n")(sInst.toUpper()) );	

	p.sqlCommand = "select 'x'||to_hex(apid::int) as apid,label from apid_t where instrument = $1;";
	p.argsVariadic(sInst.toUpper());

	foreach(row; pConn.execParams(p).rangify()){
		stderr.write(format!("   %s: %s\n")(row[0].as!string, row[1].as!string));
		++nApids;
	}

	if(nApids == 0){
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

	p.sqlCommand = 
		"select mtoken, model, label, info from model_t "~
		"where instrument = $1 "~
		"order by model";
	p.argsVariadic(sInst.toUpper());
	
	foreach(row; pConn.execParams(p).rangify()){
		stderr.write(format!("   %s_%s:  MID %02d  LABEL %s  INFO %s\n")(
			sInst.toLower(), row[0].as!string, row[1].as!short, row[2].as!string,
			row[3].as!string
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

	p.sqlCommand = 
		"select host, from_tt2k(ttbeg), from_tt2k(ttend), cdpu, ace, aci, "~
		"efi, mag, msc, magic, notes "~
		"from assembly_t order by ttbeg;";

	immutable Answer aTbl = pConn.execParams(p);

	if(aTbl.length == 0){
		stderr.write("No insturment assemblies defined in the database\n");
		return 0;
	}

	enum sFmt = "%-8s  %11s  %12s  %5s  %5s  %5s  %5s  %5s  %5s  %5s  %s\n";

	stderr.writef(sFmt,
		"Name", "Valid After", "Valid Before", "CDPU", "ACE", "ACI", "EFI",
		"MAG", "MSC", "MAGIC", "Description"
	);
	stderr.writef(sFmt,
		"--------", "-----------", "------------", "-----", "-----", "-----", 
		"-----", "-----", "-----", "-----", "------------------------------"
	);

	foreach(row; aTbl.rangify()){
		string sBeg = "-";
		string sEnd = "-";
		DateTime dt;
		if(!row[1].isNull){
			dt = row[1].as!DateTime;
			sBeg = format!"%04d-%02d-%02d"(dt.year,dt.month,dt.day);
		}
		if(!row[2].isNull){
			dt = row[2].as!DateTime;
			sEnd = format!"%04d-%02d-%02d"(dt.year,dt.month,dt.day);
		}
		stderr.write(format!sFmt(
			row[0].as!string, sBeg, sEnd,
			row[3].isNull ? "-" : row[3].as!string,
			row[4].isNull ? "-" : row[4].as!string,
			row[5].isNull ? "-" : row[5].as!string,
			row[6].isNull ? "-" : row[6].as!string,
			row[7].isNull ? "-" : row[7].as!string,
			row[8].isNull ? "-" : row[8].as!string,
			row[9].isNull ? "-" : row[9].as!string,
			row[10].isNull ? "-" : row[10].as!string,
		));
	}

	return 0;
}

/* ************************************************************************ */
/* Database Input */


/+ Get the table for a given instrument, model and APID, if it exits 
 +
 + Params:
 +   conn  = A postgresql connection
 +
 +   apid  = A Tracers CCSDS APlication IDentifier
 +
 +   model = A model ID, where 0 = determine by craft, 7 = sim and other values
 +           vary by instrument
 +
 +   platform = A platform Id in the range 0 to 3, where 1 = tracers leader and
 +              2 = tracers follower, 0 = bench and 3 = flatsat
 +   
 +   ttAfter = A TT2000 time for which the platform configuration is known
 +/
string _getL0Table(ref Connection conn, ushort uAppId, char[3] aModel){
	QueryParams p;

	// Convert the model name to an ID in the range of 1-15
	p.sqlCommand = "select getl0table($1, $2);";
	p.argsVariadic(cast(int)uAppId, cast(string)aModel[]);

	try{
		immutable Answer tbl = conn.execParams(p); // If a table exists, if so return it...
		if(tbl[0][0].isNull) return [];
		return tbl[0][0].as!string;
	}
	catch(ResponseException){                     // if not return empty string
		stderr.writeln(format!"ERROR: No DB table exists for apid=x%X, model=%s"(
			uAppId, cast(string) aModel[]
		));
		return [];
	}
}

/* ************************************************************************ */
/* Database Output */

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
	L0Pkt  _row;        // The current output row, model is fixed
	bool   _realTime;
	bool   _monotonic;  // Skip packets that aren't increasing in time
	long   _ttHighest;  // The highest time that has been returned
	long   _ttLimit;    // The highest time to return, stop querying if get this
	ushort[16] _aApid;
	ushort _validApid;
	
	// Side effects: Can set empty
	void _issueQuery(long ttBeg, long ttEnd)
	{
		// For each inst, model and apid get the proper table
		string[ushort] mTbl;
		
		for(ushort i = 0; i < _validApid; ++i){
			ushort apid = _aApid[i];

			string sTbl = 	_getL0Table(_cConn, apid, _row.mtok);
			if(sTbl.length > 0) 
				mTbl[apid] = sTbl;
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
		foreach(apid; mTbl.byKey()){

			aSubQueries ~= format!
"(select tt2k, segno, crc, packet from \"%s\" where tt2k >= %d and tt2k <= %d)"
			(mTbl[apid], ttBeg, ttEnd);
		}

		string sQuery = aSubQueries.join("\nunion\n");
		sQuery ~= " order by tt2k;";

		QueryParams p;
		p.sqlCommand = sQuery;  // TODO make this a params version

		stderr.writefln("INFO:  Sending Query:\n%s", sQuery);
		
		//infof("Sending:\n%s", _query);

		_cConn.sendQueryParams(p);
		_cConn.setSingleRowMode();
	}

	// Side effects: Can set empty
	void _setNotifications(){

		// For each inst, model and apid get the proper table
		string[ushort] mTbl;
		ushort apid;
		for(ushort i = 0; i < _validApid; ++i){
			apid = _aApid[i];

			// TODO: Add platform lookup by date 

			string sTbl = 	_getL0Table(_cConn, apid, _row.mtok);
			if(sTbl.length > 0){
				_cConn.exec(format!"listen %s;"(sTbl));
			}
		}
	}

	// Listen on the postgres socket for readable information
	void _listen(){
		auto socket = _cConn.socket();
		auto set = new SocketSet;
		set.add(socket);

		auto notify = _cConn.getNextNotify();

		while(notify is null){
			size_t sockNum = socket.select(set, null, set, dur!"seconds"(10));
			if(sockNum > 0){
				_cConn.consumeInput();
				notify = _cConn.getNextNotify();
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

			_row.ttCal = aTbl[0][0].as!long;
			if(_row.ttCal > _ttHighest){ 
				_ttHighest = _row.ttCal;
				bCont = false;  // Always stop the loop if new highest row
			}
			else{
				if(_monotonic) continue; // New is not highest, if monotonic, try again.
				else bCont = false;
			}

			if(!aTbl[0][1].isNull)
				_row.segno = aTbl[0][1].as!short;
			else
				_row.segno = NOT_SEGMENTED;

			if(!aTbl[0][2].isNull)
				_row.crc = -1;
			else
				_row.crc = aTbl[0][2].as!int;

			auto src = aTbl[0][3].as!PGbytea;
			src.copy(_row.pkt.data[]);
			//ushort apid = _row.pkt.apid;
			//_log.infof("Read apid 0x%03X", apid);

		}

		return true;  // Front was set
	}

	void popFront(){
		if(_empty) return;

		// Get the next result, if it's null, this query is over, maybe we
		// start a new one.

		while(!_setFront()){
			if(_realTime && ((_ttHighest+1) < _ttLimit )){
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
		Connection cConn, char[3] aModel, const(ushort[]) pApid, 
		long ttBeg, long ttEnd, bool bRealTime = false, 
		bool bMonotonic = true
	){
		_cConn = cConn;
		_realTime = bRealTime;
		_monotonic = bMonotonic;
		_ttHighest = -946727959814622001L;  // 1970-01-01
		_ttLimit   = ttEnd;     

		for(int i = 0; i < pApid.length; ++i){ 
			_aApid[i] = pApid[i];
			if(i == 15) break;
		}

		_validApid = to!ushort(pApid.length);
		_row.mtok = aModel;
		_empty = false;

		// If we're going to be realtime setup a listener, if there
		// are no tables that match our request, then
		if(_realTime) _setNotifications();

		if(!_empty) _issueQuery(ttBeg, ttEnd);
		if(!_empty) popFront();
	}

	@property ref L0Pkt front() return { return _row;}

	@property bool empty(){return _empty;}

}

/+ Return binary rows from one of the L0 tables +/

Lv0DbReader lv0DbReader(
	Connection conn, char[3] aModel, const(ushort[]) pApid, 
	long ttBeg, long ttEnd, bool bRealTime, bool bMonotonic = true
){
	return Lv0DbReader(conn, aModel, pApid, ttBeg, ttEnd, bRealTime, bMonotonic);
}

/* ************************************************************************ */
/* Codec Configuration */

string[string] g_mDbToDasType;

private void _initValType(){
	g_mDbToDasType = [
		"b":"bool", "dt":"datetime", "dtr":"datetimeRange", "i":"int", 
		"ir":"intRange", "r":"real", "rr":"realRange", "s":"string"
	];
}

private JsonValue _mkProp(ref Row mRow, string sPrefix)
{
	string sTmp;
	string[string] mProp; // Build up the array
	foreach(sCol; ["pname", "ptype", "pval", "punits"]){
		switch(sCol){
		case "pname":
			sTmp = mRow[sCol].as!string;
			if(sPrefix.length > 0)
				mProp["name"] = format!"%s%s%s"(sPrefix, sTmp[0..1].toUpper(), sTmp[1..$]);
			else
				mProp["name"] = sTmp;
			break;
		case "ptype":
			sTmp = mRow[sCol].as!string;
			if(sTmp != "s")
				mProp["type"] = g_mDbToDasType[sTmp];
			break;
		case "pval":
			mProp["value"] = mRow[sCol].as!string;
			break;
		case "punits":
			sTmp = mRow[sCol].as!string;
			if(sTmp.length > 0)
				mProp[sCol[1..$]] = sTmp;
			break;
		default:  enforce(false, "Inrecognized DB Schema change"); break;
		}
	}
	return JsonValue(mProp);
}

private void _addProps(
	ref JsonValue jv, string sPrefix, ref immutable(Answer) mProps,
	string sDataset, string sParam
){
	if(g_mDbToDasType.length == 0)
		_initValType();

	foreach(mRow; mProps.rangify()){
		if((mRow["dataset"].as!string == sDataset)&&
			(mRow["param"].as!string == sParam))
			jv.array ~= _mkProp(mRow, sPrefix);
	}
}

private void _addProps(
	ref JsonValue jv, string sPrefix, ref Connection pConn, string sTable, 
	string[string] mWhere = null
){

	if(g_mDbToDasType.length == 0)
		_initValType();

	string[] pCols = ["pname", "ptype", "pval", "punits"];
	string sQuery;
	if(mWhere.length == 0){
		sQuery = format!("select %s from %s order by pname;")(
			pCols.join(", "), sTable
		);
	}
	else{
		sQuery = format!("select %s from %s where %s order by pname;")(
			pCols.join(", "), sTable, 
			mWhere.byKeyValue.map!(m => format!"%s = '%s'"(m.key, m.value)).join(" and ")
		);
	}
	
	//infof("Sending: %s", sQuery);
	foreach(mRow; pConn.exec(sQuery).rangify())
		jv.array ~= _mkProp(mRow, sPrefix);
	
}

// Convert an array of string postgresql data into a type json array
private JsonValue _pgAryToJv(T)(immutable(Value) pgVal)
	if(!is(T : bool))
{
	Array pIn = pgVal.asArray;
	T[] pOut;
	pOut.length = pIn.length;
	foreach(i; 0..pIn.length){
		pOut[i] = to!T( pIn[i].as!(string) );
	}
	return JsonValue(pOut);
}

private JsonValue _pgAryToJv(T)(immutable(Value) pgVal)
	if( is(T: bool))
{
	Array pIn = pgVal.asArray;
	T[] pOut;
	pOut.length = pIn.length;
	foreach(i; 0..pIn.length){
		string sVal = pIn[i].as!string;
		pOut[i] = ((sVal.length > 0) && "tT1".canFind(sVal[0]));
	}
	return JsonValue(pOut);
}

private JsonValue _mkParam(
	string sDataset, string sParam, string sPhysDim, ref immutable(Answer) mProps
){
	JsonValue jv = parseJson(format!`{"physDim":"%s", "properties":[], "vars":{}}`(sParam));
	_addProps(jv["properties"], "", mProps, sDataset, sParam);
	return jv;
}

//private JsonValue* getParam(ref JsonValue jvDs, string sParam){
//	return null;
//}

private bool _addVarChan(
	ref JsonValue jvDs, string sParam, string sUse, string sL0Id, ref JsonValue jvChan
){
	JsonValue* pJvParam = null;

	if(sParam in jvDs["coords"])
		pJvParam = &(jvDs["coords"][sParam]);
	else if (sParam in jvDs["data"])
		pJvParam = &(jvDs["data"][sParam]);
	else {
		errorf("No coordinate or data parameter named '%s' in the dataset", sParam);
		return false;
	}

	if(!(sUse in (*pJvParam)["vars"])){
		errorf("Variable '%s:%s' not defined.", sUse, sParam);
		return false;
	}

	JsonValue* pJvVar = &((*pJvParam)["vars"][sUse]);

	if(!("packet" in *pJvVar)){
		errorf("'packet' section not present in variable '%s:%s'", sParam, sUse);
		return false;
	}

	JsonValue* pJvPkt = &((*pJvVar)["packet"]);
	if(!("channels" in (*pJvPkt))){
		errorf(
			"'channels' dictionary missing from packet section of variable '%s:%s'",
			sParam, sUse
		);
		return false;
	}

	JsonValue* pJvChans = &((*pJvPkt)["channels"]);
		
	// This makes the assumption that one L0 packet supplies only one channel
	// per associated variable. (not that channels can supply cartesian vectors)
	pJvChans.object[sL0Id] = jvChan;

	//infof("My channel is %s", jvChan.toString());
	//infof("And they attach to %s", jvChans.toString());

	return true;
}
			
/++ Returns a Level 0 to Level 1 or Quicklook packet codec configured using
 + database tables and provided filters.
 +
 + The following tables are required: dataset_t, param_t, var_t, chan_t for 
 + Level 1 output.  cal_t is required for quicklook output.
 +
 + Params:
 +    rPkts - An input range suppling L0 packets.
 +    pConn - A postgresql connection object.
 +    sInst - The instrument for which data are desired.
 +    sModel - The model name of the instrument for which data are desired.
 +    pApid - If non-empty, drop any input packets that don't match this list of IDs.
 +    pSets - If non-empty, only stream data for the given datasets.
 +    pParams - If non-empty, only output parameters in this set.
 +    bCalib - If true, apply quicklook calibrations to the data on output.
 +
 + Returns:
 +    A JSONValue structure. If filter conditions eliminate all possible 
 +    data output, the isNull property of the returned structure will be true.
 +/
JsonValue codecConfig(ref Connection pConn, string sInst, string sModel, 
	const(ushort[]) pApid, string[] pSets, string[] pParams, bool bCalib, 
){

	string sINST = sInst.toUpper();

	// The inputs can be overly specified. Filtering by APID can automatically
	// eliminate some datasets, and filtering by properies can eliminate 
	// others.  Get the list of datasets left after all filters are applied
	string sQuery = "select distinct chan_t.dataset, dataset_t.seq from chan_t"~
	" left join dataset_t using (instrument, dataset)";

	string[] pWhere = [format!"chan_t.instrument = '%s'"(sINST)];
	if(pApid.length > 0) 
		pWhere ~= format!"chan_t.apid in (%s)"(
			pApid.map!(n => to!string(n)).join(", ")
		);
	if(pParams.length > 0)
		pWhere ~= format!"chan_t.param in ('%s')"(pParams.join("', '"));
	if(pSets.length > 0) 
		pWhere ~= format!"chan_t.dataset in ('%s')"(pSets.join("', '"));

	sQuery ~= format!" where %s order by dataset_t.seq;"(pWhere.join(" and "));

	string[] pDs;
	foreach(mRow; pConn.exec(sQuery).rangify()){
		pDs ~= mRow[0].as!string;
	}

	if(pDs.length == 0)	
		return JsonValue();

	// Looks like something can be read
	JsonValue jvConf = parseJson(format!(
		`{"properties":[{"name":"instrument", "value":"%s"}], "datasets":{}}`
	)(sINST));

	// Add Mission, Instrument and Model Properties
	_addProps(jvConf["properties"], "",      pConn, "prop_t");
	_addProps(jvConf["properties"], "inst",  pConn, "iprop_t", ["instrument":sINST]);
	_addProps(jvConf["properties"], "model", pConn, "mprop_t", 
		["instrument":sInst, "model":sModel]
	);

	// STAGE 1: Build all the datasets identified above
	sQuery = format!(
		"select instrument, dataset, l1id, qlid from dataset_t where "~
		"instrument = '%s' and dataset in ('%s') order by seq;"
	)(sINST, pDs.join("', '"));

	foreach(mDs; pConn.exec(sQuery).rangify()){
		string sDs = mDs["dataset"].as!string;

		JsonValue jvDs = parseJson(format!(
			`{"pktId":"%s","name":"%s", "properties":[], "data":{}, "coords":{}}}`
		)(bCalib ? mDs["qlid"].as!string : mDs["l1id"].as!string, sDs));		
		
		// Add any properties for the dataset
		_addProps(jvDs["properties"], "", pConn, "dprop_t", [
			"instrument":sINST, "dataset":sDs
		]);

		// Get all the parameter properties for this dataset
		QueryParams p;
		p.sqlCommand = "select dataset, param, pname, ptype, pval, punits from "~
			"pprop_t where instrument = $1 and dataset = $2;";
		p.argsVariadic(sINST, sDs);
		immutable(Answer) mPProps = pConn.execParams(p);


		// Get all the params and variables for this dataset
		p.sqlCommand = "select "~
		"instrument,dataset,param,pdim,use,coord,comps,cnames::text[] as cnames"~
		",datasrc,valtype,vardata::text[] as vardata,units,shape "~
		"from param_t left join var_t using (instrument,dataset,param) "~
		"where instrument = $1 and dataset = $2 order by seq,use;";
		p.argsVariadic(sINST, sDs);

		int[] pDsShape;

		foreach(mVarRow; pConn.execParams(p).rangify()){
			string sParam   = mVarRow["param"].as!string;
			string sPhysDim = mVarRow["pdim"].as!string;
			string sUse     = mVarRow["use"].as!string;

			JsonValue jvParam;
			if( mVarRow["coord"].as!bool == true){
				string sCoordKey;
				switch(sParam){
					case "x":
					case "y":
					case "z":
					case "r":   
					case "rho": 
					case "theta":
					case "phi":   sCoordKey = sParam; break;
					case "ρ":     sCoordKey = "rho"; break;
					case "θ":     sCoordKey = "theta"; break;
					case "φ":     sCoordKey = "phi"; break;
					default:  enforce(false, format!"Unknown coordinate: '%s'"(sParam));
				}

				if(!(sCoordKey in jvDs["coords"])){
					jvParam = _mkParam(sDs, sParam, sPhysDim, mPProps);
					jvDs["coords"][sCoordKey] = jvParam;
				}
				jvParam = jvDs["coords"][sCoordKey];
			}
			else{
				// Loop over data list and find this parameter, if it exists
				if(!(sParam in jvDs["data"])){
					jvParam = _mkParam(sDs, sParam, sPhysDim, mPProps);
					jvDs["data"][sParam] = jvParam;
				}
				jvParam = jvDs["data"][sParam];
			}

			// Similar items for vectors or scalars
			string sValType = mVarRow["valtype"].as!string;
			JsonValue jvVar = ["valType": sValType, "units":mVarRow["units"].as!string];
			
			int[] pShape = mVarRow["shape"].as!(int[]);
			jvVar["shape"] = pShape;
			if(pDsShape.length < pShape.length){
				pDsShape.length = pShape.length; // inits to 0
			}
			foreach(i; 0..pShape.length){
				if(pDsShape[i] == 0)
					pDsShape[i] = pShape[i];
				else
					enforce(
						(pShape[i] == 0)||(pShape[i] == pDsShape[i]),
						format!"Variable %s:%s shape %s does not match dataset %s shape %s"(
							sParam, sUse, pShape, sDs, pDsShape
						)
					);
			}

			// Handle the packet, sequence or values sub-element
			string sDataSrc = mVarRow["datasrc"].as!string;
			if(sDataSrc == "vals"){
				// Handle real, integer, string etc. differently;
				Value pData = mVarRow["vardata"];
				switch(sValType){
				case "int":  jvVar["values"] = _pgAryToJv!int(pData);    break;
				case "uint": jvVar["values"] = _pgAryToJv!uint(pData);   break;
				case "real": jvVar["values"] = _pgAryToJv!real(pData);   break;
				case "bool": jvVar["values"] = _pgAryToJv!bool(pData);   break;
				default:     jvVar["values"] = _pgAryToJv!string(pData); break;
				}
			}
			else if(sDataSrc == "seq"){
				Array pData = mVarRow["vardata"].asArray;
				string[] pStr = [pData[0].as!string, pData[1].as!string];
				switch(sValType){
				case "int":
					jvVar["sequence"] = ["minval":to!long(pStr[0]), "interval":to!long(pStr[1])
					];
					break;
				case "unit":
					jvVar["sequence"] = ["minval":to!ulong(pStr[0]), "interval":to!ulong(pStr[1])];
					break;
				case "real":
					jvVar["sequence"] = ["minval":to!double(pStr[0]), "interval":to!double(pStr[1])];
					break;
				default:
					enforce(false, format!"Unsupported valType for sequence '%s'"(sValType));
				}
			}
			else {
				int nItems = 1;
				if(pShape.length > 1) foreach(i; 1..pShape.length) nItems *= pShape[i];

				// Leave an empty hole where the channels will drop into a L0 PktId dictionary
				jvVar["packet"] = parseJson(format!`{"numItems":%d, "channels":{}}`(nItems));
			}

			// If this item is a vector add the component defintions
			if(mVarRow["comps"].as!short != 1){
				jvVar["varType"]  = "vector";
				jvVar["vecClass"] = "cartesian";

				foreach(i; 0..mVarRow["cnames"].asArray.length){
					string sComp = mVarRow["cnames"].asArray[i].as!string;
					if(i == 0)
						jvVar["components"] = [["name":sComp]];
					else
						jvVar["components"] ~= [["name":sComp]];
				}
			}
			else{
				jvVar["varType"] = "scalar";				
			}
			
			jvParam["vars"][sUse] = jvVar;
		}
	
		jvDs["shape"] = pDsShape;
		jvConf["datasets"][sDs] = jvDs;
	}
 
	// STAGE 2: Defined and attach decoders for each L0 packet ID of interest
	
	string[] pCols = [
		"subcom", "instrument", "dataset", "param", "use", "chan_t.apid", "items", 
		"bytes", "enc", "isseq", "start", "bits", "pad", "padevery", 
		"seqbeg::text[] as seqbeg", "seqinc::text[] as seqinc", 
		"subcom","subid","idstart", "idbits", "numids", "idpad", "idenc"
	];

	sQuery = format!("select \n"~
		"%s\n"~
		" from \n"~
		"   chan_t left join subcom_t using (subcom) where instrument = '%s'\n"~
		"   and dataset in ('%s')\n"
	)(pCols.join(", "), sINST, pDs.join("', '"));

	if(pParams.length > 0)
		sQuery ~= format!"   and param in ('%s')\n"(pParams.join("', '"));

	if(pApid.length > 0)
		sQuery ~= format!"   and chan_t.apid in (%s)\n"(
			pApid.map!(n => format!"x'%03X'::int"(n)).join(", ")
		);

	sQuery ~= "order by dataset,param,chan_t.apid;";
	QueryParams qpGetChans;
	qpGetChans.sqlCommand = sQuery;

	foreach(mChan; pConn.execParams(qpGetChans).rangify()){

		string sL0PktId = to!string(mChan["apid"].as!short);
		string sDs = mChan["dataset"].as!string;

		// Do the things that are the same for all channel types
		JsonValue jvChan = parseJson(format!(
			`{"level0Id":%s,"items":%d, "bytes":%d, "enc":"%s"}`)(sL0PktId, 
			mChan["items"].as!int, mChan["bytes"].as!short, mChan["enc"].as!string
		));

		// Handle sequence channels
		if(mChan["isseq"].as!bool){
			jvChan["seqbeg"] = mChan["seqbeg"].as!(string[]);
			jvChan["seqinc"] = mChan["seqbeg"].as!(string[]);
		}
		else{
			// Will at least be a commutated channel, may be a subcom channel
			jvChan["bits"] = mChan["bits"].as!short;
			foreach(i, s; ["start", "pad", "padevery"]){
				if(!(mChan[s].isNull))
					jvChan[s] = mChan[s].as!(int[]);
			}
			
			//Is subcom?
			if(!mChan["subcom"].isNull){
				jvChan["subid"] = mChan["subid"].as!(int[]);

				// Note on numids.  If numids == items, then we have to look up a
				// subid for each value instead of applying the same ID to all items.
				//
				// When the subcom ID is not the expected value, codec should emitt fill
				foreach(s; ["idstart","numids","idpad"])
					jvChan[s] = mChan[s].as!int;

				jvChan["idbits"]  = mChan["idbits"].as!short;
				jvChan["idenc"] = mChan["idenc"].as!string;
			}
		}

		// Now attach this channel to a variable
		string sParam = mChan["param"].as!string;
		string sUse = mChan["use"].as!string;
		enforce(
			_addVarChan(jvConf["datasets"][sDs], sParam, sUse, sL0PktId, jvChan),
			format!"Could not locate channels object for %s, %s, %s:%s"(
				sINST, sDs, sParam, sUse
		));

	}

	//return jvConf;

	// STAGE 3: Attach calibration data if this is quicklook.  
	//   Try for a model specific calibration if present, if not get a default
	//   version with model == null

	if(!bCalib)
		return jvConf;

	sQuery = format!(
		"select model, dataset, param, use, physdim, caltype, "~
		"caldata::text[][] as caldata, array_length(caldata, 1) as ncomp, "~
		"units, valtype, extsrc, extdate from cal_t where instrument = '%s'"
	)(sINST);
	if(sModel.length > 0)
		sQuery ~= format!" and ((model is null) or (model = '%s'))"(sModel);
	else
		sQuery ~= format!" and model is null";
	if(pParams.length > 0)
		sQuery ~= format!" and param in ('%s')\n"(pParams.join("', '"));
	sQuery ~= format!" and dataset in ('%s')\n"(pDs.join("', '")); 
	sQuery ~= " order by dataset, param;";
	QueryParams p;
	p.sqlCommand = sQuery;

	// Must query as strings in order to handle arrays of unknown dimensionality
	// (bummer), otherwise we have to cast the data as the right type in 
	// order to read it, but we don't know the type until we read it (catch22)

	foreach(mCal; pConn.execParams(p).rangify()){
		// Get the value which will recive the
		string sDs =    mCal["dataset"].as!string;
		string sParam = mCal["param"].as!string;
		string sUse =   mCal["use"].as!string;
		
		JsonValue* pParam;
		if(sParam in jvConf["datasets"][sDs]["data"])
			pParam = &(jvConf["datasets"][sDs]["data"][sParam]);
		else if(sParam in jvConf["datasets"][sDs]["coords"])
			pParam = &(jvConf["datasets"][sDs]["coords"][sParam]);
		else
			enforce(false, format!"Parameter %s not present in dataset %s"(sParam, sDs));

		// Calibration can change the physical dimension
		(*pParam)["physDim"] = mCal["physdim"].as!string;

		// Add properties for the calibration data source and when it was refereneced
		if(!mCal["extsrc"].isNull)
			(*pParam)["properties"].array ~= JsonValue([
				"name":"calDataSource", "value":mCal["extsrc"].as!string
			]);
		if(!mCal["extsrc"].isNull){
			string sCalDate = mCal["extdate"].as!Date.toISOExtString();
			(*pParam)["properties"].array ~= JsonValue([
				"name":"calDate", "type":"datetime", "value":sCalDate
			]);
		}

		// Get the cals map
		if(!("cals" in (*pParam))) 
			(*pParam)["cals"] = parseJson(`{}`);

		string sCalType = mCal["calType"].as!string;
		string sValType = mCal["valType"].as!string;
		(*pParam)["cals"][sUse] = [
			"units": mCal["units"].as!string, "valType": sValType,  "calType": sCalType
		];

		// Now create either a polynomial or map item for each component
		int nComps = mCal["ncomp"].as!int;

		// If this is a vector, we're going to need a component dictionary
		string[] pComp;
		if(nComps > 1){
			infof("Vector cal");
			JsonValue jvVarComps = (*pParam)["vars"][sUse]["components"];
			foreach(i; 0..jvVarComps.array.length)
				pComp ~= [jvVarComps[i]["name"].str];

			(*pParam)["cals"][sUse]["components"] = parseJson(format!`{%s}`(
				pComp.map!(s => format!`"%s":{}`(s) ).join(", ")
			));
		}

		string[][] pCalData = mCal["caldata"].as!(string[][]);
		foreach(i; 0..nComps){
			// What to attach it to
			JsonValue* pCal;
			if(nComps > 1)
				pCal = &((*pParam)["cals"][sUse]["components"][pComp[i]]);
			else
				pCal = &((*pParam)["cals"][sUse]);


			// Convert string calibration data into the right json type
			switch(sCalType){

			case "poly":   // Poly cals only work for real value outputs
				if(sValType != "real")
					enforce(false, format!(
						"Polynomial calibrations required real value outputs, not %s"
					)(sValType));
				(*pCal)["polynomial"] = pCalData[i].map!(s => to!double(s)).array;
				break; 

			case "map":   // map cals work for many types of outputs

				switch(sValType){
					case "real":
						(*pCal)["map"] = pCalData[i].map!(s => to!double(s)).array;
						break;
					case "int":
					case "unit":
						(*pCal)["map"] = pCalData[i].map!(s => to!int(s)).array;
						break;
					default:
						(*pCal)["map"] = pCalData[i];
				}
				break;

			default:
				enforce(false, format!"Unknown calibration type: %s"(sCalType));
			}
		}
	}

	return jvConf;
}

// Other builds for other codecs or for DasCodecs from other input data go here...



