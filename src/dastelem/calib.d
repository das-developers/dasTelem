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

/++ Calibrating das3 items +/
module dastelem.calib;

import core.exception: RangeError;

import std.algorithm: map;
import std.array:     array;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.json:      JSONValue;
import std.range:     assumeSorted, ElementType, SearchPolicy;
import std.stdio:     stderr;
import std.string:    join, representation, strip, stripRight;
import std.sumtype:   SumType, match;
import std.traits:    isArray;

import das3.producer:  ProdException, StreamExc;

import dastelem.dtypes: EncodingType, Encoding, jval, JsonValue;
import dastelem.item:   Item, VAR_ITEM_LEN;

enum MAX_POLY_ORDER = 8;

/* ************************************************************************* */

string _makePolyStr(string sCoord, string sData, double[] pCoeff){

	string[] pCStr = pCoeff.map!(a => format!"%.7e"(a)).array;
	bool[] pZero = pCoeff.map!(a => a == 0).array;

	int iFirstNonZero = -1;
	foreach(i;0..pCoeff.length){
		if(pCoeff[i] != 0.0){
			iFirstNonZero = to!int(i);
			break;
		}
	}

	if(iFirstNonZero == -1) 
		return "0";

	foreach(i;0..pCoeff.length){
		// tidy up the mantissa
		string sMan = pCStr[i][0..$-4];
		string sExp = pCStr[i][$-4..$];

		sMan = sMan.stripRight("0");   // Strip trailing zeros
		sMan = sMan.stripRight(".");	 // Then trailing decimals, if any.

		pCStr[i] = (sExp != "e+00") ? format!"%s%s"(sMan, sExp) : sMan;
	}
	string[] pOut;

	// Run out all non-zero coefficents
	foreach(i; 0..pCoeff.length){
		if(pCoeff[i] == 0.0) continue;

		switch(i){
		case 0: pOut ~= [ pCStr[i] ]; break;
		case 1:
			if(iFirstNonZero == 0) pOut ~= [ "+" ];
			pOut ~= [ format!"%s*%s"(pCStr[i], sCoord)];
			break;
		default:
			pOut ~= [ "+" ];
			pOut ~= [ format!"%s*%s^%d"(pCStr[i], sCoord, i)];
			break;
		}
	}
	return format!"%s = %s"(sData, pOut.join(" "));
}

/++ Given a calibration configuration section, make a useful
    summary string of the conversion performed +/
string[] makeCalInfo(string sPhysDim, ref JsonValue jvCal)
{

	if(!("calType" in jvCal)) return [""];
	string sCalType =jvCal["calType"].str;

	if(sCalType != "poly")
		return [ format!"Description strings for '%s' calibrations not yet implimented."(
			sCalType
		)];

	string sPolyErr = "ERROR: Polynomial not provided!";

	bool bVector = false;
	size_t uComps = 0;
	JsonValue jvComps;
	if("components" in jvCal){
		bVector = true;
		uComps = jvCal["components"].array.length;
	}

	if(!bVector){
		if(!("polynomial" in jvCal))
			return [ sPolyErr ];
		else
			return [ _makePolyStr("N", sPhysDim, jvCal["polynomial"].jval!(double[]) ) ];
	}
	
	// Vectors can have a single component if desired
	string[] pComps;
	foreach(i;0..uComps){
		JsonValue jvComp = jvCal["components"][i];
		if("polynomial" in jvComp){
			string sComp = format!("%s_%s")(sPhysDim, jvComp["name"].str);
			pComps ~= [ _makePolyStr("N", sComp, jvComp["polynomial"].jval!(double[]))];
		}
		else{
			pComps ~= [ sPolyErr ];
		}
	}

	return pComps;
}

/* ************************************************************************* */

/++ A map of dense indexes to values of various types +/
struct MonotonicMap{
	SumType!(
		byte[][3], short[][3], int[][3], long[][3], float[][3], 
		double[][3], string[][3]
	) values;

	// The 0th index of the internal array maps to this value
	int[3] offsets;

	int comps = 0;

	MonotonicMap opAssign(T)(T thing){
		if(thing.length > 3){
			throw new RangeError("Max number of vector components is 3 (GR metrics not supported)");
		}
		comps = thing.length;

		ElementType!T[3] a;
 		a[0..comps] = thing;  // This broadcasts if need be
		values = a;
		return this;
	}

	/*size_t length(){
		return values.match!( a => a.length);
	}*/

	Item mapItem(Item input){
		Item output;

		values.match!(

			(aRealAry) {  // This thing is an array with shape [][3]
				
				// Storage for converted values
				ElementType!(ElementType!(typeof(aRealAry)))[3] b;

				// Loop over all item componets but...
				foreach(iComp; 0..input.components){

					// don't go past my defined maps.  My have less then the number
					// of components in the item.
					int iUseMap = iComp > (comps - 1) ? comps - 1 : iComp;

					// limit the index to the range of valid array indexes for this 
					// map component
					int nIndex = input.as!int(iComp) - offsets[iUseMap];
					if(nIndex < 0) 
						nIndex = 0;
					else if (nIndex >= aRealAry[iUseMap].length) 
						nIndex = to!int(aRealAry[iUseMap].length) - 1;

					b[iComp] = aRealAry[iUseMap][nIndex];
				}
				output = b[0..input.components];
			}
		);

		return output;
	}

	void setOffsets(int[] pOffsets){
		int nLen = to!int( pOffsets.length > 3 ? 3 : pOffsets.length);
		if(nLen > comps) nLen = comps;
		offsets[0..nLen] = pOffsets;
	}
}

/++ A map of sparse values to floats or doubles +/

struct LinerpMap{
	int[][3] _raw;
	double[][3] _calib;
	bool _doubleOut;

	// T[][3] is either a 3 array of float arrays
	//               or a 3 array of double arrays
	this(T)(int[][3] raw, T[][3] calib, int nComp, string sParam){
		
		enforce((nComp > 0 && nComp < 4), 
			format!"Invalid number of vector components %d for %s"(nComp, sParam)
		);
		
		_raw = raw;

		// Make sure indexes are monotonic increasing and length of components 
		// and values match
		foreach(i; 0..nComp){
			enforce((raw[i].length == calib[i].length), 
				"Size mismatch in linerar interp calibration"
			);
			foreach(j; 1..raw[i].length){
				enforce(raw[i][j] > raw[i][j-1], format!(
					"Raw value at index %d in linerp map is not monotonic increasing for %s"
				)(j, sParam));
			}
		}

		static if ( is (T == double) ){  // elements actually are doubles
			_calib = calib;
			_doubleOut = false;
		}
		else if ( is (T : double ) ){    // elements convert to doubles
			foreach(i; 0..3){
				_calib[i].length = calib[i].length;
				foreach(j; 0..calib[i].length)
					_calib[i][j] = cast(double)calib[i][j];
			}
			_doubleOut = true;
		}
		else{
			enforce(false);
		}
	}

	// In mapItem above we used double template magic to set the Item
	//
	//   1. Switch off the sumtype values  (match template)
	//   2. make an item off any type      (Item.opAssign template)
	//
	// Here we're going to be explicit with the output type because there
	// are only two types

	Item linerpItem(Item input){

		double[3] aOut;

		//TODO: Handle case where the number of components in the output is
		//      larger then the number of the input.  This is going to raise
		//      hell with the axis values in param_t.  Not sure how to bump
		//      them.

		foreach(int i;0..cast(int)input.comps){
			int nRaw = input.as!int(i);
			auto pIndex = assumeSorted(_raw[i]);

			// Get the index of the raw values above and below the input
			// Note: This search always returns the range above or below the
			// given value, it never returns the given raw value itself!

			auto p0 = pIndex.lowerBound!(SearchPolicy.binarySearch)(nRaw);
			auto p1 = pIndex.upperBound!(SearchPolicy.binarySearch)(nRaw);

			int iPos0 = to!int(p0.length) - 1;
			int iPos1 = to!int(pIndex.length - p1.length);
			iPos0 = iPos0 < 0 ? 0 : iPos0;
			iPos1 = iPos1 == pIndex.length ? iPos1 = to!int(pIndex.length) - 1 : iPos1;

			// Up to three conditions:  
			//     p1 - p0 = 2:  we've exactly hit an index
			//     p1 - p0 = 1:  we need to linerp, most common
			//     p1 - p0 = 0:  we're out of range

			int iDiff = iPos1 - iPos0;
			switch(iDiff){
			case 0:
				aOut[i] = _calib[i][iPos1];     // No linerp needed
				break;
			case 1:
				int x0 = _raw[i][iPos0];       int x1 = _raw[i][iPos1];
				double y0 = _calib[i][iPos0];  double y1 = _calib[i][iPos1];
				aOut[i] = ((y1 - y0)/(x1 - x0))*(nRaw - x0) + y0;
				break;
			case 2:
				aOut[i] = _calib[i][iPos1 - 1]; // No linerp needed
				break;

			default:
				enforce(false, format!"Logic error, index bounds %d,%d for raw input %d"(
					iPos0, iPos1, nRaw
				));
				break;
			}
		}

		Item output;
		
		if(_doubleOut){
			output = aOut[0..input.comps];
		}
		else{
			float[3] aFOut;
			foreach(i; 0..3) aFOut[i] = cast(float) aOut[i];
			output = aFOut[0..input.comps];
		}

		return output;
	}
}

/++ Holds calibration tables and calibrates items +/
struct VarCalib {

private:
	/++ If true this is the identity calibrator, it does nothing +/
	bool _identity = true;  
	enum CalType {POLY, MAP, LINERP};
	CalType _calType;
	string _valTerm;  // <-- for string output I'll need a value terminator
	                //     the terminator == the in-packet fill value, 
	                //     convienent eh.

	double[MAX_POLY_ORDER + 1][3] _poly;
	size_t[3] _order = 0;

	MonotonicMap _map;
	LinerpMap _linerp;

	string _confPath;
	EncodingType _encTypeOut;
	short _encLenOut;
	string _units;

	void _setPoly(JsonValue[] jvPoly, Encoding srcEnc){
		
		foreach(iComp; 0..jvPoly.length){
			size_t u = jvPoly[iComp].array.length;

			if(u < 2){
				throw new ProdException(StreamExc.Server, format!(
					"Config %s, Calibration polynomials must be at least order 1"
				)(_confPath));	
			}
			_order[iComp] = u - 1;
			_poly[iComp][0..u] = jvPoly[iComp].jval!(double[]);
		}

		version(LittleEndian){ _encTypeOut = EncodingType.LE_REAL; }
		version(BigEndian){    _encTypeOut = EncodingType.BE_REAL; }
		_encLenOut = (srcEnc[1] >= 3) ? 8 : 4;
	}

	void _setMap(JsonValue[] pJvMap, string sValType, Encoding srcEnc)
	{
		
		switch(sValType){
			case "bool":
				// Will convert items to signed bytes,to allow for fill
				byte[][3] b;
				foreach(iComp; 0..pJvMap.length)
					b[iComp] = pJvMap[iComp]["values"].jval!(bool[])
				                 .map!(a => a ? cast(byte)1 : cast(byte)0).array;
				_map = b;
				_encTypeOut = EncodingType.BYTE;
				_encLenOut = 1;
				break;
			case "integer":
				version(LittleEndian){ _encTypeOut = EncodingType.LE_INT; }
				version(BigEndian){    _encTypeOut = EncodingType.BE_INT; }
				// This is unlikely to come up.  Just lock to 4-bytes for now.
				// The proper way would be to look at the range of values in
				// the map and set the output encoding based on "maxElement"
				int[][3] i;
				foreach(iComp; 0..pJvMap.length)
					i[iComp] = pJvMap[iComp]["values"].jval!(int[]);
				_map = i;
				_encLenOut = 4;
				break;

			case "real":
				version(LittleEndian){ _encTypeOut = EncodingType.LE_REAL; }
				version(BigEndian){    _encTypeOut = EncodingType.BE_REAL; }
				if(srcEnc[1] < 3){
					float[][3] f;
					foreach(iComp; 0..pJvMap.length)
						f[iComp] = pJvMap[iComp]["values"].jval!(float[]);
					_map = f;
					_encLenOut = 4;
				}
				else{
					float[][3] d;
					foreach(iComp; 0..pJvMap.length)
						d[iComp] = pJvMap[iComp]["values"].jval!(float[]);
					_map = d;
					_encLenOut = 8;
				}
				break;

			case "string":
				_encTypeOut = EncodingType.UTF8;
				_encLenOut = VAR_ITEM_LEN;
				string[][3] s;
				foreach(iComp; 0..pJvMap.length)
					s[iComp] = pJvMap[iComp]["values"].jval!(string[]).map!(s => s ~ _valTerm).array;
				_map = s;
				break;

			case "datetime":
				version(LittleEndian){ _encTypeOut = EncodingType.LE_INT; }
				version(BigEndian){    _encTypeOut = EncodingType.BE_INT; }
				_encLenOut = 8; // Assume Earth orbit mission, use TT2000
				                // In future allow global switch for baycenter ephemerides
				long[][3] l;
				foreach(iComp; 0..pJvMap.length)
					l[iComp] = pJvMap[iComp]["values"].jval!(long[]);
				_map = l;
				break;

			default:
				throw new ProdException(StreamExc.Server, format!(
					"Unknown map value type type %s"
				)(sValType));
				
		}

		_map.setOffsets( pJvMap.map!(jv => to!int(jv["offset"].integer) ).array);
	}

	void _setLinerp(JsonValue[] pJvMap, string sValType, Encoding srcEnc)
	{
		enforce(sValType == "real", "Only real values are interpolated");

		version(LittleEndian){ _encTypeOut = EncodingType.LE_REAL; }
		version(BigEndian){    _encTypeOut = EncodingType.BE_REAL; }

		int[][3] I;

		int nComp = pJvMap.length > 3 ? 3 : cast(int) pJvMap.length;

		enforce(nComp > 0, format!"Empty interpolation map calibrating %s"(_confPath));

		foreach(iComp; 0..nComp)
			I[iComp] = pJvMap[iComp]["indexes"].jval!(int[]);

		if(srcEnc[1] < 3){
			float[][3] F;

			foreach(iComp; 0..nComp){
				F[iComp] = pJvMap[iComp]["values"].jval!(float[]);
				enforce(F[iComp].length > 1, format!(
					"Linerp map must have at least 2 elements in %s"
				)(_confPath));
			}
			_linerp = LinerpMap(I, F, nComp, _confPath);  // <-- now map will output as float items
			_encLenOut = 4;
		}
		else{
			double[][3] D;
			foreach(iComp; 0..nComp){
				D[iComp] = pJvMap[iComp]["values"].jval!(double[]);
				enforce(D[iComp].length > 1, format!(
					"Linerp map must have at least 2 elements in %s"
				)(_confPath));
			}
			_linerp = LinerpMap(I, D, nComp, _confPath);  // <-- now map will output double items
			_encLenOut = 8;
		}
	}

public:
	@property bool identity(){return _identity;}

	@property EncodingType encoding(){ return _encTypeOut; }

	@property short sizeEach(){ return _encLenOut; }

	this(ref JsonValue jvCal, string sConfPath, Encoding srcEnc = Encoding("utf8",0))
	{
		_identity = false;

		// HACK ALERT! Since some dummy, aka me, architected the 
		// DsCodec class backwards, there is no automatic association
		// between headers and data (doo).  The function "calEncode"
		// in codec.d HAS to be changed to match if this function
		// is changed.

		_confPath = sConfPath;

		if(jvCal["semantic"].str == "string"){
			_valTerm = to!string(jvCal["valTerm"].str[0]);
		}

		if("units" in jvCal)
			_units = jvCal["units"].str;
		

		string sCalType = jvCal["calType"].jval!string;
		switch(sCalType){
			case "poly":  _calType = CalType.POLY; break;
			case "map": 
			case "map_t": _calType = CalType.MAP; break;
			case "linerp": 
			case "linerp_t": _calType = CalType.LINERP; break;
			default:
				throw new ProdException(StreamExc.Server, format!(
					"Unknown calibration type %s"
				)(sCalType));
		}

		if(_calType == CalType.POLY){
			JsonValue[] pJvCals;
			if("components" in jvCal){
				foreach(iComp; 0..jvCal["components"].array.length)
					pJvCals ~= [jvCal["components"][iComp]["polynomial"] ];
			}
			else{
				pJvCals = [ jvCal["polynomial"] ];
			}
					
			_setPoly(pJvCals, srcEnc);
			return;
		}

		if(_calType == CalType.MAP){
			string sValType = jvCal["semantic"].str;
			JsonValue[] pJvCals;
			if("components" in jvCal){
				foreach(iComp; 0..jvCal["components"].array.length)
					pJvCals ~= [jvCal["components"][iComp]["map"]];
			}
			else{
				pJvCals = [ jvCal["map"] ];
			}
			_setMap(pJvCals, sValType, srcEnc);
			return;
		}

		if(_calType == CalType.LINERP){
			string sValType = jvCal["semantic"].str;
			JsonValue[] pJvCals;
			if("components" in jvCal){
				foreach(iComp; 0..jvCal["components"].array.length)
					pJvCals ~= [jvCal["components"][iComp]["map"]];
			}
			else{
				pJvCals = [ jvCal["map"] ];
			}
			_setLinerp(pJvCals, sValType, srcEnc);
			return;
		}

		assert(0);
	}

	@property string units() const { 
		return _units; 
	}

	/* Get the value terminator if the encoded value has one */
	ubyte[] valTerm(){return _valTerm.representation.dup;}

	/++ Given an item, either a scalar or a vector, calibrate it +/
	Item calibrate(Item input){

		Item output;

		if(_calType == CalType.POLY){
			double[3] aDouble = 0;
			foreach(iComp; 0..input.components){
				double dTmp = input.as!double(iComp);
				
				foreach(iPower; 0..(_order[iComp]+1))
					aDouble[iComp] += _poly[iComp][iPower] * dTmp^^iPower;
			}
			if(_encLenOut < 5){
				float[3] aFloat;
				foreach(i; 0..input.components)
					aFloat[i] = cast(float) aDouble[i];
				output = aFloat[0..input.components];
			}
			else{
				output = aDouble[0..input.components];
			}
			return output;
		}
	
		if(_calType == CalType.MAP){
			output = _map.mapItem(input);
			return output;
		}

		if(_calType == CalType.LINERP){
			output = _linerp.linerpItem(input);
			return output;
		}

		assert(0);
	}
}