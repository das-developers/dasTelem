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

/++ Invidudual data channel transformers +/

module dastelem.encode;

import std.algorithm: canFind, map;
import std.array:     array, staticArray, Appender;
import std.bitmanip:  read, write;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.json:      JSONValue;
import std.range:     chunks, takeExactly;
import std.string:    join, representation, startsWith;
import std.system:    Endian, endian;
import std.typecons:  Tuple, tuple;

alias rep = representation;

import das3.producer: LE, BE, ProdException, StreamExc, StreamFmt;

import das3.units:   Units, UNIT_TT2000, UNIT_US2000;
import das3.time:    DasTime;

import das3.log:      debugf;

import dastelem.dtypes: jval, dval;
public import dastelem.dtypes: Encoding, EncodingType, encodingType, toString;
import dastelem.packet: isUsableL0Pkt;
import dastelem.decode: ChanDecoder;
import dastelem.item:   Item, VAR_ITEM_LEN;
import dastelem.calib:  VarCalib;



alias JsonValue = JSONValue;

/* ************************************************************************* */
/* Encoding Utilities */

/++ Get the channel data encoding for packet data in a variable
 + 
 + Returns: (encoding, bytes/item )
 +/
Encoding chanEncode(ref JsonValue jvVar, string[] pPath){

	// Check all channels have same encoding
	string sEnc;
	short nByte;
	string sL0Id;
	short eight = 8;

	if("sequence" in jvVar){
		// Base the encoding off the semantic
		switch(jvVar["semantic"].str){
		case "integer": return tuple("LEint", eight);
		case "real":    return tuple("LEreal", eight);
		case "datetime": 
			if(jvVar["units"].str == "TT2000") return tuple("LEint", eight);
			else return tuple("LEreal", eight);
		default:
			throw new ProdException(StreamExc.Server, format!(
				"Don't know how to pick an encoding for sequences with semantic '%s'."
			)(jvVar["semantic"].str));
		}
	}
	
	// Only DB columns and packet extraction return per/packet data
	if("column" in jvVar){
		sEnc = jvVar["column"]["enc"].str;
		nByte = jvVar["column"]["bytes"].integer.to!short;
		return tuple(sEnc, nByte);
	}
	
	int nChans = 0;
	foreach(sChan; jvVar["packet"]["channels"].object.byKey()){
		++nChans;

		JsonValue jvChan = jvVar["packet"]["channels"][sChan];

		string sChanEnc = jvChan["enc"].str;
		short nChanByte = to!short(jvChan["bytes"].integer);

		// TODO: REMOVE THIS HACK!
		//
		// Over in ChanDecoder.encoding() there is logic that says if the channel
		// is a sequence, the output is LE_INT:8.  Since the channel doesn't exist
		// yet, we can't ask what logic it's using for it's sequence generation.
		// 
		// Maybe the DsCodec constructor needs to be re-ordered so that all the 
		// encoders & decoders are instantiated *before* headers are written to
		// resolve this problem, but for now we have... this hack.
		if("seqdata" in jvChan){
			sChanEnc = "LEint";  // <-- assumes machine not BE!
			nChanByte = 8;
		}

		if(sEnc.length == 0){
			sEnc = sChanEnc;
			sL0Id = sChan;
			nByte = nChanByte;
		}
		else{
			if((sEnc != sChanEnc)||(nChanByte != nByte))
				throw new ProdException(StreamExc.Server, format!(
					"Encoding mismatch between source channel %s and %s for %s"~
					"/packet/channels"
				)(sChan, sL0Id, pPath.join("/")));
		}
	}

	if(nChans == 0){
		throw new ProdException(StreamExc.Server, format!(
			"No L0 channels are defined for '%s' packet data.")(pPath.join("/"))
		);
	}

	return tuple(sEnc, nByte);
}

/++ Get the calibrated data encoding for data in a variable
 + 
 + Returns: (encoding, bytes/item )
 +/
Encoding calEncode(
	ref JsonValue jvVar, ref JsonValue jvCal, string[] pPath
){

	// Start with the encoding of the underlying Level 1 data
	Encoding encL1 = chanEncode(jvVar, pPath);
	string sL1Enc = encL1[0];
	ushort uL1Len = encL1[1];

	// HACK ALERT:
	//
	//  We are duplicating logic that should be in the VarCalib struct!
	//
	//  Reorder the DsCodec constructor so that the VarCalib structs are 
	//  created BEFORE the header is output
	
	if(!("semantic" in jvCal))
		throw new ProdException(StreamExc.Server, format!(
			"Calibrated data 'semantic' missing for '%s' packet data"
		)(pPath.join("/")));

	// Here we work backwards, given the output type of an expected 
	// calibrator, pick an useful das3 encoding.  since we (once again)
	// HAVE not created the calibrator! we don't know how to answer
	// this question correctly!

	// Furthermore: Calibrators should wrap parameters completely but
	//              provide the same external interface.

	string sEnc;
	short nSize;  //<-- This is too short for some string data outputs

	// See quicklook.sql, cal_var_t.semantic for a list of acceptable values
	switch(jvCal["semantic"].str){
		case "bool": sEnc = "byte"; nSize = 1; break;

		// Int conversions are almost never going to come up.  Just hard lock
		// to 4-bytes for now
		case "integer":
			version(LittleEndian){ sEnc = "LEint"; }
			version(BigEndian){    sEnc = "BEint"; }
			nSize = 4;
			break;

		case "real":
			// Just use floats unless input is greater then 23 bits, which
			// is the mantissa of a IEEE single precision floating point value
			version(LittleEndian){ sEnc = "LEreal"; }
			version(BigEndian){    sEnc = "BEreal"; }
			nSize = (uL1Len < 3) ? 4: 8;
			break;
		case "string": sEnc = "utf8"; nSize = VAR_ITEM_LEN; break;  // <-- varible length

		// Use preference for TT2K here.  Could go to solar sys barycenter
		// ephemeris for planetary missions
		case "datetime": 
			version(LittleEndian){ sEnc = "LEint"; }
			version(BigEndian){    sEnc = "BEint"; }
			nSize = 8; 
			break;

		default:
			assert(0);
	}
	
	return tuple(sEnc, nSize);
}


// Given a channel encoding, decide what value encoding it should output
Encoding valEncode(StreamFmt SF)(Encoding encode)
{
	static if(SF == StreamFmt.v22){
		if(encode[0] == "utf8")
			throw new ProdException(StreamExc.Server, "Das2 does not support string data");

		if((encode[0].length < 4)||(encode[1] < 1))
			throw new ProdException(StreamExc.Server, "Invalid packet item encoding");
		
		if(encode[1] > 4)
			return tuple("LEreal", cast(short)8);
		else
			return tuple("LEreal", cast(short)4);
	}
	else{
		// Just pass through anything that's not BE
		if(encode[0][0..2] == "BE")
			return tuple("LE" ~ encode[0][2..$], encode[1]);
		else
			return tuple(encode[0], encode[1]);
	}
}

// Convert from the new encoding to the old das2 encoding.  Basically
// everything gets squashed down to floats or doubles and there is 
// no unsigned.  Strings just can't be transmitted.
string legacyEncode(Encoding encode){

	// encode = string type, item bytes
	if(encode[1] > 4){
		if(encode[0].startsWith("BE")) return "sun_real8";
		if(encode[0].startsWith("LE")) return "little_endian_real8";
		throw new ProdException(StreamExc.Server, format!(
			"Encoding %s of %d bytes is not representable in a das2 stream"
		)(encode[0], encode[1]));
	}
	
	if(encode[0].startsWith("BE")) return "sun_real4";
	return "little_endian_real4";
}


/++ Get the first component of an item as a DasTime in the given units 
 +
 + Note: This function takes care to convert long integer items as 
 +       integers instead for passing through a double representation
 +       that loses precision.
 +/
DasTime itemTime(Item item, Units units)
{
	if(item.isReal){
		double dTime = item.as!double(0);
		return units.toTime(dTime);
	}
	else{
		long nTime = item.as!long(0);
		return units.toTime(nTime);
	}
}

/* ************************************************************************* */
/* Value handling Utilities */

// Write the fill value as a string
string fillValue(StreamFmt SF)(ref JsonValue jvVar, string sEnc, short nLen)
{
	// If the var has a fill type listed, just use it.
	if("fill" in jvVar)
		return jvVar["fill"].str;

	string sValType = jvVar["semantic"].str;

	// For multi-valued items, we have no fill!  There is just an
	// empty length assignment.
	if(nLen == VAR_ITEM_LEN){
		if(!["byte","ubyte","utf8"].canFind(sEnc)){
			throw new ProdException(StreamExc.Server,
				"Generating fill bytes for a variable count of multi-byte "~
				"values is not yet supported, though it could be if VAR_ITEM_LEN "~
				"is just changed to a check for negative lengths."
			);
		}
		return "";
	}


	// Okay, make something up
	TOP_SWITCH: switch(sEnc){
		
		case "none": return ""; // No concept of fill, if no byte interp at all

		case "byte":
		case "BEint": 
		case "LEint":
		switch(nLen){
			case 1: return format!"%d"(byte.min);
			case 2: return format!"%d"(short.min);
			case 4: return format!"%d"(int.min);
			case 8: return format!"%d"(long.min);
			default: break;
		}
		break;

		case "ubyte":
		case "BEuint": 
		case "LEuint":
		switch(nLen){
			case 1: return format!"%d"(ubyte.max);
			case 2: return format!"%d"(ushort.max);
			case 4: return format!"%d"(uint.max);
			case 8: return format!"%d"(ulong.max);
			default: break;
		}
		break;

		static if(SF == StreamFmt.v22){
			case "LEreal":
			case "BEreal":
				return "-1e31";
		}
		else{
			case "LEreal":
			case "BEreal":
				return "NaN";
		}

		// If the encoding is text, just use spaces out to the field width
		case "utf8":
			char[] pChars;
			if(nLen < 2){
				pChars.length = 1;
				pChars[0] = ' ';
			}
			else{
				pChars.length = to!ulong(nLen);
				foreach(i; 0..pChars.length) pChars[i] = ' ';
			}
			return pChars;

		default:
			break;
	}

	throw new ProdException(StreamExc.Server, format!(
		"Cannot auto-determine fill for %d byte channels of type %s interpreted as %s"
	)(nLen, sEnc, jvVar["semantic"].str));
}

// The fill bytes can change under calibration!  

ubyte[] fillBytes(ref JsonValue jvVar, string sEnc, short nLen, ref VarCalib calib)
{
	// If the var has a fill type listed, just use it.
	if("fill" in jvVar){
		throw new ProdException(StreamExc.Server, 
			"Converting fill value strings to bytes is not yet supported"
		);
	}

	// fill should not be the size of the number of components!
	// int nComps = 1;
	// if(jvVar["varType"].str == "vector")
	//	nComps = to!int(jvVar["components"].array.length);

	ubyte[] pBuf;

	// For variable length items, the fill value is just an empty length
	// tag!
	if(nLen == VAR_ITEM_LEN){
		if(!["byte","ubyte","utf8"].canFind(sEnc)){
			throw new ProdException(StreamExc.Server,
				"Generating fill bytes for a variable count of multi-byte "~
				"values is not yet supported, though it could be if VAR_ITEM_LEN "~
				"is just changed to a check for negative lengths."
			);
		}
		// if we have a calibrator, it may be changing the fill value
		if(!calib.identity)
			pBuf = calib.valTerm();
		else 
			pBuf = jvVar["valTerm"].str.representation.dup;
		return pBuf;
	}

	// For the fixed length items...
	pBuf.length = to!ulong(nLen);
	pBuf[] = cast(ubyte)0;

	string sValType = jvVar["semantic"].str;

	bool bRepeat = false;
	// Changes from zero here
	switch(sEnc){
		case "utf8":
			pBuf[] = 0x20; // All ascii/utf8 space characters
			break;
		case "byte": 
		case "ubyte":
		case "BEint":
		case "LEint":
		case "BEuint":
		case "LEuint": 
			// if(sValType != "bool")  not sure why this check was present. What's
			// special about bool?  Just use the same bit pattern as the others.
			pBuf[] = 0xFF; 
			break; // Either val.min or val.max depending

		case "LEreal":
		switch(nLen){
			case 4: pBuf.write!(float, LE)(-1e31f, 0); break;
			case 8: pBuf.write!(double, LE)(-1e31, 0); break;
			default: break;
		}
		break;

		case "BEreal":
		switch(nLen){
			case 4: pBuf.write!(float, BE)(-1e31f, 0); break;
			case 8: pBuf.write!(double, BE)(-1e31, 0); break;
			default: break;
		}
		break;

		default: break;  // Everyone else get's a bunch of zeros
	}

	return pBuf;
}

/* ************************************************************************* */

enum ColumnSel {NONE=0, FLOAT_SEQ, TT2K, EPHEM}; // column select, if in use

/++ A sequence decoder
  May be used similar to a ChanDecoder, but produces items as a sequence.
  that means readyItems() always return -1 to indicate an infinite number
  of ready items.
+/

package struct ColDecoder
{
	bool valid = false;
	ColumnSel _colSel;

	long _index;

	Item _reference;   // are many more db columns then just time.
	Item _minval;
	Item _interval;

	ubyte[8] _colData;

	this(ref JsonValue jvCol){
		string sCol = jvCol["name"].str;
		switch(sCol){
		case "_floatSeq":
			// non-name column decoders just repeat a sequence as an absolute value
			_colSel = ColumnSel.FLOAT_SEQ;
			_reference = 0.0f;
			_minval = ("minval" in jvCol) ? jvCol["minval"].jval!float : 0.0f;
			_interval = ("interval" in jvCol) ? jvCol["interval"].jval!float : 0.0f;
			break;
		case "tt2k": 
			_colSel = ColumnSel.TT2K;
			_reference = 0L; // set on each call to decode
			_minval = ("minval" in jvCol) ? jvCol["minval"].jval!long : 0L;
			_interval = ("interval" in jvCol) ? jvCol["interval"].jval!long : 0L;
			break;
		case "ephem":
			_colSel = ColumnSel.EPHEM; 
			_reference = 0.0; // set on each call to decode
			_minval = ("minval" in jvCol) ? jvCol["minval"].jval!double : 0.0;
			_interval = ("interval" in jvCol) ? jvCol["interval"].jval!double : 0L;
			break;
		default:
			throw new ProdException(StreamExc.Server, format!(
				"ColDecoder does not know how to handle DB column %s"
			)(sCol));
		}
		valid = true; // distinguish this from un-initialized version
	}

	bool decode(L0PKT)(ref L0PKT pkt){
		// Pull from TT2000 native endian integers
		switch(_colSel){
		case ColumnSel.TT2K:{
			long tt2k = pkt.ttScet();  // Force the type check
			_reference = tt2k;
			}
			break;
		case ColumnSel.FLOAT_SEQ:{
			_reference = 0.0f;
			break;
		}
		default:
			throw new ProdException(StreamExc.Server, "DB column type not supported");
		}

		_index = 0;
		return true;
	}

	Tuple!(EncodingType, short) encoding(){ 
		return tuple(_reference.encoding(), to!short(_reference.sizeEach));
	}

	int readyItems() const {return -1;} // Always more items

	ubyte[] nextItemBytes(){
		Item _out = _reference + _minval + _interval * Item(_index);

		/*
		double[5] aTest;
		aTest = [
			_out.as!double(0), _reference.as!double(0), _minval.as!double(0),
			_interval.as!double(0), cast(double)_index
		];
		*/

		size_t uBytes = _out.write!endian(_colData[]);
		++_index;

		return _colData[0..uBytes];
	}

	Item nextItem(){
		Item _out = _reference + _minval + _interval * Item(_index);
		++_index;
		return _out;		
	}

}


/* ************************************************************************* */

/++ A codec for a set of channels that all feed into the same variable
 +
 + This structure is *not* repsponible for a header, it only cares about
 + converting L0 channel data to L1 channel data so the logic is basically
 + the same between das v2 & v3.
 +/
struct VarEncoder
{

private:
	string _name;     // remember my path for debug purposes
	int[] _pL0Ids;
	ChanDecoder[int] _channels; // Will be zero for columns
	int _curChan;
	string _units;
	Units _dasUnits;  // Only filled in if needed
	bool _bUnitsConverted;
	// ColumnSel _colSel = ColumnSel.NONE;
	ColDecoder _colDecoder;

	int _comps;             // number of components in each item
	EncodingType _encType;  // The output encoding of each item
	short _encLen;         // The output length of each item

	EncodingType _srcType; // The encoding of each item in the source buffer
	ushort  _srcLen;       // The length in bytes of each item in the source buffer
	
	bool _bPassThru;       // Switchs to turn on for various tranforms actions

	ubyte[] _fill;         // My fill value, as a byte buffer

	int _itemsPerOutPkt;

	bool _isCoord;  // True if var is part of a coordinate parameter

	VarCalib _calibrator;

public:

	// Post-blit fix-ups
	this(this){
		_pL0Ids = _pL0Ids.dup;
		_channels = _channels.dup;
		_fill = _fill.dup;
	}

	this(
		ref JsonValue jvVar, bool bCoord, string sConfPath, string sEnc,
		short nLen, VarCalib calib = VarCalib.init
	){
		_isCoord = bCoord;
		_name = sConfPath;
		_curChan = -1;
		_encType = encodingType(sEnc);
		_encLen  = nLen;
		_calibrator = calib;
		_bPassThru = false;
		_itemsPerOutPkt = 1;

		// Figure out how many items to write per packet
		long[] pShape = jvVar["shape"].jval!(long[]);
		foreach(i; 0..pShape.length){
			if(pShape[i] < 0){
				throw new ProdException(StreamExc.Server, format!(
					"%s: Variable length packets not supported *yet*, but are needed "~
					"and will be added."
				)(_name));
			}

			// Some index dimensions may not affect this item and are thus 0
			// REMEMBER: This is the output shape.  The input shape can be many items
			// per channel packet, but we maybe only emitt one per output packet!
			if(pShape[i] > 0)
				_itemsPerOutPkt *= pShape[i];
		}

		if(_calibrator.identity)
			_units = jvVar["units"].str;
		else
			_units = _calibrator.units();

		_bUnitsConverted = false;
		_fill = fillBytes(jvVar, sEnc, nLen, calib);

		_comps = 1;
		if(jvVar["varType"].str == "vector"){
			_comps = to!int(jvVar["components"].array.length);
			if(_comps > 3){
				throw new ProdException(StreamExc.Server, format!(
					"VarCodec limited to 3 vector components can not handle %d"
				)(_comps));
			}
		}

		// Per-packet data can come from a channel (the most common), a db column
		// or a sequence.  
		// Db columns are easy, they just pass through
		// Sequences are almost as easy, they increment and pass through
		// Binary channel data requires a decoder.

		// TODO: Make column appear in components as well if ever needed
		if("column" in jvVar){
			_colDecoder = ColDecoder(jvVar["column"]);
			return;
		}

		
		ulong uReserve = jvVar["packet"]["channels"].object.length;
		_pL0Ids.reserve = uReserve;
		
		foreach(sId; jvVar["packet"]["channels"].object.byKey()){
			JsonValue jvChan = jvVar["packet"]["channels"][sId];
			uint uId = to!uint(sId);

			if(uId > int.max){
				throw new ProdException(StreamExc.Server, format!(
					"L0 Packet ID %d is greater then %d"
				)(uId, int.max));
			}
			_pL0Ids ~= [uId];

			_channels[uId] = ChanDecoder(jvChan, [_name, "packet", "channels", sId]);
		}

	}

	@property Units units(){
		if(!_bUnitsConverted){
			_dasUnits = Units(_units);
			_bUnitsConverted = true;
		}

		return _dasUnits;
	}

	@property string unitsStr(){ return _units; }

	@property string name(){return _name;}

	@property bool isData(){return !_isCoord;}

	/++ Get the list of Level 0 packet IDs that I understand in some way +/
	int[] idLevel0()
	{
		return _pL0Ids;
	}

	/++ Get the current number full or partial packets I'm ready to write to.
	 + 
	 + Note: A single var encoder only writes it's section of the packet. 
	 +/
	int readyPackets(){
		if(_colDecoder.valid)
			return _colDecoder.readyItems();

		// The number of items to output per packet is based off of my shape.
		if(_curChan < 0) return 0;

		int nItems = _channels[_curChan].readyItems();  // An item can be a vector

		double fPackets =  (cast(double) nItems )/ _itemsPerOutPkt;
		int    nPackets = nItems / _itemsPerOutPkt;

		// Use fill for partial packets
		int nReadyPkts = fPackets - nPackets > 0 ? nPackets + 1 : nPackets;
		return nReadyPkts;
	}

	// Get my channel for this L0 ID, return true if it got something *or* if
	// it could have got something had the right sub-com ID been present.
	bool readPkt(L0PKT)(ref L0PKT l0Pkt)
	{
		Tuple!(EncodingType, short) srcEncoding;
		int nId;

		_curChan = -1;

		try{
			if(_colDecoder.valid){   // Pull from the column decoder...
				_colDecoder.decode(l0Pkt);
				srcEncoding = _colDecoder.encoding();
			}
			else{                    // ...or more likely, pull from a chan decoder.
				nId = l0Pkt.id();
		
				if(!(nId in _channels)) 
					return false;

				if(!_channels[nId].decode(l0Pkt))
					return false;

				srcEncoding = _channels[nId].encoding();
				_curChan = nId;
			}

			// If I don't have an encoding type, just adopt whatever the channel has
			if(_encType == EncodingType.NONE){
				_encType = srcEncoding[0];
				_encLen  = srcEncoding[1];
			}

			// If I've switch to a new channel that has different encoding, then
			// update the needed xforms
			if((_srcType != srcEncoding[0])||(_srcLen != srcEncoding[1])){
				_srcType = srcEncoding[0];
				_srcLen  = srcEncoding[1];
				_bPassThru = _passThrough(_srcType, _srcLen, _encType, _encLen);
			}
		}
		catch(Error ex){
			throw new ProdException(StreamExc.Server, format!("In variable %s: %s")(
				_name, ex.msg
			));
		}

		return true;
	}

	/* ********************************************************************* */

	/* extract single item from decoder storage */
	Item _getItem(ubyte[] pSrc, int comps, EncodingType enc, short len)
	{
		Item item;

		// Syntax sugar
		T[3] getVals(T)(Endian endian, ubyte[] pSrc, int comps){
			T[3] dest;
			if(endian == LE){
				foreach(i; 0..comps)
					dest[i] = pSrc.read!(T, LE);
			}
			else{
				foreach(i; 0..comps)
					dest[i] = pSrc.read!(T, BE);
			}
			return dest;
		}

		// The single byte types...
		if(enc == EncodingType.UBYTE){
			item = pSrc[0..comps];
			return item;
		}
		if(enc == EncodingType.BYTE){
			item = cast(byte[])pSrc[0..comps];
			return item;
		}
		if(enc == EncodingType.NONE){
			if(comps == 1)    // avoid loop for scalar raw data
				item = [pSrc[0..len]];
			else              // Raw data vectors use dynamically allocated array
				item = pSrc.chunks(len).takeExactly(comps).array;
			return item;
		}
		if(enc == EncodingType.UTF8){
			if(comps == 1){      // avoid loop for scalar string data
				item = [ cast(string)pSrc[0..len] ];
			}
			else{               // Uses dynamic memory if vector of strings (really rare)
				string[3] pDest;
				foreach(i; 0..comps)
					pDest[i] = cast(string)(pSrc[i*len .. (i+1)*len]);
				item = pDest[0..comps];
			}
			return item;
		}

		// The multibyte types
		Endian endian = (
			enc == EncodingType.LE_INT  || 
			enc == EncodingType.LE_UINT || 
			enc == EncodingType.LE_REAL
		) ? LE : BE;

		if(enc == EncodingType.LE_INT || enc == EncodingType.BE_INT){
			switch(len){
				case 2u: item = getVals!(short)(endian, pSrc, comps)[0..comps]; break;
				case 4u: item = getVals!(int  )(endian, pSrc, comps)[0..comps]; break;
				case 8u: item = getVals!(long )(endian, pSrc, comps)[0..comps]; break;
				default: goto EXTRACT_FAIL;
			}
			return item;
		}
		if(enc == EncodingType.LE_UINT || enc == EncodingType.BE_UINT){
			switch(len){
				case 2u: item = getVals!(ushort)(endian, pSrc, comps)[0..comps]; break;
				case 4u: item = getVals!(uint  )(endian, pSrc, comps)[0..comps]; break;
				case 8u: item = getVals!(ulong )(endian, pSrc, comps)[0..comps]; break;
				default: goto EXTRACT_FAIL;
			}
			return item;	
		}
		if(enc == EncodingType.LE_REAL || enc == EncodingType.BE_REAL){
			switch(len){
				case 4u: item = getVals!(float )(endian, pSrc, comps)[0..comps]; break;
				case 8u: item = getVals!(double)(endian, pSrc, comps)[0..comps]; break;
				default: goto EXTRACT_FAIL;
			}
			return item;
		}

		EXTRACT_FAIL:
		throw new ProdException(StreamExc.Server, format!(
			"Extracting L0 bytes values encoded as %s:%d not yet implemented"
		)(enc, len));
	}

	/* Encode single item as desired */

	bool _encodeItem(StreamFmt SF, L1PKT)(
		ref L1PKT packet, Item item, EncodingType outEnc, short outSzEa
	){
		
		// The string types (either binary or utf8)
		if(outEnc == EncodingType.NONE || outEnc == EncodingType.UTF8){
			foreach(i; 0..item.components){

				// I liked this better, it was clean.  The length did not depend on
				// the type of the output item and it was in bytes just like the packet
				// header.  Sould probably resurect this as an option, but das2C would
				// need to support it as well, and it's not natural for XML document
				// streams.
				//
				//  General output for a varible length item was:
				//
				//     "|" + Num Bytes in ascii + "|" + The item bytes aka
				//
				//   |5|FLT_1|5|ENG_2

				//if(item.sizeEach == VAR_ITEM_LEN){ // Lengths are required
				//	packet.write(format!("|%d|")(item.sizeOf(i)).rep);
				//}

				if(outEnc == EncodingType.NONE)
					packet.write( item.as!(ubyte[])(i) );
				else
					packet.write( item.as!string(i).rep);	
			}
			return true;
		}

		// The single byte values
		if( outEnc == EncodingType.BYTE ){
			packet.write( item.as!byte());
			return true;
		}
		if( outEnc == EncodingType.UBYTE ){
			packet.write( item.as!ubyte());
			return true;
		}

		//ushort[3] aDebug;
		//ushort uDebug0, uDebug1, uDebug2;

		// The multibyte values
		Endian endian = (
			outEnc == EncodingType.LE_INT  || 
			outEnc == EncodingType.LE_UINT || 
			outEnc == EncodingType.LE_REAL
		) ? LE : BE;

		if(outEnc == EncodingType.LE_INT || outEnc == EncodingType.BE_INT){
			if(endian == LE){
				switch(outSzEa){
					case 2: packet.write!LE( item.as!short() ); return true;
					case 4: packet.write!LE( item.as!int()   ); return true;
					case 8: packet.write!LE( item.as!long()  ); return true;
					default: return false;
				}
			}
			else{
				switch(outSzEa){
					case 2: packet.write!BE( item.as!short() ); return true;
					case 4: packet.write!BE( item.as!int()   ); return true;
					case 8: packet.write!BE( item.as!long()  ); return true;
					default: return false;
				}
			}
		}

		if(outEnc == EncodingType.LE_UINT || outEnc == EncodingType.BE_UINT){
			if(endian == LE){
				switch(outSzEa){
					case 2: packet.write!LE( item.as!ushort() ); return true;
					case 4: packet.write!LE( item.as!uint()   ); return true;
					case 8: packet.write!LE( item.as!ulong()  ); return true;
					default: return false;
				}
			}
			else{
				switch(outSzEa){
					case 2: packet.write!BE( item.as!ushort() ); return true;
					case 4: packet.write!BE( item.as!uint()   ); return true;
					case 8: packet.write!BE( item.as!ulong()  ); return true;
					default: return false;
				}
			}
		}
		
		if(outEnc == EncodingType.LE_REAL || outEnc == EncodingType.BE_REAL){
			if(endian == LE){
				switch(outSzEa){
					case 4: packet.write!LE( item.as!float() ); return true;
					case 8: packet.write!LE( item.as!double()); return true;
					default: return false;
				}
			}
			else{
				switch(outSzEa){
					case 4: packet.write!BE( item.as!float() ); return true;
					case 8: packet.write!BE( item.as!double()); return true;
					default: return false;
				}
			}
		}
		return false;
	}

	/++ encode one packets worth of data.
	 +
	 + A channel can provide, for example, 128 measurements.  But if our
	 + variable shape is [1], then the output should only be one item at
	 + a time.
	 +
	 + Return the number of non-fill values
	 +/
	int encode(StreamFmt SF, L1PKT)(ref L1PKT packet){

		ubyte[] pSrc;
		int nValid = 0;
		
		// Inner item loop with most decisions removed...
		for(ulong i = 0; i < _itemsPerOutPkt; ++i){
	
			// Skip all conversions if there's no need to translate the bytes
			if(_colDecoder.valid){
				pSrc = _colDecoder.nextItemBytes();
				++nValid;
			}
			else{
				if((_curChan < 0)||((pSrc = _channels[_curChan].nextItemBytes()).length == 0)){  
					packet.write(_fill);
					continue;
				}
				++nValid;
			}

			if(_bPassThru){
				packet.write(pSrc);
				++nValid;
				continue;
			}

			// Get a *typed* item from storage
			Item item = _getItem(pSrc, _comps, _srcType, _srcLen);

			// Calibrate the vector here if desired...

			// Converting to a different time standard for das2 is a hard-coded calibration
			static if(SF == StreamFmt.v22){
				if(_units == "TT2000"){
					// type change likely occurs here
					item = UNIT_US2000.convert(item.as!double(0), UNIT_TT2000);
				}
			}

			// Flexible calibrations (not hard coded)
			EncodingType outType = _encType;
			short outLen = _encLen;
			if(!_calibrator.identity){
				outType = _calibrator.encoding;
				outLen = _calibrator.sizeEach;

				// Use the buffers aready allocated on this stack to store data
				item = _calibrator.calibrate(item);
			}

			// Output of the item
			if(!_encodeItem!(SF)(packet, item, outType, outLen))
				throw new ProdException(StreamExc.Server, format!(
					"%s enconding failure, couldn't convert channel format of %s:%d "~
					"to an output format of %s:%d"
				)(_name, _srcType, _srcLen, outType.toString(), outLen));
			
			++nValid;
		}

		return nValid;
	}

	// Determine if value transformations are needed
	bool _passThrough(
		EncodingType _srcType, short _srcLen, 
		EncodingType _encType, short _encLen
	){
		if((_srcType == _encType)&&(_srcLen == _encLen)){
			return (_encLen >= 1);
		}
		
		return false;
	}

	/++ Get the number of ready items that have been pased by the encoder
	 +
	 + Returns:
	 +   -1 if an indeterminent number of ready items are available (always
	 +      the case with sequences), or the number of item available after
	 +      a readPkt() call.
	 +/
	int readyItems() const 
	{
		if(_colDecoder.valid)
			return _colDecoder.readyItems();

		// The number of items to output per packet is based off of my shape.
		if(_curChan < 0) return 0;

		return _channels[_curChan].readyItems();  // An item can be a vector
	}

	/++ Get all converted items read from the packet, regardless of output boundaries 
	 +
	 + This fuction is useful if you just want the data and don't care about 
	 + per-packet structure and packing into output byte buffers
	 +/
	size_t getItems(ref Appender!(Item[]) output){
		
		// For column values that have a sequence we can't return all the items
		// because there are an infinite number
		enforce(!_colDecoder.valid, 
			"Can't request all values of a sequence, use getItems(output, number) instead"
		);

		// The number of items to output per packet is based off of my shape.
		if(_curChan < 0) return 0;

		int nItems = _channels[_curChan].readyItems();  // An item can be a vector

		if(nItems < 1)
			return 0;

		return getItems(output, to!size_t(nItems));
	}

	/++ Directly get intermediate multi-type items from encoder storage.
	 +
	 + Params:
	 +    output = An appender to store the returned items
	 +
	 +    uMax = The maximum number of items to read.  Since there's no point
	 +       in calling this fuction to retrieve nothing, a value of 0 indicates
	 +       "all items available".
	 +
	 + Returns:
	 +    Intermediate stage `Item` values for each parsed input field.
	 +    Items are a discriminated union that can hold scalars, vectors, or 
	 +    text and byte strings.
	 +/
	size_t getItems(ref Appender!(Item[]) output, size_t uMax = 0){

		// Special checks if pulling data from a packet channel
		if(!_colDecoder.valid){
			
			if(_curChan < 0)  
				return 0;     // no channel to pull from

			int nItems = _channels[_curChan].readyItems();
			if(nItems < 1)
				return 0;

			size_t uItems = to!size_t(nItems);		
			uMax = (uItems < uMax) ? uItems : uMax; // <-- don't pull past end
		}

		ubyte[] pSrc;
		size_t uWritten = 0;
		for(size_t u = 0; u < uMax; ++u){

			if(_colDecoder.valid){
				output.put(_colDecoder.nextItem());
				++uWritten;
				continue;
			}

			pSrc = _channels[_curChan].nextItemBytes();
			if(pSrc.length == 0)
				break;

			Item item = _getItem(pSrc, _comps, _srcType, _srcLen);

			if(!_calibrator.identity)
				item = _calibrator.calibrate(item);
			
			output.put(item);
			++uWritten;
		}

		return uWritten;
	}

}