// Copyright (C) 2023-2024 Chris Piker <chris-piker@uiowa.edu>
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

/++ Converting various runtime data types to basic D types +/
module dastelem.dtypes;

import std.array:     array;
import std.algorithm: canFind, map;
import std.bitmanip:  read;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.json:      JSONType, JSONValue, parseJSON;
import std.range:     ElementType;
import std.system:    Endian;
import std.traits:    isArray;
import std.typecons:  Tuple;

alias JsonValue = JSONValue;  // Just a style thing, not a fan of shouting type names 
alias parseJson = parseJSON;
alias JsonType  = JSONType;

alias ET = ElementType;

alias BE = Endian.bigEndian;
alias LE = Endian.littleEndian;

alias Encoding = Tuple!(string, short);

/* ************************************************************************* */
/* Runtime Json Values */

/++ Get arrays of boolean types +/
T jval(T)(JsonValue jv)
	if(is(ET!T == bool)){

	return jv.array.map!(je => to!(ET!T)(je.boolean)).array;
}

/++ Get arrays of integer types +/
T jval(T)(JsonValue jv)
	if(
		is(ET!T == ulong) || is(ET!T == uint) || is(ET!T == ushort) || is(ET!T == ubyte) ||
		is(ET!T == long) || is(ET!T == int) || is(ET!T == short) || is(ET!T == byte)
	)
{
	return jv.array.map!(je => to!(ET!T)(je.integer)).array;
}

/++ Return a integer type +/
T jval(T)(JsonValue jv)  
	if(
		is(T == long) || is(T == int) || is(T == short) || is(T == byte) ||
		is(T == ulong) || is(T == uint) || is(T == ushort) || is(T == ubyte)
	) 
{
	return to!T(jv.integer);
}

/++ Get arrays of double and other floating point types +/
T jval(T)(JsonValue jv)
	if(is(ET!T == double) || is(ET!T == float)) 
{
	return jv.array.map!(je => to!(ET!T)(je.floating)).array;
}

/++ Return a single floating type +/
T jval(T)(JsonValue jv)
	if(is(T == double) || is(T == float)) 
{
	return to!T(jv.floating);
}

/++ Get arrays of strings +/
T jval(T)(JsonValue jv)
	if(is(ET!T == string)) 
{
	return jv.array.map!(je => je.str).array;
}

/++ Get a single string +/
T jval(T)(JsonValue jv)
	if(is(T == string)) 
{
	switch(jv.type){
		case JsonType.string: return jv.str;
		case JsonType.integer: return to!T(jv.integer);
		case JsonType.uinteger: return to!T(jv.uinteger);
		case JsonType.float_: return to!T(jv.floating);
		case JsonType.true_: return "true";
		case JsonType.false_: return "false";
		default:
			return jv.toString();
	}
}

/* Parsing & Streaming Binary Data **************************************** */

/++ Flags corresponding to the output types given in:
 +     das-basic-stream-v3.0.xsd  
 +  which is the authoritative upstream source.
 +/
enum EncodingType {
	NONE=0, BYTE, UBYTE, UTF8, BE_INT, BE_UINT, BE_REAL, LE_INT, LE_UINT, LE_REAL
};

/++ Create das buffer encoding types given a string.
 +
 + Params:
 +   s = One of "byte", "ubyte", "utf8", "BEint", "BEuint", "BEreal",
 +       "LEint", "LEuint",  or "LEreal"
 +/
EncodingType encodingType(string sEncoding){
	switch(sEncoding){
      case "none":   return EncodingType.NONE;  // opaque data

		case "byte":   return EncodingType.BYTE;
		case "ubyte":  return EncodingType.UBYTE; 

		// Synonyms for the above
		// case "int":    return EncodingType.BYTE;   // A 1-byte signed integer
		// case "uint":   return EncodingType.UBYTE;  // A 1-byte unsigned integer
		
		case "utf8":   return EncodingType.UTF8;  // strings

		case "BEint":  return EncodingType.BE_INT;
		case "BEuint": return EncodingType.BE_UINT;
		case "BEreal": return EncodingType.BE_REAL;
		case "LEint":  return EncodingType.LE_INT;
		case "LEuint": return EncodingType.LE_UINT;
		case "LEreal": return EncodingType.LE_REAL;
		default:
			enforce(false, format!"Unknown encoding type '%s'"(sEncoding));
	}
	assert(0);
}

string toString(EncodingType et){
	switch(et){
      case  EncodingType.NONE:    return "none";
		case  EncodingType.BYTE:    return "byte";
		case  EncodingType.UBYTE:   return "ubyte";
		case  EncodingType.UTF8:    return "utf8";
		case  EncodingType.BE_INT:  return "BEint";
		case  EncodingType.BE_UINT: return "BEuint";
		case  EncodingType.BE_REAL: return "BEreal";
		case  EncodingType.LE_INT:  return "LEint";
		case  EncodingType.LE_UINT: return "LEuint";
		case  EncodingType.LE_REAL: return "LEreal";
		default:
			assert(0);
	}
}

bool encHasEndian(EncodingType et)
{
	return ! ((et == EncodingType.BYTE)||(et == EncodingType.UBYTE)||
	          (et == EncodingType.UTF8)||(et == EncodingType.NONE)    );
}

bool encSameEndian(EncodingType t1, EncodingType t2)
{
	immutable(EncodingType[]) big = [
		EncodingType.BE_INT, EncodingType.BE_UINT, EncodingType.BE_REAL
	];
	immutable(EncodingType[]) stream = [
		EncodingType.BYTE, EncodingType.UBYTE, EncodingType.UTF8
	];

	bool t1stream = stream.canFind(t1);
	bool t2stream = stream.canFind(t2);
	
	if(t1stream || t2stream){
		return (t1stream == t2stream);
	}	

	return (big.canFind(t1) == big.canFind(t2));
}

bool encIsNumeric(EncodingType et){
	return (
		(et == EncodingType.BYTE)    || (et == EncodingType.UBYTE) || 
		(et == EncodingType.BE_INT)  || (et == EncodingType.BE_UINT ) ||
		(et == EncodingType.LE_INT)  || (et == EncodingType.LE_UINT) ||
		(et == EncodingType.BE_REAL) || (et == EncodingType.LE_REAL)
	);
}

/++ Convert to a D type based on a das buffer encoding type 
 +
 + Params:
 +    IT = The input type, this has no default
 +    OT = The output type, defaults to long.
 +    pBuf = The buffer from which to read the 
 +/
OT dval(OT=long)(ubyte[] pBuf, EncodingType enc)
{
	enforce(pBuf.length > 0, "Empty buffer");

	TYPE_SWITCH: switch(enc){
		case EncodingType.UBYTE: 
		return to!OT(pBuf[0]);

		case EncodingType.BYTE:
		return to!OT(cast(byte)pBuf[0]);

		case EncodingType.UTF8:
		static if (is(OT == string)){
			return cast(string)pBuf;     // Assume it was UTF-8 encoded to begin with
		}
		else{
			return to!OT( cast(string)pBuf);
		}

		case EncodingType.LE_REAL:
		switch(pBuf.length){
			case 4u:  return to!OT( pBuf.read!(float,  LE) );
			case 8u:  return to!OT( pBuf.read!(double, LE) );
			default:  break TYPE_SWITCH; 
		}

		case EncodingType.BE_REAL:
		switch(pBuf.length){
			case 4u:  return to!OT( pBuf.read!(float,  BE) );
			case 8u:  return to!OT( pBuf.read!(double, BE) );
			default:  break TYPE_SWITCH;
		}
		
		case EncodingType.LE_UINT:
		switch(pBuf.length){
			case 2u:  return to!OT( pBuf.read!(ushort, LE) );
			case 4u:  return to!OT( pBuf.read!(uint,   LE) );
			case 8u:  return to!OT( pBuf.read!(ulong,  LE) );
			default:  break TYPE_SWITCH;
		}

		case EncodingType.BE_UINT:
		switch(pBuf.length){
			case 2u:  return to!OT( pBuf.read!(ushort, BE) );
			case 4u:  return to!OT( pBuf.read!(uint,   BE) );
			case 8u:  return to!OT( pBuf.read!(ulong,  BE) );
			default:  break TYPE_SWITCH;
		}

		case EncodingType.LE_INT:
		switch(pBuf.length){
			case 2u:  return to!OT( pBuf.read!(short, LE) );
			case 4u:  return to!OT( pBuf.read!(int,   LE) );
			case 8u:  return to!OT( pBuf.read!(long,  LE) );
			default:  break TYPE_SWITCH;
		}

		case EncodingType.BE_INT:
		switch(pBuf.length){
			case 2u:  return to!OT( pBuf.read!(short, BE) );
			case 4u:  return to!OT( pBuf.read!(int,   BE) );
			case 8u:  return to!OT( pBuf.read!(long,  BE) );
			default:  break TYPE_SWITCH;
		}

		default:
		enforce(false, format!"Unknown buffer encoding type %s"(enc));
	}

	enforce(0, format!(
		"Invalid buffer length %d for encoding type %s")(pBuf.length, enc)
	);
	return OT.init; // shutup compiler
}

