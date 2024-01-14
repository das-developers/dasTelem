/++ General L0 packet tools +/

module dastelem.packet;

import core.stdc.string: strlen;

import std.algorithm: countUntil, map;
import std.array:     array;
import std.bitmanip:  read;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.range:     ElementType, isInputRange;
import std.stdio:     File, stderr;
import std.string:    split, startsWith, strip, toLower;
import std.system:    Endian;
import std.traits:    EnumMembers, hasMember;

import das2.log:      warnf;
import das2.units:    UNIT_T1970, UNIT_TT2000;
import das2.time:     DasTime;


alias BE = Endian.bigEndian;
alias LE = Endian.littleEndian;

// TODO: Use the -J (string import) option to read these in at compile
//       time after reading the DB.

//enum size_t MAX_PKT_SZ = 8192; // Needs to be large enough to hold the biggest
//                               // segmented packet. 

enum size_t MAX_USEG_SZ = 32768; // Needs to be large enough to hold a the biggest
                                 // unsegmented packet.

/+ Translate a slice of a $(D ubyte)s into a binary value
 +
 + Params:
 +   T     = The integral type to convert the first $(D T.sizeof) bytes to.
 +   slice = An input range. Buffer slices are input ranges
 + 
 +/
auto readAs(T, Endian endianness = Endian.bigEndian, R)(R slice)
{
	return slice.read!(T, endianness);
}

/* ************************************************************************ */
/* Duck Type iterface used for higher level code */

/++ Expectations on input L0Pkt elements +/
enum isUsableL0Pkt(T) = hasMember!(T, "id")&&hasMember!(T,"buffer")&&
	hasMember!(T, "valid")&&hasMember!(T,"bytes")&&hasMember!(T, "maxBytes")&&
	hasMember!(T, "header")&&hasMember!(T, "data")&&hasMember!(T, "sclk")&&
	hasMember!(T, "modelName")&&hasMember!(T, "segState")&&hasMember!(T, "segNone")&&
	hasMember!(T, "segFirst")&&hasMember!(T, "segCont")&&hasMember!(T, "segLast")&&
	hasMember!(T, "expectCkSum")&&hasMember!(T, "checkSum")&&hasMember!(T, "hasTt2k")&&
	hasMember!(T, "ttScet")&&hasMember!(T, "utc");


/* ************************************************************************ */
/* Level 0 input and output atomic data units (packets) */

enum NOT_SEGMENTED = -1;  // Used for unsegmented data, same as .segNone()
                          // BUT stored in the DB instead of the packet data

/+ A level 0 packet along with minor output metadata +/
struct L0Pkt(size_t max_pkt_sz = MAX_USEG_SZ)
{
	long     ttCal;     // The calibrated time, may differ from packet time
	short    segno;     // The segment number, must subtract from ttCal *if* > 0
	                    // Unsegmented data has a segno of NOT_SEGMENTED (-1)
	char[3]  mtok;      // Taken from the table name
	ubyte    mid;       // Model ID to write into packet on copy out *if* desired
	int      crc;       // -1 if no CRC, positive or zero otherwise
	int      origBytes; // If the packet has been decompressed
	CcsdsPkt!max_pkt_sz pkt;   // The bytes you came here for

	// Get the ID
	@property int id(){ return pkt.id;}

	// Get the backing buffer
	@property ubyte[] buffer(){ return pkt.data[]; }

	// Get buffer limits
	@property size_t maxBytes(){ return max_pkt_sz;}

	// Get bulk bytes
	@property ubyte[] bytes(){  return pkt.bytes(); }
	@property ubyte[] header(){ return pkt.data[0 .. pkt.hdrLen()]; }
	@property ubyte[] data(){   return pkt.data[pkt.hdrLen() .. pkt.valid()]; }
	
	// Set the number of valid bytes in the backing buffer
	@property size_t valid(){   return pkt.valid; }
	@property void valid(size_t uVal){ pkt.valid(uVal); }


	// 0-space properties added for compatability with automatic instrument
	// data converters
	@property string sclk(){      return format!"%d:%06d"(pkt.unixTime, pkt.microSec);}
	@property string modelName(){ return cast(string)mtok; }
	@property string instName(){  return "unk"; }

	// Segmentation questions, follows CCSDS
	@property bool segNone(){  return pkt.group == SegState.None; }
	@property bool segFirst(){ return pkt.group == SegState.First;}
	@property bool segCont(){  return pkt.group == SegState.Cont; }
	@property bool segLast(){  return pkt.group == SegState.Last; }
	void segState(SegState ss){ pkt.group = ss; }

	// Checking packet contents
	@property int expectCkSum(){return crc; }
	int checkSum(){ return 0; }

	// Converting to UTC?
	@property bool hasTt2k(){ return true; }
	@property long ttScet(){  return segno > 0 ? ttCal - segno : ttCal; }

	// Converting to UTC, expected to be expensive, only used if hasTt2k is false
	string utc(){
		DasTime dt = UNIT_TT2000.toTime(ttCal);
		return dt.isoc(6);
	}
}


/* ************************************************************************ */

/+ Provide one line summaries about packets +/
struct PktInfo(R)
	if(isInputRange!R && isUsableL0Pkt(ElementType!R) )
{

	alias L0PKT = ElementType!R;

	string _info;
	R _packets;
	int _count;
	string[ushort] _models;
	size_t _prnBytes; // number of data bytes to display
	char[MAX_USEG_SZ*3] _hex; // decoding for hex values

	string _chars = "0123456789ABCDEF";

	this(R packets, size_t prn_data = 0){
		_packets = packets;
		_count = 0;
		_prnBytes = prn_data;
		_models   = models;
		if(!_packets.empty){
			++_count;
			setInfo(_packets.front);
		}
	}

	@property string front(){ return _info; }
	@property empty(){ return _packets.empty; }

	void popFront(){
		_packets.popFront();
		++_count;
		setInfo(_packets.front);
	}
		
	void setInfo(L0PKT gse){

		string sInst;
		if(uKey in _models)
			sInst = format!"%s-%s"(gse.pkt.instName, _models[uKey]);
		else
			sInst = format!"%s-m%02d"(gse.pkt.instName, gse.pkt.model);

		string sGroup;
		switch(gse.pkt.group){
		case SegState.Cont:  sGroup = format!"-C%02d-"(gse.segno); break;
		case SegState.First: sGroup = "|B00>"; break;
		case SegState.Last:  sGroup = format!"<E%02d|"(gse.segno); break;
		case SegState.None:  sGroup = "noseg"; break; 
		default:
			enforce(false);
		}

		char[] sSource = gse.source[0 .. strlen(gse.source.ptr)];

		string sCrc;
		if(gse.hasCrc){
			ushort uCurCrc = gse.crc();
			if(uCurCrc != gse.expectCrc)
				sCrc = format!"CRC:%04x(%04x!)"(uCurCrc, gse.expectCrc);
			else
				sCrc = format!"CRC:%04x(ok)"(uCurCrc);
		}
		else{
			sCrc = "CRC:n/a";
		}

		if(_prnBytes == 0){
			_info = format!(
				"%7d %s| %s %-9s x%03X SQ:%05d %s SCLK:%10d:%06d SCET:%s Sz:%04d %s\n"
			)( 
				_count, sSource, gse.pkt.platName, sInst, gse.pkt.id,
				gse.pkt.sequence, sGroup, gse.pkt.unixTime, gse.pkt.microSec,
				gse.utc(), gse.pkt.valid, sCrc
			);
		}
		else{
			assert(gse.pkt.valid >= gse.pkt.hdrLen);

			size_t uPrnBytes = (_prnBytes > (gse.pkt.valid - gse.pkt.hdrLen)) ? 
				(gse.pkt.valid-gse.pkt.hdrLen) : _prnBytes ;

			for(int u = 0; u < uPrnBytes; ++u){
				_hex[u*3]   = _chars[ (gse.pkt.data[gse.pkt.hdrLen + u] >> 4)&0xF ];
				_hex[u*3+1] = _chars[ (gse.pkt.data[gse.pkt.hdrLen + u])     &0xF ];
				_hex[u*3+2] = ' ';
			}

			_info = format!(
			"%7d %s| %s %-rs x%03X SQ:%05d %s SCLK:%10d:%06d SCET:%s SZ:%04d %s| PL: %s...\n"
			)( 
				_count, sSource, gse.pkt.platName, sInst, gse.pkt.id,
				gse.pkt.sequence, sGroup, gse.pkt.unixTime, gse.pkt.microSec,
				gse.utc(), gse.pkt.valid, sCrc, _hex[0..uPrnBytes*3]
			);
		}
	}
}

/++ print info about each packet that goes by interpreting model IDs if
 + any are embedded
 +/
PktInfo!R pktInfo(R)(R packets, string[ushort] models, size_t prn_data = 0){
	return PktInfo!R(packets, models, prn_data);
}

/* ************************************************************************ */

/+ Amount added to GSEOS packets with times less then 2010-01-01T00:00:00 UTC +/
enum int GSEOS_OFFSET = 1262304000;

enum ubyte[4] ITF_SYNC = [0xc8, 0x30, 0xfa, 0xfe];

/+ This is a keep alive pkt id, just drop it when your read it 
 + TODO: generalize this with an ID drop list in the DB
 +/
enum ushort KEEP_ALIVE_APID = 0x180;

/+ Something is wrong with the packet data +/
class PktDataException : Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) pure @safe
    {
        super(msg, file, line);
    }
}

enum long TT2K_2093 = 2951350269184000000; // a 90th birthday

/+ Convert a single unix time to TT2000.
 + 
 + This function only works for positive unix times.  Points before 1970-01-01
 + are not handled.
 +/
long unixTott2k(int unix_sec, int micro_sec)
{
	// Desending order offset times.  Mapping between unix time and TT2000
	// proceeds at constant rate of 1e9 to 1 after each leap second.  The
	// Each line in the chart below represents the instant in time *after*
	// each leap second.  Prior to 1972-01-01 the rate of UNIX ticks to
	// TT2000 ticks is not 1e9, but some other value that I don't know.
	
	enum int nOffsets = 29;
	const long[2][nOffsets] offsets = [
		[ 1483228800L ,  536500869184000000L ], // 2017-01-01    0 
		[ 1435708800L ,  488980868184000000L ], // 2015-07-01    1
		[ 1341100800L ,  394372867184000000L ], // 2012-07-01    2
		[ 1230768000L ,  284040066184000000L ], // 2009-01-01    3
		[ 1136073600L ,  189345665184000000L ], // 2006-01-01    4
		[  915148800L ,  -31579135816000000L ], // 1999-01-01    5
		[  867715200L ,  -79012736816000000L ], // 1997-07-01    6
		[  820454400L , -126273537816000000L ], // 1996-01-01    7
		[  773020800L , -173707138816000000L ], // 1994-07-01    8
		[  741484800L , -205243139816000000L ], // 1993-07-01    9
		[  709948800L , -236779140816000000L ], // 1992-07-01   10
		[  662688000L , -284039941816000000L ], // 1991-01-01   11
		[  631152000L , -315575942816000000L ], // 1990-01-01   12
		[  567993600L , -378734343816000000L ], // 1988-01-01   13
		[  489024000L , -457703944816000000L ], // 1985-07-01   14
		[  425865600L , -520862345816000000L ], // 1983-07-01   15
		[  394329600L , -552398346816000000L ], // 1982-07-01   16
		[  362793600L , -583934347816000000L ], // 1981-07-01   17
		[  315532800L , -631195148816000000L ], // 1980-01-01   18
		[  283996800L , -662731149816000000L ], // 1979-01-01   19
		[  252460800L , -694267150816000000L ], // 1978-01-01   20
		[  220924800L , -725803151816000000L ], // 1977-01-01   21
		[  189302400L , -757425552816000000L ], // 1976-01-01   22
		[  157766400L , -788961553816000000L ], // 1975-01-01   23
		[  126230400L , -820497554816000000L ], // 1974-01-01   24
		[   94694400L , -852033555816000000L ], // 1973-01-01   25
		[   78796800L , -867931156816000000L ], // 1972-07-01   26
		[   63072000L , -883655957816000000L ], // 1972-01-01   27
		// Mapping is not linear for dates below Jan. 1st, 1972. The actual 
		// mapping is:
		//[          0L , -946727959814622001L ] // 1970-01-01   28
		// but we want a constant slope of 1e9, so using this value instead:
		[          0L , -946727958816000000L ] // 1970-01-01    28
	];

	int i;
	for(i = 0; i < nOffsets; ++i)
		if(unix_sec >= offsets[i][0]) break;

	long tt2k;
	if( i >= nOffsets ){
		// Handle negative times, since I guess that's a thing for really bad packets
		assert(unix_sec <= 0, "Time handling logic error");

		// Leap seconds weren't a thing before 1970, use whole unix time
		tt2k = unix_sec*1_000_000_000L + offsets[nOffsets-1][1];
	}
	else{
		tt2k = (unix_sec - offsets[i][0])*1_000_000_000L + offsets[i][1];
	}

	tt2k += micro_sec * 1000;
	return tt2k;
}

unittest {
	import std.stdio;

	// Check that the 2016-12-31T23:59:60 leap second is skipped, unixtime
	// can't actually represent a leap second, so check differences
	long ttPreLeap  = unixTott2k(1483228799, 0);
	long ttPostLeap = unixTott2k(1483228800, 0);
	writeln(ttPreLeap, "  ", ttPostLeap, "  ", ttPostLeap - ttPreLeap);
	enforce(ttPostLeap - ttPreLeap == 2_000_000_000, "Leap second not skipped");

}

/* ************************************************************************ */
/* Segmented Packets */

enum SegState:ubyte {Cont = 0, First = 1, Last = 2, None = 3};


// ///////////////////////////////////////////////////////////////////////// //
//                                                                           //
//                          To Be Deprecated                                 //
//                                                                           //
// ///////////////////////////////////////////////////////////////////////// //


/* ************************************************************************ */

/+ Holds data for a single CCSDS packet, but is customized to a single mission
 + A general system will remove the need for the code below over time...
 + 
 +
 + TIS packets are length constrained to 8K.  Thus this structure has a 
 + constant 8K data buffer.  Because of this a single packet structure can be
 + used over and over for various inputs in order to avoid dynamic memory 
 + alloctation and it's associated performance costs.
 +
 + All packets start with these 14 bytes
 +
 +                Bit order
 +
 + Transmission   |0|1|2|3|4|5|6|7|0|1|2|3|4|5|6|7|0|1|2|3|4|5|6|7|0|1|2|3|4|5|6|7|
 +                |               |               |               |               |
 + In Memory      |7|6|5|4|3|2|1|0|7|6|5|4|3|2|1|0|7|6|5|4|3|2|1|0|7|6|5|4|3|2|1|0|
 +                |               |               |               |               |
 + Bytes   Bits   |               |               |               |               |
 +                +---------------+---------------+---------------+---------------+
 +  0- 3   0- 31  | Ver |T|S|      App ID         | GF|       Sequence Count      |
 +                +---------------+---------------+---------------+---------------+
 +  4- 7  32- 63  |    Packet Length              |     UNIX Time part 1          |
 +                +---------------+---------------+---------------+---------------+
 +  8-11  64- 95  |   UNIX Time part 2            |     Micro Seconds             |
 +                +---------------+---------------+---------------+---------------+
 + 12-13          |    Micro Secs |0 0| model |SC |
 +                +---------------+---------------+
 +/
struct CcsdsPkt(size_t max_pkt_sz = MAX_USEG_SZ) 
	if(max_pkt_sz < (65536+8))
{
	ubyte[max_pkt_sz] data;

	/+ Get the number of bytes in the CCSDS primary + secondary headers.
	 + This is a fixed value for the mission
	 +/
	@property size_t hdrLen(){
		return 14;
	}

	/+ The number of valid bytes in the packet.  
	 + The index of the last vaild byte is this number minus 1.
	 +/
	@property size_t valid(){
		ushort us = data[4..6].readAs!(ushort, BE);

		// assume that no reasonable CCSDS packet has only 1 payload byte.
		// return 0 if it there's just nothing here.  Where this could fail
		// would be a function that sets the header and then sets the data
		// using .valid() to see where to write the 1st block of data.
		
		if(us == 0) return 0;

		return us + 7;  // by CCSDS rules, packets must have 1 data byte and the
		                // first 6 are manditory.  So the length count is always
	}                   // 7 too short.

	/+ Change the valid length of the packet.  Be VERY careful with this one +/
	@property void valid(size_t uNew)
	{
		enforce(uNew <= MAX_USEG_SZ, format!"MAX Packet length is %d, received %d"(
			MAX_USEG_SZ, uNew
		));
		
		if(uNew < 7) uNew = 7;

		ushort us = to!ushort(uNew - 7);
		data[4] = (us >> 8) & 0xFF;
		data[5] = us & 0xFF;
	}

	/+ Get the raw packet bytes (does not make a copy) +/
	@property ubyte[] bytes(){
		ubyte[] ret = data[0..valid()];
		return ret;
	}
	
	@property ushort id(){
		ushort us = data[0..2].readAs!(ushort, BE);
		return us & 0x7FF;
	};

	@property SegState group(){
		ubyte ub = ((data[2] >> 6) & 0x3);
		return cast(SegState)ub;  // Make sure SegState uses ubyte storage
		/*switch(ub){
			case 0: return SegState.Cont; 
			case 1: return SegState.First;
			case 2: return SegState.Last;
			default: return SegState.None;
		}
		*/
	}

	@property void group(SegState ss){
		data[2] &= 0x3F; // Remove the grouping flags
		switch(ss){               // Or in the new group flag
		case SegState.First: data[2] |= 0x40; break;  // 0100 0000
		case SegState.Last:  data[2] |= 0x80; break;  // 1000 0000
		case SegState.None:  data[2] |= 0xC0; break;  // 1100 0000
		default: break;                               // 0000 0000
		}
	}

	@property ushort sequence(){
		ushort us = data[2..4].readAs!(ushort, BE);
		return us & 0x3FFF;
	}

	@property ubyte platform(){  return (data[13] &0x3);     }

	@property void platform(ubyte platId){
		data[13] &= 128+64+32+16+8+4;  // bits 7,6,5,4,3,2
		data[13] |= platId & (2+1);    // bits            ,1,0
	}

	@property string platName(){
		ushort id = platform();
		if(id == 0) return "tr-uk";
		if(id == 1) return "tr-01";
		if(id == 2) return "tr-02";
		if(id == 3) return "tr-eb";
		return "UNK";
	}


	// TODO: This are all specific Time encoding mechanisims, generalized them
	@property int unixTime(){ 
		int sec = data[6..10].readAs!(int, BE);
		return sec;
	}

	@property void unixTime(int nTime){
		data[6] = (nTime >> 24)&0xFF;
		data[7] = (nTime >> 16)&0xFF;
		data[8] = (nTime >> 8)&0xFF;
		data[9] = nTime & 0xFF;
	}

	@property int microSec(){
		ubyte[4] buf;
		buf[0] = 0;  buf[1..4] = data[10..13];
		int micro = buf[0..4].readAs!(int, BE);
		return micro;
	}

	@property void microSec(uint uMicro){
		data[10] = (uMicro >> 16)&0xFF;
		data[11] = (uMicro >> 8)&0xFF;
		data[12] = uMicro & 0xFF;
	}

	/+ Get the TT2000 time corresponding to the UNIX time in the packet +/
	@property long tt2k(){
		return unixTott2k(unixTime(), microSec());
	}

	/+ Get packet time as UTC string without the Z 
	 + since ALL spaceflight data time are ALWAYS in UTC.
	 +/
	string utc(){
		double d1970 = unixTime + (microSec*1e-6);
		DasTime dt = UNIT_T1970.toTime(d1970);
		return dt.isoc(6);
	}
}

