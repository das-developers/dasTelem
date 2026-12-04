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

/++ L0 to L1 & Quicklook stream transformers
 +
 + Stuctures in this module provide overall range functions and header
 + output.  See encode.d for packet data transformations.
 +/

module dastelem.codec;

import core.stdc.stdlib: exit;  /* for debugging can remove */

import std.algorithm: canFind, count, filter, map, sum;
import std.array:     array, Appender;
import std.conv:      to;
import std.format:    format;
import std.exception: enforce;
import std.json:      JSONType, JSONValue, parseJSON, toJSON;
import std.range:     chunks, ElementType, isInputRange;
import std.stdio:     stderr;
import std.string:    indexOf, join, representation, split, startsWith, toUpper;
import std.typecons:  tuple, Tuple;

import das3.log:      debugf, warnf, errorf;
import das3.producer: PktBuf, Property, StreamFmt, TagType, USE_HEAP,
                      writeStreamHeader, ProdException, StreamExc;
import das3.time:     DasTime;

import das3.units:    Units;

import dastelem.packet: isUsableL0Pkt, SegState, NOT_SEGMENTED;
import dastelem.encode: VarEncoder, fillValue, chanEncode, calEncode, valEncode, 
                        legacyEncode;
import dastelem.dtypes: jval, Encoding;
import dastelem.calib:  VarCalib, makeCalInfo;
import dastelem.item:   Item, VAR_ITEM_LEN;

// TODO: Remove these
enum MAX_SEGMENTS = 16;
enum MAX_L0IDS    = 32;

private alias rep = representation;  // Just a style thing
alias JsonValue = JSONValue;
alias parseJson = parseJSON;
alias JsonType  = JSONType;
alias toJson = toJSON;

// Create a property and substitute in any needed parameters 
// The substitution strings look like this:
//
// value = "#[PROP_NAME]"  <-- direct substitution
// value = "#[PROP_NAME|key1:val1|key2:val2|...]"  <-- dictionary relpace
//
private void _valSubstitute(Property[] pProps, Property[] pSubst = [] )
{
	if(pSubst.length == 0)
		pSubst = pProps;

	foreach(ref Property pProp; pProps){
		pProp.value = _valReplace(pProp.name, pProp.value, pSubst);
	}
}

// sPropName just used for error reports
private string[string] _buildDict(string sString, string sPropName)
{
	string[string] mDict;
	foreach(sPair; sString.split("|")){
		string[] pPair = sPair.split(":");
		if(pPair.length != 2)
			throw new ProdException(StreamExc.Server, format!(	
				"In property %s, malformed replacement dictionary \"%s\" entry"
			)(sPropName, sPair));
		mDict[pPair[0]] = pPair[1];
	}
	return mDict;
}

private ptrdiff_t _getPropIndex(Property[] pProps, string sName)
{
	foreach(i, ref Property pProp; pProps)
		if(pProp.name == sName)
			return i;
	
	return -1;
}


bool _hasProp(ref JsonValue jvProperties, string sProp){
	foreach(ref JsonValue jvProp; jvProperties.array){
		if(sProp == jvProp["name"].str)
			return true;
	}
	return false;
}

ref JsonValue _getProp(ref JsonValue jvProperties, string sProp){
	foreach(ref JsonValue jvProp; jvProperties.array){
		if(sProp == jvProp["name"].str)
			return jvProp;
	}
	throw new ProdException(StreamExc.Server, format!
		("No property named '%s' in properties array")(sProp)
	);
}

// sName = name of the property, for error reports
// sValue = value of the property, may have substitutions inside
// pSubst = the source for the substitution data
private string _valReplace(string sName, string sValue, Property[] pSubst){
	auto i = sValue.indexOf("#[");
	if(i < 0) return sValue;

	string[] pOut; 
	pOut ~= sValue[0..i]; // prefix part

	auto k = sValue[i+2..$].indexOf("]");
	if(k <= 0) 
		throw new ProdException(StreamExc.Server, format!(
			"Unclosed value replacment macro for property %s at \"%s\"", 
		)(sName, sValue[i..$]));

	k += i+2; // get back to abs position

	string sSubst = sValue[i+2..k];

	// See if we have a replacement dictionary, if make sure it's not zero len
	auto j = sSubst.indexOf("|");
	if((j == 0)||(j == (sSubst.length - 1))){
		throw new ProdException(StreamExc.Server, format!(
			"Malformed value replacement macro dictionary for property %s in \"%s\"",
		)(sName, sSubst));
	}
	string sKey = (j < 0) ? sSubst : sSubst[0..j];

	// Get the value for a property with this key.  Linear seach ...ugh.
	auto iProp = _getPropIndex(pSubst, sKey);
	/*
	if(iProp < 0){
		throw new ProdException(StreamExc.Server, format!(
			"In replacement macro for %s: no property named \"%s\" found"
		)(sName, sKey));
	}
	*/

	// Now either sub-in the value of the key, or it's replacement
	string sReplace = (iProp >= 0) ? pSubst[iProp].value : "unk";
	if(j > 0){
		string sDict = sSubst[j+1..$];
		string[string] mDict = _buildDict(sDict, sName);
		if(!(sReplace in mDict))
			throw new ProdException(StreamExc.Server, format!(
				"For marco substitution in %s: Value \"%s\" not found in dictionary: \"%s\"",
			)(sName, sReplace, sDict));
		sReplace = mDict[sReplace];
	}
	
	// Avoid stack overflow
	if(sReplace.indexOf("#[") > 0)
		throw new ProdException(StreamExc.Server, format!(
			"Recursive replacement not supported, value substituted into %s contains"~
			"it's own replacement."
		)(sName));
	pOut ~= sReplace;           // replacement part

	pOut ~= sValue[k+1..$];
	string sOut = pOut.join();  // trailing part

	// handle further replacements in same value
	return _valReplace(sName, sOut, pSubst);
}

private bool _hasAxisCoord(string sAxis, ref JsonValue jvCoords){
	foreach(ref JsonValue jvCoord; jvCoords.object.values){
		string sCoordAxis = jvCoord["axis"].str;
		if(("axis" in jvCoord)&&(sCoordAxis == sAxis))
			return true;
	}
	return false;
}

private string _getAxisCoord(string sAxis, ref JsonValue jvCoords){
	foreach(sParam; jvCoords.object.keys){
		if(("axis" in jvCoords[sParam])&&(jvCoords[sParam]["axis"].str == sAxis))
			return sParam;
	}
	enforce(false, "Call _hasAxisCoord first!");
	return ""; // okay compiler
}

// TODO: Update das-stream spec to handle sequences of vectors or 
//       other types with an internal shape.
double[] _genSequence(string sSemantic, ref JsonValue jvSeq, ref JsonValue jvShape)
{
	long nIter = 1;
	foreach(ref jv; jvShape.array){
		long n = jv.integer;
		if(n > 0) nIter *= n;
	}

	double fMinVal, fInterVal;
	switch(sSemantic){
	case "real":
		fMinVal = jvSeq["minval"].floating;
		fInterVal = jvSeq["interval"].floating;
		break;
	case "integer":
		fMinVal = to!double(jvSeq["minval"].integer);
		fInterVal = to!double(jvSeq["interval"].integer);
		break;
	default:
		throw new ProdException(StreamExc.Server, format!(
			"Do not know how to make a liner sequence for "~
			"Semantic value type %s ")(sSemantic)
		);
	}

	double[] pVals;
	pVals.length = nIter;
	foreach(i; 0..nIter)
		pVals[i] = fMinVal + i*fInterVal;
	return pVals;
}

// The trick here, is if the values are a vector we need to know the 
// number of components to calibrate at a time.

string[] _calHdrValues(
	string[] pConfPath, ref JsonValue jvVar, ref JsonValue jvCal, double[] pVals = []
){
	string[] pRet;

	int nComp = ("components" in jvVar) ? jvVar["components"].array.length.to!int : 1;
	VarCalib calibrator = VarCalib(jvCal, pConfPath.join("/"));

	// Direct conversion
	if(pVals.length == 0){
		auto ary = jvVar["values"].array;
		long nVals = ary.length;
		if(nVals == 0) return [];

		for(long i = 0; i < nVals; i += nComp){
			Item gzin = Item(ary[i..i+nComp]);
			Item gzout = calibrator.calibrate(gzin); // Vectors calibrate as a unit

			foreach(j; 0..nComp){ 
				string sVal = gzout.as!string(j);
				pRet ~= [sVal];
			}
		}
	}
	else{
		long nVals = pVals.length;
		if(nVals == 0) return [];

		for(long i = 0; i < nVals; i += nComp){
			Item gzin;
			gzin = pVals[i..i+nComp];

			Item gzout = calibrator.calibrate(gzin); // Vectors calibrate as a unit

			foreach(j; 0..nComp){ 
				string sVal = gzout.as!string(j);
				pRet ~= [sVal];
			}
		}	
	}
	
	return pRet;
}

/* ************************************************************************* */

/++ Make a stream codec input range object using a JSON definition.
 + 
 + Params:
 +    packets = An input range that produces L0 packets
 +    jvConf  = A JSON codec configuration as produced by config.codecConfig 
 +              or it's equivalent
 +    bCalib  = Transform L1 data to L2 using calibration information in the
 +              config
 +    dtBeg = Begin coverage period for the codec.  Some output of the codec
 +            might be time dependent.
 +
 +    dtEnd = Exclusive upper bound on the coverage period for the codec.
 +            Some output of the codec might be time dependent.
 +
 +    bAllHdrs = Always output headers for all datasets, even if no packets
 +               of the associated output types are provided.  This is 
 +               typically invoked as a debug option.
 +/
public StreamCodec!(SF, PR) streamCodec(StreamFmt SF, PR)(
	PR packets, JsonValue jvConf, bool bCalib, Property[] pExtra, DasTime dtBeg,
	DasTime dtEnd, bool bAllHdrs
){
	return StreamCodec!(SF, PR)(packets, jvConf, bCalib, pExtra, dtBeg, dtEnd, bAllHdrs);
}

public struct StreamCodec(StreamFmt SF, PR)
	if(isInputRange!PR && isUsableL0Pkt!(ElementType!PR))
{
	alias L0PKT = ElementType!PR;
	
// The constructor and range functions are the extent of the public interface
public:
	this(
		PR packets, JsonValue jvConf, bool bCalib, Property[] pExtra, DasTime dtBeg,
		DasTime dtEnd, bool bAllHdrs
	){
		_packets = packets;
		_inst = propVal(jvConf["properties"], "instrument", "unknown");
		_outBuf.clear();
		_quickLook = bCalib;
		_uL0IdLen = 0;
		_dtBeg = dtBeg;
		_dtEnd = dtEnd;

		_copyPropsInRange(jvConf, _dtBeg, _dtEnd);
		_setProps(jvConf, pExtra);  // Set any stream properties

		// Loop over all the datasets creating decoders
		_dsCodecs.reserve = jvConf["datasets"].object.length;

		// The codecs reshape their configs, das2 may need to start one over
		JsonValue jvFirst;
		bool bOneDs = (jvConf["datasets"].object.length == 1);

		foreach(string sDs; jvConf["datasets"].object.byKey()){
			string sDsPath = format!"%s/%s"(_inst, sDs);
			if(bOneDs) jvFirst = parseJson(toJson(jvConf["datasets"][sDs]));
			_dsCodecs ~= [ 
				DsCodec!(L0PKT, SF)(jvConf["datasets"][sDs], sDsPath, bCalib, _streamProps) 
			];

			// Also save off a list of which L0 packet IDs I can parse
			int[] pPktsForDs = _dsCodecs[$-1].idLevel0();
			foreach(id; pPktsForDs)
				if(!(_aL0Ids[].canFind(id))){
					_aL0Ids[_uL0IdLen] = id;
					++_uL0IdLen;
				}
		}

		// das2 properties cascade, so a frame shared by every <y> plane can be
		// listed once in the stream header.  Which planes come out is only known
		// after the codec has reshaped its dataset, so rebuild it with the new
		// stream properties. 
		static if(SF == StreamFmt.v22){
			if(bOneDs){
				Property[] pFrm = _dsCodecs[0].das2SoleFrame();
				if(pFrm.length){
					_streamProps ~= pFrm;
					_dsCodecs[0] = DsCodec!(L0PKT, SF)(
						jvFirst, _dsCodecs[0]._name, bCalib, _streamProps
					);
				}
			}
		}

		writeStreamHeader!SF(_outBuf, _streamProps);

		// They have no data, but do have a header
		if(bAllHdrs)
			foreach(ref codec; _dsCodecs) codec.writePackets(_outBuf);
	}

	@property ubyte[] front(){ return _outBuf[]; }

	@property bool empty(){ return _outBuf[].length == 0; }

	void popFront(){
		_setFront();
		if(!_packets.empty()) 
			_packets.popFront();
	}

// Rest of structure is private
private:
	PR       _packets;             // Input range
	string   _inst;                // This instrument
	Appender!(ubyte[]) _outBuf;    // Heap based output buffer

	bool    _quickLook;            // If true, calibrate data
	DasTime _dtBeg, _dtEnd;        // The coverage range.  Some properties are coverage dependent

	L0PKT[][int] _segSet;          // Accumlator for segmented data
	DsCodec!(L0PKT,SF)[] _dsCodecs;  // One codec for each interleaved dataset

	int[MAX_L0IDS] _aL0Ids;
	int _uL0IdLen;

	Property[] _streamProps;

	// Some properties are time dependent.  Reduce these to a single value over
	// our coverage period.
	void _copyPropsInRange(ref JsonValue jvConf, DasTime dtCovBeg, DasTime dtCovEnd)
	{
		if(!("timedProps" in jvConf))  // Nothing to do
			return;

		if(!("properties" in jvConf))
			jvConf["properties"] = parseJson(`[]`);

		foreach(ref JsonValue jvProp; jvConf["timedProps"].array){
			DasTime dtPropBeg = DasTime(jvProp["begin"].str);
			DasTime dtPropEnd = DasTime(jvProp["end"].str);

			// Property begins before coverage ends and ends after coverage begins
			// it applies.
			if((dtPropBeg < dtCovEnd)&&(dtPropEnd > dtCovBeg))
				jvConf["properties"].array ~= [
					parseJson(format!`{"name":"%s", "value":"%s"}`(
						jvProp["name"].str, jvProp["value"].str
					))
				];
		}
	}

	void _setFront(){
		_outBuf.clear();

		// Loop looking for L0 Pkt IDs we're supposed to process
		OUTER: while(true){
			if(_packets.empty) return;

			int nL0Id = _packets.front.id;

			// STEP 0: Do I care about this L0 packet type?
			if(!_aL0Ids[].canFind(nL0Id)){
				_packets.popFront();
				continue OUTER; 
			}

			// STEP 1: Read a 1-N L0 packets. (If segmented, just accumulate segments)
			if(_packets.front.segno != NOT_SEGMENTED){

				if(_packets.front.segno >= MAX_SEGMENTS){
					errorf("Segment number %d is greater then %d, dropping packet",
						_packets.front.segno, MAX_SEGMENTS
					);
					_packets.popFront();
					continue OUTER;
				}

				if(!(nL0Id in _segSet)){
					_segSet[nL0Id].length = MAX_SEGMENTS;
				}

				ushort segno = _packets.front.segno;
				_segSet[nL0Id][segno] = _packets.front;

				if(_packets.front.pkt.group != SegState.Last){
					// Gonna need to read more to get a complete set
					_packets.popFront();
					continue OUTER;
				}

				// Parse channel data from a set of segmented packets
				bool bRead = false;
				foreach(ref codec; _dsCodecs){
					if(codec.readPkts(_segSet[nL0Id][0 .. _packets.front.segno + 1]))
						bRead = true;
				}
				if(!bRead){
					_packets.popFront();
					continue OUTER;
				}
			}
			else{
				// Not a segmented packet, should be a stand-alone decodeable chuck
				// by somebody
				bool bRead = false;
				foreach(ref codec; _dsCodecs){
					if(codec.readPkt(_packets.front))
						bRead = true;
				}
				if(!bRead){
					_packets.popFront();
					continue OUTER;
				}
			}

			// STEP 2: Write 1-N L1 packets (someone should have data)
			bool bWrite = false;
			foreach(ref codec; _dsCodecs){
				if(codec.writePackets(_outBuf)) 
					bWrite = true;
			}

			if(!bWrite){
				// Nothing added to the output buffer... try again
				_packets.popFront();
				continue OUTER;
			}
			
			break OUTER;  // buffer has been set
		}
	}

	// Loop through the properties to make the stream header properties
	void _setProps(ref JsonValue jvConf, Property[] pExtra)
	{
		if("properties" in jvConf){

			/* 
			foreach(ref jv; jvConf["properties"].array){
				stderr.writeln(format!"%s\n"(jv));
			}
			*/
			_streamProps = jvConf["properties"].array.map!(j => Property(j)).array;
		}

		// And now for the gift that keeps on giving... the timeoffset kludge
		// from das2. (Ugh, this one of many expediant, and BAD, ideas in das2)
		static if(SF == StreamFmt.v22){
			foreach(sDs; jvConf["datasets"].object.byKey()){
				if("time" in jvConf["datasets"][sDs]["coords"]){
					if("offset" in jvConf["datasets"][sDs]["coords"]["time"]["vars"]){
						_streamProps ~= Property("renderer","waveform");
						break;
					}
				}
			}
		}

		_streamProps ~= pExtra;  // Add in any extra properties

		// Go through and handle property substitutions if any are present.
		// We just substitute from ourselves in this version
		_valSubstitute(_streamProps);
	}
}

/* ************************************************************************* */

/++ A dataset stream encoder.
 + 
 + This structure is given a dataset parsing structure defined as Json data
 + and outputs the stream headers in either das2 or das3 form.
 +
 + The function .read() and .write() are intended for parsing L0 packet
 + streams to L1 or quicklook data.  The function .header() will output
 + just the packet header.  If a dataset in completely contained within
 + the header, then just .header() can be called outside of a read/write
 + loop.
 +
 + A header packet is automatically written to an output buffer on first
 + .read().
 +/
public struct DsCodec(L0PKT, StreamFmt SF = StreamFmt.v30) 
	if(isUsableL0Pkt!L0PKT)
{

private:
	static const string[] aCoOrder = ["x","y","ρ","r","θ","φ","z","a"];

	string  _name; // remember my path for debug purposes
	ubyte[] _pHeader;
	bool    _headerSet;

	// das2: frame props (as JSON) of each <y> plane, "" for none, and whether
	// any other plane type was observed.  See das2SoleFrame.
	string[] _aPlaneFrm;
	bool     _bNoHoist;  // if false elevate some properties to the stream header
	                     // only applies for das2 streams.
	ushort  _pktId;
	bool    _calib;  // If true output quicklook data

	// If this is true, the encoders can send everything they have for 
	// a channel (except for the i = 0 coordinate, which only sends the
	// first value)
	/* bool    _refAndOffset0; */

	enum COORD = true;
	enum DATA  = false;

	// Only params with packet data matter after the header is constructed.
	VarEncoder[] _varEncoders;

	public this(ref JsonValue jvDs, string sConfPath, bool bCalib, Property[] pSubst)
	{
		_name = sConfPath;
		_headerSet = false;
		_pktId = to!ushort(jvDs["pktId"].str);
		_calib = bCalib;

		static if(SF == StreamFmt.v22){
			// Das2 streams don't understand vectors. If data dims are found 
			// with vector vars, split into N dims, 1 for each component.
			_expandVecDims(jvDs);

			// Though it is legal in das2, Autoplot can't handle more than 
			// 1 data dims with shape j > 1 where (i,j) are the the variable
			// shape indicies.  Change the output shape of the channels
			// if more then one has j > 1.
			_flattenVars(jvDs);

			//stderr.write(toJson(jvDs));
			//exit(117);
		}

		_mkHeader(jvDs, pSubst, bCalib);

		// Make codecs for each variable that has packet data 
		// This needs to be done *in order*
		
		foreach(sAxis; aCoOrder){
			if(! _hasAxisCoord(sAxis, jvDs["coords"])) continue;
			string sParam = _getAxisCoord(sAxis, jvDs["coords"]);
			JsonValue jvParam = jvDs["coords"][sParam];

			// Note, coordinate headers can now be calibrated, but the values
			// can't yet.
			foreach(sUse; jvParam["vars"].object.byKey())
				_codecMaybe(jvParam["vars"][sUse], [_name, "coords", sParam, sUse], COORD);
		}

		// Note: coordinates can have calibrations too
		if("data" in jvDs){
			foreach(jv; jvDs["order"].array){
				string sParam = jv.str;
				JsonValue jvParam = jvDs["data"][sParam];
		
				// LIMITATION NOTE:
				// The code below assumes that each Usage of a parameter (aka 
				// each variable) has it's own calibration.   For reference + 
				// offset pairs calibrated ONLY at the resulting center this is
				// NOT TRUE.
				//
				// An issue could be entered saying that center calibrations of 
				// ref+offset parameters are not supported.
				
				foreach(sUse; jvParam["vars"].object.byKey()){
					string[] pPath = [_name, "data", sParam, sUse];

					bool bTryCal = bCalib && ("cals" in jvParam) && (sUse in jvParam["cals"]);
					if(bTryCal){
						// Some things such as strings that can calibrate under das3 can't under das2
						if(! _calCodecMaybe(jvParam["vars"][sUse], jvParam["cals"][sUse], pPath))
							bTryCal = false;
					}

					if(!bTryCal)
						_codecMaybe(jvParam["vars"][sUse], pPath, DATA);
				}
			}
		}
	}

	/++ Get just the packet header.  For header-only datasets this is the
	 + complete dataset.
	 +/
	public string header(){return cast(string)_pHeader;}

	/++ das2 only: the frame properties shared by every plane but <x>, else empty. +/
	public Property[] das2SoleFrame(){
		if(_bNoHoist || (_aPlaneFrm.length == 0) || (_aPlaneFrm[0] == "")
			|| _aPlaneFrm.canFind!(s => s != _aPlaneFrm[0])
		)
			return [];

		Property[] pRet;
		foreach(ref jv; parseJson(_aPlaneFrm[0]).array){
			Property p = Property(jv);
			pRet ~= _addAxis(p, "y");
		}
		return pRet;
	}

	/* Expand vector dims.  Since das2 doesn't understand vectors we have
	   to take any dims that contain a vector variables and expand that into
	   one dim per vector.  If something is a vector, but only one component
	   is specificed, this can be skipped. */
	static if(SF == StreamFmt.v22){

		// This function adds new dimensions... it does *NOT* remove the old ones.
		private void _addCompDims(ref JsonValue jvDs, string sDim, string sRole)
		{
			// I'd prefer to not decorate the component names but just use them directly.
			JsonValue jvVarIn = jvDs["data"][sDim]["vars"][sRole];
			bool bHasCal = false;
			if(("cals" in jvDs["data"][sDim])&&(sRole in jvDs["data"][sDim]["cals"])){
				bHasCal = true;
			}

			foreach(u, ref jvComp; jvDs["data"][sDim]["vars"][sRole]["components"].array){

				string sComp = jvComp["name"].str;

				// do a deep copy and del the components 
				// Note the copy constructor is shallow only
				JsonValue jvNewDim = parseJson(toJson(jvDs["data"][sDim])); 
				jvNewDim["vars"][sRole].object.remove("components");
				jvNewDim["vars"][sRole]["varType"] = "scalar";

				// If calibration data are present, remove the components section and 
				// move the calibration type information up to the root of the role
				// calibration.
				if(bHasCal){
					jvNewDim["cals"][sRole].object.remove("components");

					// If only one calibration is given, just repeat it for all the 
					// new dims, otherwise map 1 for 1
					long uCal = 
						(jvDs["data"][sDim]["cals"][sRole]["components"].array.length == 1) ?
						0 : u;

					foreach(sCalType; ["map","polynomial"]){
						if(sCalType in jvDs["data"][sDim]["cals"][sRole]["components"][uCal]){
						
							jvNewDim["cals"][sRole][sCalType] = parseJson(toJson(
								jvDs["data"][sDim]["cals"][sRole]["components"][uCal][sCalType]
							));
						}
					}
				}

				// Remove binary location data to other components in channels
				if("packet" in jvNewDim["vars"][sRole]){

					foreach(ref jvChan; jvNewDim["vars"][sRole]["packet"]["channels"].object.byValue){
						foreach(sLoc; ["start", "pad", "padevery"]){

							// Removes all other values of start, pad and padevery
							if(sLoc in jvChan)
								jvChan[sLoc] = JsonValue( [ jvChan[sLoc][u].integer ] );
						}
					}
				}

				// Update key properties by adding ", comp_name"
				if("properties" in jvNewDim){
					foreach(ref jvProp; jvNewDim["properties"].array){
						if(["label","title"].canFind(jvProp["name"].str))
							jvProp["value"] = jvProp["value"].str ~ ", " ~ sComp;
					}
				}

				string sNewDim = sComp;
				if(sNewDim in jvDs["data"]) sNewDim = sDim ~ "_" ~ sNewDim;

				jvDs["data"][sNewDim ] = jvNewDim;
				jvDs["order"].array ~= [JsonValue(sNewDim)];
			}
		}

		private void _expandVecDims(ref JsonValue jvDs){
	
			// Check to see if any of the coordinates have vector data in more then
			// one component.  In some limited cases we may be able to support that
			// in das2, but usually not.
			foreach(sDim; jvDs["coords"].object.byKey()){
				foreach(sRole; jvDs["coords"][sDim]["vars"].object.byKey()){
					JsonValue jvVar = jvDs["coords"][sDim]["vars"][sRole];
					if(("components" in jvVar)&&(jvVar["components"].array.length > 0)){
						throw new ProdException(StreamExc.Server, format!(
							"%s:%s - Vectors coordinates with more then one component can "~
							"not be emitted into das2 streams.  Use das3 instead."
						)(sDim, sRole));
					}
				}
			}
	
			// Go through each physdim in data and split it if it contains more
			// than one component.
			string[] pRemove;
			foreach(sDim; jvDs["data"].object.byKey()){
				ulong uRoles = jvDs["data"].object.length;
	
				foreach(sRole; jvDs["data"][sDim]["vars"].object.byKey()){
					JsonValue jvVar = jvDs["data"][sDim]["vars"][sRole];
					if(("components" in jvVar)&&(jvVar["components"].array.length > 0)){
						if(uRoles > 1){
							throw new ProdException(StreamExc.Server, format!(
								"PhysDim '%s' has more then one variable role.  Spliting a single "~
								"dim with vectors into multiple scalar dims with more then one role "~
								"is not yet supported. Use das3 instead."
							)(sDim));
						}
					
						// Look's like we can split it
						_addCompDims(jvDs, sDim, sRole);
						pRemove ~= [sDim];
					}
				}
			}

			// Remove the old dims, and references to them in order
			foreach(sRm; pRemove){
				jvDs["data"].object.remove(sRm);
				jvDs["order"].array = jvDs["order"].array.filter!( s => s.str != sRm).array;
			}
		}
	}

	/* Flattening yscans.  There is some debate about the purpose of 
	   multiple table variables (yscans) in das2.  Autoplot can only
	   handle one of them at the top level.  If we are to output das2
	   streams and there is more then one <yscan> then flatten by:

	   1) Drop the j shape to 1 on all channel variables

	   2) Collapse any reference+offset pairs by pushing sequence info
	      into reference variable, change it's type to 'center' and
	      drop the sequence var.
	*/
	static if(SF == StreamFmt.v22){

		void _mergeRefAndOff(ref JsonValue jvDim){

			// if the offset is a sequence I know how to do this, otherwise
			// we're going to need a software update.
			if(!("sequence" in jvDim["vars"]["offset"].object))
				throw new ProdException(StreamExc.Server, 
					"Offset varible is not a sequence, not sure how to collapse into reference"
				);

			// Make sure we don't have a center variable already, that'll mess
			// stuff up.
			if("center" in jvDim["vars"])
				throw new ProdException(StreamExc.Server, 
					"Can not convert reference + offset to center. Center role already exists"
				);


			JsonValue jvCent = parseJson(toJson(jvDim["vars"]["reference"]));
			JsonValue jvOff  = jvDim["vars"]["offset"];

			// Check that the units of the sequence are the interval units of the
			// reference
			Units unitsRef = Units(jvCent["units"].str);
			Units unitsOff = Units(jvOff["units"].str);
			Units unitsInter = unitsRef.interval();
			if(unitsOff != unitsInter)
				throw new ProdException(StreamExc.Server, format!(
					"Ref+Offset collapse error: Offset units '%s' are not the interval "~
					"units for '%s', expected '%s'"
				)(unitsOff, unitsRef, unitsInter));
			
			// Note the sequence minval and interval can vary based on sequence semantic

			if("column" in jvCent){
				jvCent["column"]["minval"] = jvOff["sequence"]["minval"];
				jvCent["column"]["interval"] = jvOff["sequence"]["interval"];
			}
			else if ("packet" in jvCent){
				foreach(sPktId; jvCent["packet"]["channels"].object.byKey){
					jvCent["packet"]["channels"][sPktId]["seqref"] = "pkttime";
					jvCent["packet"]["channels"][sPktId]["minval"] = [jvOff["sequence"]["minval"]];
					jvCent["packet"]["channels"][sPktId]["interval"] = [jvOff["sequence"]["interval"]];
				}
			}
			else{
				throw new ProdException(StreamExc.Server, 
					"Ref+offset collapse error: reference variable does not "~
					"gather values from either a column or packet channel."
				);
			}

			// Now ditch the old reference and attach the new center
			jvDim["vars"].object.remove("reference");
			jvDim["vars"].object.remove("offset");
			jvDim["vars"]["center"] = jvCent;
		}

		private void _convertToSeqColumn(ref JsonValue jvVar){

			if((jvVar["shape"].array.length != 2)||(jvVar["shape"].array[1].integer < 2))
				throw new ProdException(StreamExc.Server, format!(
					"Can not convert squence with shape %s to a channel"
				)(jvVar["shape"].array));

			// Create a no-name column.  That means minval add to nothing in the DB
			jvVar["column"] = parseJson("{\"name\":\"_floatSeq\", \"enc\":\"LEreal\"}");
			jvVar["column"]["bytes"] = 4;
			jvVar["column"]["minval"] = jvVar["sequence"]["minval"];
			jvVar["column"]["interval"] = jvVar["sequence"]["interval"];
			jvVar.object.remove("sequence");
		}

		private void _flattenVars(ref JsonValue jvDs){

			// Determine if collapse is needed
			int nBigJs = 0;
			foreach(ref jvDatDim; jvDs["data"].object.byValue){
				foreach(ref jvVar; jvDatDim["vars"].object){
					if((jvVar["shape"].array.length > 1)&&(jvVar["shape"][1].integer > 1))
					++nBigJs;
				}
			}

			if(nBigJs < 2) // Nothing to do here, at most 1 table variable
				return;

			foreach(sCat; ["coords","data"]){
				// Collapse ref+offset sequence
				foreach(ref jvDim; jvDs[sCat].object){
					if(("reference" in jvDim["vars"])&&("offset" in jvDim["vars"]))
						_mergeRefAndOff(jvDim);
				}

				// Convert pure header sequences to "column" sources. These act like
				// packet channels but just rotate through the same value set over
				// an over for each new packet
				foreach(ref jvDim; jvDs[sCat].object){
					foreach(ref jvVar; jvDim["vars"].object){
						if("sequence" in jvVar)
							_convertToSeqColumn(jvVar);
					}
				}
				
				// Since all data values now come from real packet channels or 
				// pseudo db channels, remove the j value from all shapes and set
				// the i shape to 1
				foreach(ref jvDim; jvDs[sCat].object){
					foreach(ref jvVar; jvDim["vars"].object){
						jvVar["shape"] = JsonValue([1]);
					}
				}

				//  TODO: Shouldn't this go to "16" since there are 16 values per
				//        packet?
				jvDs["shape"] = JsonValue([1]); // And flatten the overall dataset
			}
		}
	}


	/* Returns true if a codec creation was handled, false otherwise.
	   Some variables don't need a codec and so the function returns 
	   true automatically for them.
	*/
	private bool _calCodecMaybe(
		ref JsonValue jvVar, ref JsonValue jvCal, string[] pPath
	){

		if(!("shape" in jvVar) || (jvVar["shape"].array[0].integer == 0)) 
			return true;

		// If I don't have a channel then I can't convert packet data
		if(!("packet" in jvVar) || !("channels" in jvVar["packet"]))
			return true;

		string sConfPath = pPath.join("/");

		auto encoding = calEncode(jvVar, jvCal, pPath);

		static if(SF == StreamFmt.v22){
			if(encoding[0] == "utf8")
				return false;
		}

		// Tell the var how it should encode itself.  This is stream output
		// format dependent
		Encoding tQLEnc = valEncode!SF(calEncode(jvVar, jvCal, pPath));

		// Create the calibrator
		// NOTE: This is backwards!  Calibrator should wrap a non-calibrated source!
		// 
		VarCalib calibrator = VarCalib(jvCal, sConfPath, chanEncode(jvVar, pPath));

		_varEncoders ~= [ 
			VarEncoder(jvVar, DATA, sConfPath, tQLEnc[0], tQLEnc[1], calibrator) 
		];

		return true;
	}

	private void _codecMaybe(ref JsonValue jvVar, string[] pPath, bool bCoord)
	{
		if(!("shape" in jvVar) || (jvVar["shape"].array[0].integer == 0)) 
			return;

		// If I don't have a channel then I can't convert packet data, and
		// if I don't have a DB column then I can't report per-packet data either
		if(!("column" in jvVar) && (
			!("packet" in jvVar) || !("channels" in jvVar["packet"]))
		)
			return;

		string sConfPath = pPath.join("/");

		// Tell the var how it should encode itself.  This is stream output
		// format dependent
		Encoding tEnc = valEncode!SF(chanEncode(jvVar, pPath));

		_varEncoders ~= [ VarEncoder(jvVar, bCoord, sConfPath, tEnc[0], tEnc[1]) ];
	}

	// Return list of all Level0 IDs I can read something from
	public int[] idLevel0()
	{
		// Ask my var codects which L0 packet IDs they care about
		int[] pIds;
		foreach(ref encoder; _varEncoders){
			foreach(int nL0Id; encoder.idLevel0())
				if(!pIds.canFind(nL0Id)) pIds ~= [nL0Id];
		}

		return pIds;
	}

	/++ Read from set of segmented level0 packets +/
	public bool readPkts(L0PKT[] segSet)
	{
		// There is an upstream de-segmentor that can handle these, no need to do it here.
		throw new Exception("Extracting data from segmented packet sets is not supported here.");
	}

	/++ Read from a single level 0 packet +/
	public bool readPkt(ref L0PKT l0Pkt){

		// Tell all my codecs to ingest a packet.  If any of them said they
		// read something return true.
		bool bAny = false;
		foreach(ref encoder; _varEncoders){
			if(encoder.readPkt(l0Pkt)) 
				bAny = true;
		}

		return bAny;
	}

	/++ Write packets, "shape" items at a time until the all encoders have
	 + no more ready data.  
	 +
	 + There is no upper limit on the number of packets output, but *all* 
	 + encoders must run out of data at the same time.
	 +
	 + proceed with header if first call 
	 +/
	public bool writePackets(ref Appender!(ubyte[]) buf){

		// Check to see if any of my packet variables have data, if any of
		// them do, write a packet for all the parameters, using fill for
		// the ones that aren't present.

		// Also, write the header if you haven't yet
		if(!_headerSet){
			buf.put(_pHeader);
			_headerSet = true;
			if(_varEncoders.length == 0)
				return true;
		}

		// Iterate till the number of ready encoders drops to 0
		PktBuf!(USE_HEAP, SF) packet;
		int nPktsWritten = 0;

		// Sequence encoders can produce an infinite number of values at least
		// one non-sequence encoder must be present to get the number of ready
		// packets

		int nReadyPkts = -1;
		int nVarReady = -1;
		foreach(ref var; _varEncoders){
		 	nVarReady = to!int(var.readyPackets());
		 	if(nVarReady > -1){
		 		nReadyPkts = nVarReady;
		 		nVarReady = -1;
		 		break;
		 	}
		}
		if(nReadyPkts == -1)
			throw new ProdException(StreamExc.Server, format!(
				"None of the variable encoders produce non-sequence data. "~
				"Dataset encoder %d:%s has no way to determine when a input "~
				"packet is finished."
			)(_pktId, _name));
		

		while(nReadyPkts > 0){
	
			packet.clear();
			packet.tag(TagType.Pd, _pktId);

			bool bHasNonFillData = false;
			foreach(ref var; _varEncoders){

				// To recap:
				//
				//   ds_var_t.shape defines the num values expected per out-packet 
				//
				//   ds_var_chan_t.items defines how many values are provided per in-packet
				//
				// The number of valid packets a encoder can provide for one input read is:
				//
				//   items / shape
				//
				// However, sometimes a particular input packet just doesn't provide the
				// data we need.  In that case the number of ready packets is:
				//
				//   encoder.readyPackets()  ==>  items / shape  ==>  0
				//
				// encoder.encode() still works, it just encodes shape number of fill items.
				
				nVarReady = to!int(var.readyPackets());

				if((nVarReady != 0)&&(nVarReady != -1) && (nVarReady != nReadyPkts)){
					throw new ProdException(StreamExc.Server, format!(
						"Expected %d ready packets from codec %s, instead it has %d"
					)(
						nReadyPkts, var.name(), nVarReady
					));
				}

				if( (var.encode!SF(packet) > 0) && var.isData)
					bHasNonFillData = true;
			}

			if(bHasNonFillData){
				ubyte[] pDebug = packet.bytes();
				buf.put(pDebug);
				++nPktsWritten;
			}

			// If rank reduction is enabled, shape may have been collapsed to 1
			// value, thus jacking up items/shape, aka  nReadyPkts.  In that case
			// we'll have to go around again.
			--nReadyPkts;
		}

		return (nPktsWritten > 0);
	}
private:
static if(SF == StreamFmt.v30){

	////////////////////////////////////////////////////////////////////////////
	//                        das3 headers                                    //
	////////////////////////////////////////////////////////////////////////////

	void _mkHeader(ref JsonValue jvDs, Property[] pSubst, bool bCalib){

		PktBuf!(USE_HEAP, SF) packet;
		packet.tag(TagType.Hx, _pktId);

		// 1: Open the dataset element
		string sDs = jvDs["name"].str;

		packet.writef!"\n<dataset name=\"%s\" plot=\"%s\" rank=\"%d\" %s>\n"(
			sDs, jvDs["plot"].str, jvDs["shape"].array.length, _shape(jvDs["shape"])
		);
		
		// 2: Write dataset properties
		if("properties" in jvDs){
			packet.write("  <properties>\n".rep);

			Property[] pProps = jvDs["properties"].array.map!(jv => Property(jv)).array;
			_valSubstitute(pProps, pSubst);

			foreach(ref prop; pProps)
				packet.writef!"%s%s\n"("    ", prop.toXmlStr!SF());

			packet.write("  </properties>\n".rep);
		}

		// 3: Write coordinates in order, make sure all coordinates are written
		long nCoords = jvDs["coords"].object.length;
		long nCoMade = 0;
		foreach(sAxis; aCoOrder){
			if(! _hasAxisCoord(sAxis, jvDs["coords"])) continue;
			string sParam = _getAxisCoord(sAxis, jvDs["coords"]);

			if(sParam in jvDs["coords"]){
				_makeParam(
					COORD, [_name, "coords", sParam], jvDs["coords"][sParam], packet,
					pSubst, bCalib
				);
				++nCoMade;
			}
		}
		if(nCoMade != nCoords){
			throw new ProdException(StreamExc.Server, format!(
				"Dataset %s has %d coordinates, but only %d were written"
			)(_name, nCoords, nCoMade));
		}

		// 4: Write the data in order
		if("data" in jvDs){
			foreach(jv; jvDs["order"].array)
				_makeParam(
					DATA, [_name, "data", jv.str], jvDs["data"][jv.str], packet,
					pSubst, bCalib
				);
		}

		// 5: Element end, and header save
		packet.write("</dataset>\n".rep);
		
		_pHeader = packet.bytes().array;
	}

	/* make calibration das properties ************************************** */

	Property[] _makeCalVarProps(string sPhysDim, ref JsonValue jvCal)
	{
		Property[] pProps;

		if(!("calType" in jvCal)) return pProps;

		string[string] mTypes = [
			"poly":"Polynomial",
			"linerp":"Linear Interpolation",
			"linerp_t":"Linear Interpolation",
			"map":"Lookup Table",
			"map_t":"Lookup Table"
		];

		string sCalType = jvCal["calType"].str;
		pProps = [ Property("calType", 
			(sCalType in mTypes) ? mTypes[sCalType] : sCalType
		) ];

		string[] pCalInfo = makeCalInfo(sPhysDim, jvCal);
		if(pCalInfo.length > 1)
			pProps ~= [ Property("calInfo", pCalInfo, ";") ];

		else if(pCalInfo.length > 0)
			pProps ~= [ Property("calInfo", pCalInfo[0]) ];

		if("extsrc" in jvCal) pProps ~= [Property("calSource", jvCal["calSource"].str)];
		if("extdate" in jvCal)pProps ~= [Property("calSrcDate",jvCal["calSrcDate"].str)];

		return pProps;
	}

	/* make an indivdual parameter ****************************************** */

	void _makeParam(PK)(
		bool bCoord, string[] pPath, ref JsonValue jvParam, ref PK packet, 
		Property[] pSubst, bool bTryCalib = false
	){
		string sPhysDim = jvParam["physDim"].str;

		string sParam = pPath[$-1];
		
		// Write the header for this parameter
		if(bCoord){
			string sAxis = jvParam["axis"].str;
			packet.writef!"  <coord axis=\"%s\" name=\"%s\" physDim=\"%s\">\n"(
				sAxis, sParam, sPhysDim
			);	
		}
		else
			packet.writef!"  <data name=\"%s\" physDim=\"%s\">\n"(sParam, sPhysDim);

		// TODO: handle the case where center is calibrated but the center 
		//       varible dosen't exist.  Since we can't garuntee that
		//       cal(ref) + cal(offest) = cal(center)
		//       we have to *replace* the ref & offest with higher rank
		//       center variable (i.e. a cal on the outer join.)

		// Write the properties
		Property propFill;

		if(("properties" in jvParam)&&(jvParam["properties"].array.length > 0)){
			Property[] pProps = jvParam["properties"].array.map!(jv => Property(jv)).array;
			_valSubstitute(pProps, pSubst);

			// Pull out the fill property if we have one, it goes inline for das3
			if(_hasProp(jvParam["properties"], "fill")){
				propFill = Property(_getProp(jvParam["properties"], "fill"));
				pProps = pProps.filter!(p => p.name != "fill").array;
			}

			// Use less space if only one property
			if(pProps.length == 1){
				packet.writef!"    <properties>%s</properties>\n"(pProps[0].toXmlStr!(StreamFmt.v30));
			}
			else{
				if(pProps.length > 0){
					packet.write("    <properties>\n      ".rep);
					packet.write( 
						pProps
							.map!(p => p.toXmlStr!(StreamFmt.v30))
							.join("\n      ").rep
					);
					packet.write("\n    </properties>\n".rep);
				}
			}
		}

		foreach(sUse; jvParam["vars"].object.byKey()){
			JsonValue jvVar = jvParam["vars"][sUse];
			JsonValue jvCal;  // starts as null DON'T use jvCal = null
			                  // because that changes the type to .object (tag 0x6)

			bool bCalib = bTryCalib && ("cals" in jvParam) && (sUse in jvParam["cals"]);
			Property[] pCalProps;

			bool bScalar = (jvVar["varType"].str == "scalar");
			int nComp = 1;
			if("components" in jvVar) nComp = jvVar["components"].array.length.to!int;

			// Select things that change based on quicklook, or not quicklook
			string sUnits = jvVar["units"].str;
			string sSemantic = jvVar["semantic"].str;
			string sValTerm;
			string sSystem = "cartesian";
			string sDirs;
			string sFrameAttr;  // uncalibrated vectors are frameless, see below
			string sOrigin;     // non-empty for positions
			string sFixedAttr;
			string sSurfAttr;
			if(bCalib){
				jvCal = jvParam["cals"][sUse];
				sUnits = jvCal["units"].str;
				sSemantic = jvCal["semantic"].str;
				if(sSemantic == "string"){
					if("valTerm" in jvCal) sValTerm = jvCal["valTerm"].str;
				}

				// Calibration can turn a scalar into a set of vectors!!!
				// stderr.writeln(format!"Dude now I'm a %s"(jvCal["varType"].str));
				bScalar = (jvCal["varType"].str == "scalar");

				pCalProps = _makeCalVarProps(sPhysDim, jvCal);

				if(!bScalar){
					sSystem = jvCal["system"].str;
					nComp = jvCal["components"].array.length.to!int;
					sDirs = jvCal["components"]
						.array
						.map!(jv => to!string(jv["dir"].integer))
						.array
						.join(";");

					// das3 units always describe the radius, angles are implicitly
					// degrees.  An angles-only directions have an implied unit radius,
					// so ditch the degrees
					if(["spherical","centric"].canFind(sSystem) 
						&& !sDirs.split(";").canFind("0") && _isDegrees(sUnits)
					)
						sUnits = "";

					if("frame" in jvCal){
						JsonValue jvFrm = jvCal["frame"];
						sFrameAttr = format!" frame=\"%s\""(jvFrm["name"].str);
						pCalProps ~= _makeFrameInfo(jvFrm);

						// A frame entry with an origin makes this a position
						if("origin" in jvFrm) sOrigin = jvFrm["origin"].str;
						if("surface" in jvFrm)
							sSurfAttr = format!" surface=\"%s\""(jvFrm["surface"].str);

						// Rotation with the origin is only known when the origin is the
						// frame's own body, otherwise leave it unsaid.
						if(sOrigin.length && ("refBody" in jvFrm) && ("bodyFixed" in jvFrm)
							&& (jvFrm["refBody"].str == sOrigin)
						)
							sFixedAttr = format!" fixed=\"%s\""(jvFrm["bodyFixed"].boolean);
					}
				}
			}
			else{
				// Raw counts from a multi-axis sensor can be a vector,
				// but the frame is unknown for uncalibrated output
				if(!bScalar){
					nComp = jvVar["components"].array.length.to!int;
					foreach(i;0..nComp){
						if(i > 0) sDirs ~= ";";
						sDirs ~= format!"%d"(i);
					}
				}
			}

			// Set a storage type for header and text values.  Since these aren't in a 
			// packet, client would have to infer a type otherwise.
			string sStorage="";
			if(("values" in jvVar) || ("sequence" in jvVar)){
				switch(sSemantic){
				case "bool":    sStorage="storage=\"byte\" ";   break;
				case "integer": sStorage="storage=\"long\" ";   break;
				case "real":    sStorage="storage=\"double\" "; break;
				case "string":  sStorage="storage=\"string\" "; break;
				case "datetime":
					if(sUnits == "TT2000")   sStorage = "storage=\"long\" ";
					else if(sUnits == "UTC") sStorage = "storage=\"struct\" ";
					else sStorage = "storage=\"double\" ";
					break;
				default:
					throw new ProdException(StreamExc.Server, format!(
						"Variable %s/%s has an unknown semantic type: %s"
					)(pPath.join("/").array, sUse, sSemantic));
					//break;
				}
			}

			// Strings are byte runs in das3, not a simple scalar, current
			// das-stream spec doesn't allow for string data in <values> elements.
			// Could be considered a bug in das2C ! -cwp
			bool bBytes = (sSemantic == "string");
			if(bBytes){
				if(("values" in jvVar) || ("sequence" in jvVar))
					throw new ProdException(StreamExc.Server, format!(
						"Variable %s/%s: das3 strings must come from packet data, not "~
						"header values"
					)(pPath.join("/"), sUse));
				packet.writef!"    <bytes use=\"%s\" %s>\n"(sUse, _shape(jvVar["shape"]));
			}
			else if(bScalar){
				packet.writef!"    <scalar use=\"%s\" semantic=\"%s\" %s%s units=\"%s\">\n"(
					sUse, sSemantic, sStorage, _shape(jvVar["shape"]), sUnits
				);
			}
			else{
				packet.writef!(
					"    <composite intern=\"%d\" use=\"%s\" semantic=\"%s\" %s%s units=\"%s\">\n"
				)(
					nComp, sUse, sSemantic, sStorage, _shape(jvVar["shape"]), sUnits
				);
			}

			// Add properties that apply to *this specific variable (use)* not the
			// dimension as a whole
			if((pCalProps.length > 0)||("properties" in jvVar)){
				packet.write("      <properties>\n        ".rep);

				if("properties" in jvVar){
					Property[] pVProps = jvVar["properties"].array.map!(jv => Property(jv)).array;
					_valSubstitute(pVProps, pSubst);
					packet.write( 
						pVProps.map!(p => p.toXmlStr!(StreamFmt.v30)).join("\n        ").rep
					);
				}

				if(pCalProps.length > 0)
					packet.write( 
						pCalProps.map!(p => p.toXmlStr!(StreamFmt.v30)).join("\n        ").rep
					);
				packet.write("\n      </properties>\n".rep);
			}

			// Mathematical formalisms, these go after properties and before data.
			// All datetimes are affine (points), not just plain linear values.
			if(!bScalar && sOrigin.length)
				packet.writef!(
					"      <ops kind=\"position\" body=\"%s\"%s%s system=\"%s\" sysorder=\"%s\"/>\n"
				)(sOrigin, sFrameAttr, sSurfAttr ~ sFixedAttr, sSystem, sDirs);
			else if(!bScalar)
				packet.writef!"      <ops kind=\"vector\"%s system=\"%s\" sysorder=\"%s\"/>\n"(
					sFrameAttr, sSystem, sDirs
				);
			else if(sSemantic == "datetime")
				packet.write("      <ops kind=\"point\"/>\n".rep);

			// Data can be header values, a sequence, or packet data

			if("values" in jvVar){
				
				packet.write("      <values>\n".rep);

				string[] pVals;
				if(bCalib){
					pVals = _calHdrValues(
						pPath ~[sUse], jvParam["vars"][sUse], jvParam["cals"][sUse]
					);
				}
				else{
					pVals = jvVar["values"].array
					.map!(jv => jv.floating)
					.map!(f =>  format!"%.6e"(f))
					.array;
				}

				packet.writef!"        %s\n"(   // Make a nice number of values per row.
					pVals.chunks(6)
						.map!(a => a.join("; "))
						.join(";\n        ")
				);

				packet.write("      </values>\n".rep);
			}
			else if ("sequence" in jvVar){
				if(bCalib){
					double[] pRVals = _genSequence(
						jvVar["semantic"].str, jvVar["sequence"], jvVar["shape"]
					);
					string[] pVals = _calHdrValues(
						pPath ~[sUse], jvParam["vars"][sUse], 
						jvParam["cals"][sUse], pRVals
					);

					packet.write("      <values>\n".rep);
					packet.writef!"        %s\n"(   // Make a nice number of values per row.
					pVals.chunks(6)
						.map!(a => a.join("; "))
						.join(";\n        ")
					);
					packet.write("      </values>\n".rep);
				}
				else{
					packet.writef!("      <sequence minval=\"%s\" interval=\"%s\" />\n")(
						jvVar["sequence"]["minval"].jval!string, 
						jvVar["sequence"]["interval"].jval!string
					);
				}
			}
			else{

				// Pick a variable encoding based on the channel encoding
				Encoding encoding ; 
				if(!jvCal.isNull){
					encoding = valEncode!(StreamFmt.v30)(calEncode(
						jvVar, jvCal, pPath ~[sUse]
					));
				}
				else{
					encoding = valEncode!(StreamFmt.v30)( chanEncode(jvVar, pPath ~ [sUse]) );
				}

				string sFill;

				if(propFill.name.length){
					sFill = format!"fill=\"%s\""(propFill.value);
				}
				else{
					sFill = format!"fill=\"%s\""(fillValue!(StreamFmt.v30)(
						jvVar, encoding[0], encoding[1]
					));
				}
			
				string sEnc = encoding[0];
				// We're going to stream everything as little endian to make it easier on
				// most clients
				if(sEnc[0..2] == "BE")
					sEnc = "LE" ~ sEnc[2..$];

				long nItems = ("packet" in jvVar) ? jvVar["packet"]["numItems"].integer : 1;

				string sItemBytes = (encoding[1] < 0) ? "*" : format!"%d"(encoding[1]);
				string sValTermAttr = "";
				if(encoding[1] < 0){
					sItemBytes = "*";
					if(sValTerm.length > 0){
						// Only allow the das3-stream schema terminator set
						if((sValTerm.length != 1) || (sValTerm[0] < ' ') || (sValTerm[0] > '~')
							|| `()<>[]{}\&"`.canFind(sValTerm[0])
						)
							throw new ProdException(StreamExc.Server, format!(
								"%s/%s: '%s' is not a legal das3 valTerm"
							)(pPath.join("/"), sUse, sValTerm));
						sValTermAttr = format!" valTerm=\"%s\""(sValTerm);
					}
				}

				packet.writef!("      <packet numItems=\"%d\" itemBytes=\"%s\" encoding=\"%s\"%s %s/>\n")(
					nItems * nComp, sItemBytes, encoding[0], sValTermAttr, sFill
				);
			}

			if(bBytes) packet.write("    </bytes>\n".rep);
			else if(bScalar) packet.write("    </scalar>\n".rep);
			else packet.write("    </composite>\n".rep);
		}

		if(bCoord)
			packet.write("  </coord>\n".rep);
		else
			packet.write("  </data>\n".rep);
	}
}
else{

	////////////////////////////////////////////////////////////////////////////
	//                        das2 headers                                    //
	////////////////////////////////////////////////////////////////////////////

	
	void _mkHeader(ref JsonValue jvDs, Property[] pSubst, bool bCalib){

		// The codec definition to das2 logic:
		//   The codec max dataset rank is 2
		//   The coords in das2 are: x, yTags, y
		//   The data in das2 are:   y, yscan, z
		//
		// Here's the coordinate patterns that convert to das2
		//    X shape [*] -> <x> <y (data)>
		//    X shape [*,N] -> <x> <yscan yTags=xOffsets, data=Y >
		//    Y shape [*]   -> <x> <y> <z (data)>
		//    y shape [0,N]  -> <x> <yscan data=Z>
		//    y shape [*,N] -> <x> <y = yRef ><yscan yTags=yOffsets data=Z>
		//
		// If there is a Z *coordinate*, it can't convert to das2. Z data are okay

		long[] pDsShape = jvDs["shape"].array.map!(jv => jv.integer).array;

		if(pDsShape.length > 2){
			throw new ProdException(StreamExc.Server, format!(
				"Dataset %s is rank %d, direct output to das2 is not possible."~
				" Instead run the das3 output through a rank reduction stream "~
				"procssor."
			)(_name, pDsShape.length));
		}

		foreach(ref jvCoord; jvDs["coords"].object.values()){
			if(["z","ρ","θ","r","φ","a"].canFind(jvCoord["axis"].str)){
				throw new ProdException(StreamExc.Server, format!(
					"'%s' coordinate present, codec output is not das2 compatable."~
					" For das2 clients, run das3 output through a coordinate "~
					"reduction program first."
				)(jvCoord["axis"].str));
			}
		}

		// passed das2 restriction checks
		PktBuf!(USE_HEAP, SF) packet;
		packet.tag(TagType.Hx, to!ushort(jvDs["pktId"].str));

		packet.write("\n<packet>\n".rep);
	
		// <x><y> Coord output: Needs an X or Y center or reference variable
		foreach(sAxis; ["x","y"]){

			if(! _hasAxisCoord(sAxis, jvDs["coords"])) continue;
			string sParam = _getAxisCoord(sAxis, jvDs["coords"]);
			JsonValue jvAx = jvDs["coords"][sParam];

			if(("center" in jvAx["vars"])||("reference" in jvAx["vars"])){
				string sUse = ("center" in jvAx["vars"]) ? "center" : "reference";

				JsonValue jvCent = jvAx["vars"][sUse];

				// das2 conflates axis dimensions and physical dimensions (common 
				// mistake).  If the y coordinate is not a function of the record
				// index then it won't be an independent variable but will instead
				// be "sucked into" the ytags alone.
				if(jvCent["shape"].array[0].integer == 0)
					continue;
				
				Encoding encCent = valEncode!(StreamFmt.v22)(
					chanEncode(jvCent, [_name, "coords", sParam, sUse])
				);
				
				string sUnits = jvCent["units"].str;

				if(sAxis == "y") _bNoHoist = true;  // no frame for coordinates in das2
				packet.writef!"  <%s name=\"%s\" units=\"%s\" type=\"%s\">\n"(
					sAxis, jvAx["physDim"].str, legacyUnits(sUnits), 
					legacyEncode(encCent)
				);
	
				// If I have any properties, write them
				if("properties" in jvAx){
					string sProps = legacyProps(jvAx["properties"], sAxis, pSubst, "    ");
					if(sProps.length > 0){
						packet.write(sProps.rep);
					}
				}
				packet.writef!"  </%s>\n"(sAxis);
			}
		}

		// <yscan Coord output (aka tags): Needs an X or Y offset, or a Y center
		// that is not a function of the stream index.  Since coordinates and data
		// are mixed together in a yscan, just save off the coordinates.
		string sYScanCoords;
		Property[] pYProps;

		if(pDsShape.length > 1){  // No Y tags unless dataset is rank 2

			foreach(sAxis; ["x","y"]){
				if(! _hasAxisCoord(sAxis, jvDs["coords"])) continue;
				string sParam = _getAxisCoord(sAxis, jvDs["coords"]);
	
				JsonValue jvAx = jvDs["coords"][sParam];
	
				JsonValue jvTags;
				string sUse;
				if("offset" in jvAx["vars"]){
					jvTags = jvAx["vars"]["offset"];
					sUse = "offset";
				}
				else{
					if((sAxis == "y") && ("center" in jvAx["vars"])){
						jvTags = jvAx["vars"]["center"];
						sUse = "center";
					}
				}
	
				if(jvTags.isNull) continue;
	
				// We have "y" (*cough* "sometimes x" *cough*) tags, get an info string
				if("values" in jvTags){
					sYScanCoords = format!"nitems=\"%d\" yUnits=\"%s\" yTags=\"%s\""(
						jvTags["values"].array.length, jvTags["units"].str, 
						jvTags["values"].array.map!(jv => jv.floating).map!(f => format!"%.6e"(f)).join(",")
					);
				}
				else if ("sequence" in jvTags){
					sYScanCoords = format!(
						"nitems=\"%d\" yUnits=\"%s\" yTagMin=\"%s\" yTagInterval=\"%s\""
					)(
						jvTags["shape"].array[1].integer, jvTags["units"].str, 
						jvTags["sequence"]["minval"].jval!string, 
						jvTags["sequence"]["interval"].jval!string
					);
				}
				else{
					throw new ProdException(StreamExc.Server, format!(
						"Can't encode %s/coords/%s/%s, das2 doesn't support these data in packets"
					)(_name, sAxis, sUse));
				}
	
				// This axis properties are going to end up in the yScan
				if((sAxis == "y")&&("properties" in jvAx)){
					pYProps = jvAx["properties"].array.map!(jv => Property(jv)).array;
				}
			}
		}

		// If the data has a shape of [-1], it goes in Y (unless we have Y center coords,
		// that are also shape [-1] then it goes in Z).  
		// If it has a shape of [0, fixed] it goes in y scan, unless it's a vector.
		//
		//   All vectors get broken down into
		if("data" in jvDs){

			// Have to output these according to the Dataset ordering parameter
			foreach(jvName; jvDs["order"].array){
				string sParam = jvName.jval!string;
				if(!(sParam in jvDs["data"]))
					continue;

				JsonValue jvParam = jvDs["data"][sParam];
				JsonValue jvCent  = jvDs["data"][sParam]["vars"]["center"];
				long[] pShape = jvCent["shape"].array.map!(jv => jv.integer).array;

				// See if there is a calibration for this variable
				JsonValue jvCal;
				if(bCalib && ("cals" in jvParam) && ("center" in jvParam["cals"])){
					jvCal = jvParam["cals"]["center"];

					// Hack in the calibration units for the label.  This is a bad
					// idea, as display tools should handle this, but since it's legacy
					// das2 stuff go ahead.  Those tools are unlikely to be updated
					if("units" in jvCal)
						_propUnitsToLbl(jvParam, "label", jvCal["units"].str);
				}
				
				// Value to string calibrations don't work in das2.  For those act as
				// if there was no calibration data
				Encoding encCent;
				bool bHaveCal = (! jvCal.isNull()) && (jvCal["semantic"].str != "string");
				if(!bHaveCal)
					encCent = valEncode!(StreamFmt.v22)(
						chanEncode(jvCent, [_name, "data", sParam, "center"])
					);
				else
					encCent = valEncode!(StreamFmt.v22)(
						calEncode(jvCent, jvCal, [_name, "data", sParam, "center"])
					);

				// Don't allow a hand-written property named 'frame' to override the
				// frame entry for the variable.
				string sFrmKey;
				if(bHaveCal && (jvCal["varType"].str != "scalar") && ("frame" in jvCal)){
					JsonValue[] aFrm = _das2FrameProps(jvCal["frame"]);
					sFrmKey = JsonValue(aFrm).toString();
					string[] aNames = aFrm.map!(jv => jv["name"].str).array;
					JsonValue[] aProps = jvParam["properties"].array
						.filter!(jv => !aNames.canFind(jv["name"].str)).array;
					foreach(ref jv; aFrm){
						Property p = Property(jv);
						string sVal = p.value;
						_addAxis(p, "y");
						if(!pSubst.canFind!(s => (s.name == p.name) && (s.value == sVal)))
							aProps ~= jv;
					}
					jvParam["properties"] = JsonValue(aProps);
				}

				string sType = legacyEncode(encCent);

				string sUnits = bHaveCal ? jvCal["units"].str : jvCent["units"].str;

				// If the properties array doesn't already have a fill value, slide
				// in our automatically determined fill values, these are always doubles
				// for das2
				if(!_hasProp(jvParam["properties"], "fill")){
					jvParam["properties"].array ~= [
						parseJson(format!`{"name":"fill","value":"%s","type":"real"})`(
							fillValue!(StreamFmt.v22)(jvCent, encCent[0], encCent[1])
						))
					];
				}
				else{
					// Make sure all fill values in das2 streams are reals
					_getProp(jvParam["properties"], "fill").object["type"] = "real";
				}

				// We're a yscan, it's the only table type
				int nDims = pShape.map!(a => a != 0 ? 1 : 0).sum;

				if(nDims > 1){
					_bNoHoist = true;
					packet.writef!"  <yscan name=\"%s\" type=\"%s\" zUnits=\"%s\" %s>\n"(
						sParam, sType, sUnits, sYScanCoords
					);

					if((("properties" in jvParam)&&(jvParam["properties"].array.length > 0))||
						(pYProps.length > 0)){
						packet.write("    <properties\n".rep);

						if(pYProps.length > 0){

							_valSubstitute(pYProps, pSubst);
							packet.writef!"      %s\n"(
								pYProps
									.map!(p => _info2Summary(p))
									.map!(p => p.toXmlStr!(StreamFmt.v22)("y"))
									.join("\n      ")
							);
						}

						if(("properties" in jvParam)&&(jvParam["properties"].array.length > 0)){
							
							Property[] pZProps = jvParam["properties"].array
								.map!(jv => Property(jv)).array;

							_valSubstitute(pZProps, pSubst);
							packet.writef!"      %s"(
								pZProps
									.map!(p => _info2Summary(p))
									.map!(p => p.toXmlStr!(StreamFmt.v22)("z"))
									.join("\n      ")
							);
						}
						packet.write("\n    />\n".rep);
					}
					
					packet.write("  </yscan>\n".rep);
				}
				else{

					// If I already have a Y axis, then this must be the Z axis
					string sAxis = "y";
					if(_hasAxisCoord("y", jvDs["coords"])){
						string sYParam = _getAxisCoord("y", jvDs["coords"]);
						if(("center" in jvDs["coords"][sYParam]["vars"]) &&
							(jvDs["coords"][sYParam]["vars"]["center"]["shape"][0].integer == 1)){
							sAxis = "z";
						}
					}
					if(sAxis == "y") _aPlaneFrm ~= sFrmKey;
					else _bNoHoist = true;

					// Single "item" per packet, but if vector split into components
					if("components" in jvCent){
						foreach(jvComp; jvCent["components"].array){
							
							packet.writef!"  <%s name=\"%s\" type=\"%s\" units=\"%s\" >\n"(
								sAxis, jvComp["name"].str, sType, sUnits
							);

							// I guess just repeat the properties over and over.  Don't know where
							// they go in das2 since it has no concept of either a variable group 
							// or a vector.
							if("properties" in jvParam){

								// Override the label property so that components are identified
								foreach(ref jvProp; jvParam["properties"].array){
									if(jvProp["name"].str == "label"){
										jvProp["value"] = jvComp["name"].str;
										break;
									}
								}
						
								string sProps = legacyProps(jvParam["properties"], sAxis, pSubst, "    ");
								if(sProps.length > 0)
									packet.write(sProps.rep);
							}
							packet.writef!"  </%s>\n"(sAxis);
						}
					}
					else{
						packet.writef!"  <%s name=\"%s\" type=\"%s\" units=\"%s\">\n"(
							sAxis, sParam, sType, sUnits
						);

						if("properties" in jvParam){
							string sProps = legacyProps(jvParam["properties"], sAxis, pSubst, "    ");
							if(sProps.length > 0)
								packet.write(sProps.rep);
						}

						packet.writef!"  </%s>\n"(sAxis);
					}
				}
			}
		} // if data

		packet.write("</packet>\n".rep);

		_pHeader = packet.bytes().array;
	}
}

} // end DsCodec

/* ************************************************************************* */
/* Helpers */

T propVal(T)(ref JsonValue jvArray, string sName, T missing = T.init)
{
	foreach(ref jv; jvArray.array){
		if(jv["name"].str == sName){
			return to!T(jv["value"].str);
		}
	}

	return missing;
}

/* das streams have no frame registry, so whatever no kernel would say about a
   frame rides along as prose in a frameInfo property */
Property[] _makeFrameInfo(ref JsonValue jvFrm)
{
	string[] aSentences;
	if("summary" in jvFrm){
		// Summaries are written as phrases, but a sentence follows here
		string sSum = jvFrm["summary"].str;
		if(sSum.length && (sSum[$-1] != '.')) sSum ~= ".";
		aSentences ~= sSum;
	}

	// Unknown rotation is left unsaid rather than guessed
	if(("refBody" in jvFrm) && ("bodyFixed" in jvFrm)){
		aSentences ~= jvFrm["bodyFixed"].boolean ? format!"%s is fixed in orientation to body %s."(
			jvFrm["name"].str, jvFrm["refBody"].str
		) : format!"%s is centered on body %s but does not rotate with it."(
			jvFrm["name"].str, jvFrm["refBody"].str
		);
	}
	if(aSentences.length == 0) return [];
	return [ Property("frameInfo", aSentences.join("  ")) ];
}

/* das2 has no <ops>, so a calibrated vector's frame entry can only ride along
   as properties, the caller adds the axis prefix */
JsonValue[] _das2FrameProps(ref JsonValue jvFrm)
{
	JsonValue[] aProps = [JsonValue(["name":"frame", "value":jvFrm["name"].str])];
	foreach(p; _makeFrameInfo(jvFrm))
		aProps ~= JsonValue(["name":p.name, "value":p.value]);

	// Positions are just hints too, das2 can't put one in an <x> plane so they
	// land in <y> planes like any other vector.
	if("origin" in jvFrm){
		string sOrigin = jvFrm["origin"].str;
		aProps ~= JsonValue(["name":"origin", "value":sOrigin]);
		if("surface" in jvFrm)
			aProps ~= JsonValue(["name":"surface", "value":jvFrm["surface"].str]);
		if(("refBody" in jvFrm) && ("bodyFixed" in jvFrm) && (jvFrm["refBody"].str == sOrigin))
			aProps ~= JsonValue(["name":"fixed", "type":"bool",
				"value":(jvFrm["bodyFixed"].boolean ? "true" : "false")
			]);
	}
	return aProps;
}

ref Property _info2Summary(ref Property p){
	if(p.name == "info")
		p.name = "summary";
	return p;
}

ref Property _addAxis(ref Property p, string sAxis){
	p.name = format!"%s%s%s"(sAxis, p.name[0..1].toUpper(), p.name[1..$]);
	return p;
}

string legacyUnits(string sUnits){
	// TODO:  Work this in with standard calibration info!
	// 
	// Note: AP doesn't read tt2000 here, so if you detect those time units
	//       and switch them, they will be auto converted in VarEncoder.encode()
	//
	// This say AGAIN that encoders should produce var headers, not the
	// other way around.
	//
	if(sUnits == "TT2000") return "us2000";
	else return sUnits;
}

/++ Turn a json properties array into a legacy properties string 
 + Also maps some common codec property names to das property names
 +/
string legacyProps(ref JsonValue jvProps, string sAxis, Property[] pSubst, string sIndent)
{
	
	if(jvProps.array.length == 0)
		return "";

	Property[] pProps = jvProps.array.map!(jv => Property(jv)).array;
	_valSubstitute(pProps, pSubst);

	auto rStrings = pProps
		.map!(p => _addAxis(p, sAxis))
		.map!(p => _info2Summary(p))
		.map!(p => p.toXmlStr!(StreamFmt.v22));

	// Short style if few properties
	if(jvProps.array.length < 3)  
		return format!"%s<properties %s/>\n"(sIndent, rStrings.join("  "));
	
	// Longer style for longer lists
	else
		return format!"%s<properties\n%s  %s\n%s/>\n"(
			sIndent, sIndent, rStrings.join(format!"\n%s  "(sIndent)), sIndent
		);
}

void _propUnitsToLbl(ref JsonValue jvParam, string sName, string sUnits)
{
	if("properties" in jvParam){
		foreach(ref jvProp; jvParam["properties"].array){
			if(jvProp["name"].str == sName){
				jvProp["value"] = format!"%s (%s)"(jvProp["value"].str, sUnits);
			}
			break;
		}
	}
	else{
		jvParam["properties"] = parseJson(
			format!`[{"name":"label","value":"%s"}]`(sUnits)
		);
	}
}

bool _isDegrees(string sUnits){
	return ["deg","degree","degrees","°"].canFind(sUnits);
}

string _shape(ref JsonValue jvShape){
	long[] pShape = jvShape.array.map!(jv => jv.integer).array;
	string sShape = " index=\"";

	foreach(i; 0..pShape.length){
		if(i < 1){
			if(pShape[0] > 1L)
				throw new ProdException(StreamExc.Server, format!(
					"Expected 0 or 1 shape of variable data in each packet, not %d"
				)(pShape[0]));
			sShape ~= (pShape[0] == 1) ? "*" : "-";
		}
		else{
			sShape ~= ";";
			// A -1 after the first position indicates a variable number of items/packet
			sShape ~= (pShape[i] == VAR_ITEM_LEN) ? 
				"*" : ( pShape[i] == 0 ? "-" : to!string(pShape[i]) );
		}
	}
	sShape ~="\"";

	return sShape.length > 1 ? sShape[1..$] : "";
}
