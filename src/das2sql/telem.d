/+ Utilities for interacting with the Tracers Telemetry database +/

module tracers.l0.telemdb;

import core.time:     dur;
import std.algorithm: all, canFind, copy, countUntil, canFind, map;
import std.array:     array, join;
import std.ascii:     isAlphaNum;
import std.bitmanip:  write;
import std.conv:      to;
import std.datetime:  DateTime;
import std.exception: enforce;
import std.format:    format;
import std.socket:    Socket, SocketSet;
import std.stdio:     stderr, stdout;
import std.string:    chompPrefix, representation, indexOf, split, strip, 
                      toLower, toUpper, tr;
import std.typecons:  Tuple, tuple;

public import dpq2:  Answer, Connection, ResponseException, PGbytea,
                     QueryParams, Result, Row, as, rangify;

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

// TrInst + ModelId -> (sTok)

/++ Get a dictionary of all model tokens in the database
 +
 + Returns:
 +    An associative where each key is made up of:
 +       TrInst << 8 | ModelId
 +    and the values are the 
 +/
string[ushort] getModelToks(ref Connection pConn){

	string[ushort] mRet;

	string sQuery = 
		"select instrument, mid, mtoken from model_t order by insturment, mid;";

	foreach(row; pConn.exec(sQuery).rangify()){
		ubyte uInst = cast(ubyte) instByName(row[0].as!string);
		ubyte uMid  = row[1].as!ubyte;
		mRet[uInst << 8 | uMid] = row[2].as!string;
	}
	return mRet;
}

/++ Print instrument models in a way that's useful for command line programs +/

int listModels(ref Connection pConn, string sInst)
{
	QueryParams p;
	int nModels = 0;

	stderr.write(format!"%s Models:\n"(sInst.toUpper()));

	p.sqlCommand = 
		"select mtoken, mid, label, title from model_t "~
		"where instrument = $1 "~
		"order by mid";
	p.argsVariadic(sInst.toUpper());
	
	foreach(row; pConn.execParams(p).rangify()){
		stderr.write(format!("   %s_%s:  MID %02d  Name %s  Info %s\n")(
			sInst.toLower(), row[0].as!string, row[1].as!short, row[2].as!string,
			row[3].as!string
		));
		++nModels;
	}
	if(!nModels){
		stderr.write(format!(
			"ERROR: %s has no listed hardware models.")(sInst.toUpper())
		);
		return 6;
	}

	return 0;
}

/++ Print assemblies in a way that's useful for command line programs +/
int listAssemblies(ref Logger pLog, ref Connection pConn /* var name is nuts */)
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


/++ Assigning packets to tables.
 + 
 + Matches Assemblies to the platform bits in each packet to pick models numbers.
 + Each packet carries an APID and a platform ID.  These are used to route the packets
 +
 +   PlatFormID = packet.platform
 +   AppID      = packet.apid
 +
 + The basic idea is the assmebly gives the model ID via:
 +
 +   ModelID =  Assemblies[  PlatFormID   ].modelId( AppID )
 +
 + and the model ID can be used to get the table name via:
 +
 +   TableName = makeL0Table( AppID, ModelID )
 +
 + The PlatFormID 3 is special, it signals embedded platform numbers and the lookup
 + above is short circuited:
 +
 +   AppID = packet.apid
 +   ModelID = packet.model
 +
 + which is then used as before to get the tablename
 +
 +  TableName = makeL0Table( AppId, ModelId)
 +
 + The actual assemblies that map to the different platform IDs are set by the aAsm
 + table supplied to the constructor.  This is most commonly used for Assembly 0 to set
 + all model numbers via the command line, with the invocation of:
 +
 +   tracers.l0.block.pkReader()  with setAsmId = 0
 +
 + to squash whatever random platform ID was set by the hardware that day.
 +/

class PktRouter{
private:
	Logger _log;
	bool _embedded;
	Assembly _assem;
	bool _mkTables;
	string[uint] _mTbls;  // Keys are [model] [apid] or'ed together
	                      //          19 - 16 15 - 0 

	uint[] _pWarn;        // Track complaints: Values are platform << 16 | apid

public:
	this(ref Logger pLog, bool embedded, Assembly assem, bool mkTables){
		_assem = assem;
		_embedded = embedded;
		_log = pLog;
		_mkTables = mkTables;
	}

	/++ Maps input packet index values to database table strings. 
	 + 
	 + Packets with no home are assigned to the table '_drop'
	 +/
	ulong[][string] route(ref Connection pConn, GsePkt[] pPkts){

		ulong[][string] mTables;
		uint[] pBadKey;

		mTables["_drop"] = new ulong[0]; // dynamic, but empty, array
	
		foreach(iPkt, ref gse; pPkts){
		
			// Read embedded models, or look them up.  Embedded platforms
			// require platform to be 3.
			ubyte uModel;
			if(_embedded){
				uModel = gse.pkt.model;
				if(gse.pkt.platform != 3){
					mTables["_drop"] ~= iPkt;
					if(!_pWarn.canFind(gse.pkt.apid)){
						_log.error(format!(
							"Expected embedded platform ID of 3 for AppID 0x%03X data"
						)(gse.pkt.apid));

						_pWarn ~= (gse.pkt.platform << 16) | gse.pkt.apid;
					}
				}
			}
			else{
				// TODO: Assert for flight data that models are 0
				uModel = _assem.modelId(gse.pkt.apid);
			}

			// Model 0 is always invalid
			if(uModel == 0){
				mTables["_drop"] ~= iPkt;
				if(!_pWarn.canFind(gse.pkt.apid)){
					_log.error(format!(
						"Could not determine the model for AppID 0x%03X data"
					)(gse.pkt.apid));

					_pWarn ~= (gse.pkt.platform << 16) | gse.pkt.apid;
				}
			}

			// Get the table name if we haven't already
			uint uKey =  (uModel << 16) | gse.pkt.apid;
			if(pBadKey.canFind(uKey)){
				mTables["_drop"] ~= iPkt;
			}
			else{
				try{
					if(!(uKey in _mTbls)){
						QueryParams p;
						// Actually make new tables if requested, other wise just get names
						if(_mkTables){
							p.sqlCommand = "select makel0table($1, $2);";
						}
						else
							p.sqlCommand = "select l0table($1, $2);";
							
						p.argsVariadic(cast(int)gse.pkt.apid, cast(int)uModel);
						immutable Answer tbl = pConn.execParams(p);
						_mTbls[uKey] = tbl[0][0].as!string;

						if(_mkTables){
							_log.infof(
								"Created new table for APID x%03x, Model %02d: %s", 
								gse.pkt.apid, uModel, _mTbls[uKey]
							);
						}
					}

					// Add packet index under the correct table name
					string sTableName = _mTbls[uKey];
					mTables[sTableName] ~= iPkt;
				}
				catch(ResponseException ex){
					_log.error(ex.msg);
					mTables["_drop"] ~= iPkt;
					pBadKey ~= uKey;
				}
			}
		}

		return mTables;
	}
}

/+ Format a single row of an L0 telemetry table in PG binary format.
 +
 + Returns:
 +    A non-empty byte slice if the packet could be successfully parsed, an
 +    An empty byte slice if problems arose.
 +/

ubyte[] _formatRow(Logger log, ubyte[] pRowBuf, ref GsePkt gse)
{

	// Row items are: tt2k, segno, source, crc, packet (so 5)
	enum NUM_FIELDS = 5;
	try{

		size_t iOffset = 0;
		pRowBuf[].write!(short, BE)(NUM_FIELDS, &iOffset);  // 5 fields

		pRowBuf[].write!(int,   BE)(long.sizeof, &iOffset);  // tt2k
		pRowBuf[].write!(long,  BE)(gse.ttCal, &iOffset);

		if(gse.segno > NOT_SEGMENTED){    // ... and remember how to find basetime
			pRowBuf[].write!(int,BE)(short.sizeof, &iOffset);
			pRowBuf[].write!(short,BE)(gse.segno, &iOffset);
		}
		else{
			pRowBuf[].write!(int,BE)(-1, &iOffset);
		}

		// upto 48 bytes of source file name
		ubyte[] src = gse.source.representation;
		int iNull = to!int(src.countUntil(0));
		if((iNull < 0)||(iNull > 48)) iNull = 48;
		src.length = iNull;

		pRowBuf[].write!(int,BE)(iNull, &iOffset);
		pRowBuf[iOffset..iOffset + iNull] = src;
		iOffset += iNull;
		
		int nCrc;
		if(gse.hasCrc) nCrc = gse.expectCrc;
		else           nCrc = gse.crc();
		pRowBuf[].write!(int,   BE)(int.sizeof, &iOffset);    // CRC
		pRowBuf[].write!(int,  BE)(nCrc, &iOffset);

		ubyte[] data = gse.pkt.bytes;
		pRowBuf[].write!(int,   BE)(cast(int)(data.length), &iOffset);

		pRowBuf[iOffset..iOffset + data.length] = data;
		iOffset += data.length;

		ubyte[] aValid = pRowBuf[0..iOffset];
		return aValid;
	}
	catch(PktDataException e){
		log.errorf("Dropping packet because: %s", e.msg);
		return [];
	}
}

// Copy in packets.  For unsegmented packets this is just an atomic
// operation.  For segmented packets, the segment numbers must be 
// calculated first.
// Returns:  The number copied in and then the number dropped

Tuple!(size_t, size_t) _copyInPkts(
	Logger log, ref Connection conn, GsePkt[] pPkts, PktRouter pRouter
){
	
	// max buffer size is:
	//
	//    19 bytes for header +                            19
	//     2 bytes for num of fields (5) +                  2
	//     4 bytes for length + 8 bytes for tt2k +         12
	//     4 bytes for length + 2 bytes for segno +         6
	//     4 bytes for length + X bytes for source +        5 - 52
	//     4 bytes for length + 4 bytes for crc             6
	//     4 bytes for length + PKT_MAX bytes for packet +  4 + PKT_MAX
	//
	//  101 + PKT_MAX  (round off to 112 extra bytes)
	//  
	ubyte [MAX_PKT_SZ + 112] aRowBuf;

	aRowBuf[11..20] = 0x00;

	if(pPkts.length == 0) return tuple(0uL,0uL);
	ulong[][string] mTblToPkts = pRouter.route(conn, pPkts);

	// Okay all our tables now exist, for each key in mTblToPkts do a copy in.
	// If that fails, fall back to an insert or update

	ubyte[19] aHdr;
	//                P    G    C    O    P    Y   \n  255   \r   \n   \0
	aHdr[0..11] = [0x50,0x47,0x43,0x4F,0x50,0x59,0x0A,0xFF,0x0D,0x0A,0x00];
	aHdr[11..19] = 0x00;
	ubyte[2] aFooter;
	aFooter[].write!(short, BE)(-1, 0);

	size_t uDropped = 0;
	size_t uTotalSent = 0;

	foreach(sTable; mTblToPkts.byKey())  // For each table
	{
		if(sTable == "_drop"){
			uDropped += mTblToPkts[sTable].length;
			continue;
		}

		try{
			size_t uTblPkts = 0;
			// The fast path
			string sQuery = format!(
				"COPY %s (tt2k, segno, source, crc, packet) FROM STDIN WITH (FORMAT binary)"
			)(sTable);
			stderr.writeln(sQuery);
			conn.exec(sQuery);

			conn.putCopyData(aHdr);          // Send the header
			//aHdr[].copy(stdout.lockingBinaryWriter);

			foreach(i; mTblToPkts[sTable]){ // Send the tuples that match this table
				ubyte[] aRow = _formatRow(log, aRowBuf, pPkts[i]);
				if(aRow.length > 0){
					conn.putCopyData(aRow);
					//aRow.copy(stdout.lockingBinaryWriter);
					++uTblPkts;
				}
			}

			conn.putCopyData(aFooter);     // Send the footer
			//aFooter[].copy(stdout.lockingBinaryWriter);
			conn.putCopyEnd();             // I'm done
			uTotalSent += uTblPkts;
		}
		catch(ResponseException e)
		{
			// The slow path
			log.infof(
				"Fast binary copy failed:\n   %s\n   Falling back to slower serial insert", 
				e.msg[6..$].strip().tr("\n"," ")
			);
			
			size_t uTblPkts = 0;

			QueryParams p;
			p.sqlCommand = format!(
				"insert into %s (tt2k, segno, source, crc, packet) "~
				"values ($1, $2, $3, $4, $5) on conflict(tt2k) do update set "~
				"segno = EXCLUDED.segno, source = EXCLUDED.source,"~
				"crc = EXCLUDED.crc, packet = EXCLUDED.packet;"
			)(sTable);

			foreach(i; mTblToPkts[sTable]){ // send all packets that match this table
				
				long tt2k = pPkts[i].ttCal;
				int iNull = to!int(pPkts[i].source[].countUntil('\0'));
				if(iNull < 0) iNull = 48;
				string sSource = cast(immutable)(pPkts[i].source[0 .. iNull]);
				int nCrc;
				if(pPkts[i].hasCrc)
					nCrc = pPkts[i].expectCrc;
				else
					nCrc = pPkts[i].crc(); // Calculated it at this point if non existant
				try{
					p.argsVariadic(
						pPkts[i].ttCal, pPkts[i].segno, sSource, nCrc, 
						pPkts[i].pkt.bytes.idup
					);
					conn.execParams(p);
					++uTblPkts;
				}
				catch(PktDataException e){
					log.errorf("Dropping packet because: %s", e.msg);
				}
			}
			uTotalSent += uTblPkts;
			
			break;
		}
	}
	return tuple(uTotalSent, uDropped);
}

/++ Use postgresql binary copy-in to upload many packets at a time
 + 
 + WARNING: This function temporarily reads the entire given packet range
 +   into RAM.  To limit memory usage use the .chunks range algorithm
 +   on any given packet source.
 +
 + Params:
 +   rrPkts  = A range of ranges of GsePkt structures
 +
 +   conn    = The database connection object reference
 +
 +   bEmbedded = Assume the correct platform and models in the stream. This
 +          This is almost never the case unless tis_10file_fix or similar
 +          has been run on the data.
 +
 +   assem   = Model assignments to use instead of embedded values
 +
 +   uReserve = The size of the packet buffer (measure in packets) allocated
 +              on the heap for faster processing.
 +
 + Returns: A tuple of the number of packets copied into the database and the
 +   number dropped.
 +/
Tuple!(size_t, size_t) batchCopyIn(RoRoP)(
	RoRoP rrPkts, ref Logger log, ref Connection conn, bool bEmbedded,
	Assembly assem, size_t uReserve
)
	//if(isInputRange!RoRoP && is(ElementType!(ElementType!RoRoP) == CcsdsPkt))
{

	GsePkt[] pPkts;      // A dynamic packet array with pre-allocated memory
	pPkts.reserve(uReserve);

	// Get a list of tables to use based off the platform, apid & packet time
	PktRouter pRouter = new PktRouter(log, bEmbedded, assem, true);

	size_t uInserted = 0, uDropped = 0;
	foreach(rPkts; rrPkts){
		pPkts.length = 0;

		foreach(pkt; rPkts)
			pPkts ~= [pkt];
		
		auto tOneIter = _copyInPkts(log, conn, pPkts, pRouter);
		uInserted += tOneIter[0];
		uDropped  += tOneIter[1];
	}

	return tuple(uInserted, uDropped);
}


/++ Dry-run of batchCopyIn(), doesn't call insert, just reports to stdout +/
Tuple!(size_t, size_t) batchDryRun(RoRoP)(
	RoRoP rrPkts, ref Logger log, ref Connection conn, bool bEmbedded, 
	Assembly assem, size_t uReserve
){
	GsePkt[] pPkts;      // A dynamic packet array with pre-allocated memory
	pPkts.reserve(uReserve);

	// Get a list of tables to use based off the platform, apid & packet time
	PktRouter pRouter = new PktRouter(log, bEmbedded, assem, false);

	size_t uToSend = 0, uToDrop = 0;
	foreach(rPkts; rrPkts){
		pPkts.length = 0;

		foreach(pkt; rPkts)
			pPkts ~= [pkt];
		
		ulong[][string] mTblToPkts = pRouter.route(conn, pPkts);

		foreach(sTable; mTblToPkts.byKey())  // For each table
		{
			if(sTable == "_drop"){
				uToDrop += mTblToPkts[sTable].length;
				continue;
			}

			log.info(format!"%s <-- Would have copied in %d packets"(
				sTable, mTblToPkts[sTable].length
			));
			uToSend += mTblToPkts[sTable].length;
		}
	}

	return tuple(uToSend, uToDrop);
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
struct L0DbReader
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
	
	Logger _log;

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
		//Logger log = new CleanLogger(stderr);
		//log.infof("Sending:\n%s", _query);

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

		//_log = new CleanLogger(stderr);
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

L0DbReader l0DbReader(
	Connection conn, char[3] aModel, const(ushort[]) pApid, 
	long ttBeg, long ttEnd, bool bRealTime, bool bMonotonic = true
){
	return L0DbReader(conn, aModel, pApid, ttBeg, ttEnd, bRealTime, bMonotonic);
}
