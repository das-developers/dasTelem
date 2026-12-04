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

import das3.log:      warnf;
import das3.units:    UNIT_T1970, UNIT_TT2000;
import das3.time:     DasTime;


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
	@property string sclk(){      return format!"%d:%06d"(pkt.sclkSec, pkt.sclkMicro);}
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
				gse.pkt.sequence, sGroup, gse.pkt.sclkSec, gse.pkt.sclkMicro,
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
				gse.pkt.sequence, sGroup, gse.pkt.sclkSec, gse.pkt.sclkMicro,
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
	@property int sclkSec(){ 
		int sec = data[6..10].readAs!(int, BE);
		return sec;
	}

	@property void sclkSec(int nTime){
		data[6] = (nTime >> 24)&0xFF;
		data[7] = (nTime >> 16)&0xFF;
		data[8] = (nTime >> 8)&0xFF;
		data[9] = nTime & 0xFF;
	}

	@property int sclkMicro(){
		ubyte[4] buf;
		buf[0] = 0;  buf[1..4] = data[10..13];
		int micro = buf[0..4].readAs!(int, BE);
		return micro;
	}

	@property void sclkMicro(uint uMicro){
		data[10] = (uMicro >> 16)&0xFF;
		data[11] = (uMicro >> 8)&0xFF;
		data[12] = uMicro & 0xFF;
	}

	// End TODO


	/* Packets don't know enough to convert to a calibrated time
       utc() and tt2k() have been removed */
}

