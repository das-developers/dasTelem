/++ Invidudual data channel transformers +/

module dastelem.encode;

import std.algorithm: map;
import std.array:     array;
import std.bitmanip:  write;
import std.conv:      to;
import std.format:    format;
import std.json:      JSONValue;

import das2.producer: LE, BE, ProdException, StreamExc, StreamFmt;

// Hack
import das2.units:   UNIT_TT2000, UNIT_US2000;

import das2.log:      debugf;

import dastelem.dtypes: jval, dval, EncodingType, encodingType;
import dastelem.packet: isUsableL0Pkt;
import dastelem.decode: ChanDecoder;

alias JsonValue = JSONValue;


// Write the fill value as a string
string fillValue(StreamFmt SF)(ref JsonValue jvVar, string sEnc, ushort uLen)
{
	// If the var has a fill type listed, just use it.
	if("fill" in jvVar)
		return jvVar["fill"].str;

	// Okay, make something up
	TOP_SWITCH: switch(sEnc){
		
		case "none": return ""; // No concept of fill, if no byte interp at all

		case "byte":
		case "BEint": 
		case "LEint":
		switch(uLen){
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
		switch(uLen){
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
			char[] pChars; pChars.length = uLen; 
			foreach(i; 0..pChars.length) pChars[i] = ' ';
			return pChars;

		default:
			break;
	}

	throw new ProdException(StreamExc.Server, format!(
		"Cannot auto-determine fill for %d byte channels of type %s interpreted as %s"
	)(uLen, sEnc, jvVar["valType"].str));
}

ubyte[] fillBytes(ref JsonValue jvVar, string sEnc, ushort uLen)
{
	// If the var has a fill type listed, just use it.
	if("fill" in jvVar){
		throw new ProdException(StreamExc.Server, 
			"Converting fill value strings to bytes is not yet supported"
		);
	}

	int nComps = 1;
	if(jvVar["varType"].str == "vector")
		nComps = to!int(jvVar["components"].array.length);

	ubyte[] pBuf;
	pBuf.length = nComps * uLen;
	pBuf[] = cast(ubyte)0;

	string sValType = jvVar["valType"].str;

	bool bRepeat = false;
	// Changes from zero here
	switch(sEnc){
		case "byte": 
		case "ubyte":
		case "BEint":
		case "LEint":
		case "BEuint":
		case "LEuint": 
			if(sValType != "bool") pBuf[] = 0xFF; break; // Either val.min or val.max depending

		case "LEreal":
		switch(uLen){
			case 4: pBuf.write!(float, LE)(-1e31f, 0); break;
			case 8: pBuf.write!(double, LE)(-1e31, 0); break;
			default: break;
		}
		bRepeat = true;  // replicate please
		break;

		case "BEreal":
		switch(uLen){
			case 4: pBuf.write!(float, BE)(-1e31f, 0); break;
			case 8: pBuf.write!(double, BE)(-1e31, 0); break;
			default: break;
		}
		bRepeat = true;  // replicate please
		break;

		default: break;  // Everyone else get's a bunch of zeros
	}

	if(bRepeat && (nComps>1)){
		for(int i = 1; i < nComps; ++i){
			for(int j = 0; j < uLen; ++j)
				pBuf[i*uLen + j] = pBuf[j];
		}
	}

	return pBuf;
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
	ChanDecoder[int] _channels;
	int _curChan;
	string _units;

	int _comps;       // number of components in each item
	EncodingType _encType;  // The output encoding of each item
	ushort _encLen;         // The output length of each item

	EncodingType _srcType; // The encoding of each item in the source buffer
	ushort  _srcLen;   // The length in bytes of each item in the source buffer
	
	bool _bPassThru;       // Switchs to turn on for various tranforms actions

	ubyte[] _fill; // My fill value, as a byte buffer

	int _itemsPerPkt = 1;

	bool _isCoord;  // True if var is part of a coordinate parameter

public:
	this(ref JsonValue jvVar, bool bCoord, string sConfPath, string sEnc, ushort uLen)
	{
		_isCoord = bCoord;
		_name = sConfPath;
		_curChan = -1;
		_encType = encodingType(sEnc);
		_encLen  = uLen;
		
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

		_comps = 1;
		if(jvVar["varType"].str == "vector"){
			_comps = to!int(jvVar["components"].array.length);
			if(_comps > 3){
				throw new ProdException(StreamExc.Server, format!(
					"VarCodec limited to 3 vector components can not handle %d"
				)(_comps));
			}
		}

		_bPassThru = false;

		// Figure out how many items to write per packet
		long[] pShape = jvVar["shape"].jval!(long[]);

		foreach(i; 1..pShape.length){

			if(pShape[i] == -1){
				throw new ProdException(StreamExc.Server, format!(
					"%s: Variable length packets not supported *yet*, but are needed "~
					"and will be added."
				)(_name));
			}

			if(pShape[i] > 0)
				_itemsPerPkt *= pShape[i];
		}

		_units = jvVar["units"].str;

		_fill = fillBytes(jvVar, sEnc, uLen);
	}

	@property string name(){return _name;}

	@property bool isData(){return !_isCoord;}

	/++ Get the list of Level 0 packet IDs that I understand in some way +/
	int[] idLevel0()
	{
		return _pL0Ids;
	}

	/++ Get the current number full or partial packets I'm ready to write to.
	 + 
	 + Not a single var encoder only writes it's section of the packet. 
	 +/
	int readyPackets(){
		// The number of items to output per packet is based off of my shape.
		if(_curChan < 0) return 0;

		int nItems = _channels[_curChan].readyItems();  // An item can be a vector

		double fPackets =  (cast(double) nItems )/ _itemsPerPkt;
		int    nPackets = nItems / _itemsPerPkt;

		// Use fill for partial packets
		int nReadyPkts = fPackets - nPackets > 0 ? nPackets + 1 : nPackets;
		return nReadyPkts;
	}

	// Get my channel for this L0 ID, return true if it got something *or* if
	// it could have got something had the right sub-com ID been present.
	bool read(L0PKT)(ref L0PKT l0Pkt)
	{
		try{
			_curChan = -1;
			int nId = l0Pkt.id();
		
			if(!(nId in _channels)) 
				return false;

			if(!_channels[nId].decode(l0Pkt))
				return false;

			auto srcEncoding = _channels[nId].encoding();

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

			_curChan = nId;
		}
		catch(Error ex){
			throw new ProdException(StreamExc.Server, format!("In variable %s: %s")(
				_name, ex.msg
			));
		}

		return true;
	}

	/* ********************************************************************* */

	// encode the requested number of component sets to a packet buffer.  Always
	// write, even if you have to output fill
	// Returns the number of non-fill items written to the output
	int encode(StreamFmt SF, L1PKT)(ref L1PKT packet, ulong uPackets){

		ubyte[] pSrc;
		ubyte[] pVal;
		int nValid = 0;
		
		// Should probably do this as a union to save space
		byte[3]   aByte;
		ubyte[3]  aUByte;
		short[3]  aShort;
		ushort[3] aUShort;
		int[3]    aInt;
		uint[3]   aUInt;
		long[3]   aLong;
		ulong[3]  aULong;
		
		float[3] aFloat;
		double[3] aDouble;

		ulong uItems = _itemsPerPkt * uPackets;

		// Inner item loop with most decisions removed...
		for(ulong i = 0; i < uItems; ++i){
	
			if((_curChan < 0)||
				((pSrc = _channels[_curChan].nextItem()).length == 0))
			{  
				packet.write(_fill);
				continue;
			}

			if(_bPassThru){
				packet.write(pSrc);
				++nValid;
				continue;
			}

			// Convert the source vector to a D types vector
			for(ulong c = 0; c < _comps; ++c){
				ulong uBeg = i*_srcLen*_comps + c*_srcLen;
				ulong uEnd = uBeg + _srcLen;

				pVal = pSrc[uBeg .. uEnd];

				switch(_encType){
					// Going to internal signed ints
					case EncodingType.BYTE:
					case EncodingType.LE_INT:
					case EncodingType.BE_INT:
					switch(_encLen){
						case 1: aByte[c]  = pVal.dval!byte(_srcType); break;
						case 2: aShort[c] = pVal.dval!short(_srcType); break;
						case 4: aInt[c]   = pVal.dval!int(_srcType);   break;
						case 8: aLong[c]  = pVal.dval!long(_srcType);  break;
						default: goto ENC_FAILED;
					}
					break;

					// Going to internal unsigned ints
					case EncodingType.UBYTE:
					case EncodingType.LE_UINT:
					case EncodingType.BE_UINT:
					switch(_encLen){
						case 1: aUByte[c] = pVal.dval!ubyte(_srcType); break;
						case 2: aUShort[c] = pVal.dval!ushort(_srcType); break;
						case 4: aUInt[c]   = pVal.dval!uint(_srcType);   break;
						case 8: aULong[c]  = pVal.dval!ulong(_srcType);  break;
						default: goto ENC_FAILED;
					}
					break;

					// Going to internal reals
					case EncodingType.LE_REAL:
					case EncodingType.BE_REAL:
						switch(_encLen){
						case 4: aFloat[c]  = pVal.dval!float(_srcType);   break;
						case 8: aDouble[c] = pVal.dval!double(_srcType);  break;
						default: goto ENC_FAILED;
					}
					break;

					default:
						goto ENC_FAILED;
				}
			}

			// Calibrate the vector here if desired...
			// Converting to a different time standard for das2 is a hard-coded calibration
			static if(SF == StreamFmt.v22){
				if(_units == "TT2000"){
					aDouble[0] = UNIT_US2000.convert(aDouble[0], UNIT_TT2000);
				}
			}

			// Now write the D-types to the buffer with the proper endianness

			switch(_encType){
				case EncodingType.LE_INT:
				switch(_encLen){
					case 1: packet.write!LE( aByte [0.._comps]); break;
					case 2: packet.write!LE( aShort[0.._comps]); break;
					case 4: packet.write!LE( aInt  [0.._comps]); break;
					case 8: packet.write!LE( aLong [0.._comps]); break;
					default: goto ENC_FAILED;
				}
				break;

				case EncodingType.LE_UINT:
				switch(_encLen){
					case 1: packet.write!LE( aUByte [0.._comps]); break;
					case 2: packet.write!LE( aUShort[0.._comps]); break;
					case 4: packet.write!LE( aUInt  [0.._comps]); break;
					case 8: packet.write!LE( aULong [0.._comps]); break;
					default: goto ENC_FAILED;
				}
				break;

				case EncodingType.BE_INT:
				switch(_encLen){
					case 1: packet.write!BE( aByte [0.._comps]); break;
					case 2: packet.write!BE( aShort[0.._comps]); break;
					case 4: packet.write!BE( aInt  [0.._comps]); break;
					case 8: packet.write!BE( aLong [0.._comps]); break;
					default: goto ENC_FAILED;
				}
				break;

				case EncodingType.BE_UINT:
				switch(_encLen){
					case 1: packet.write!BE( aUByte [0.._comps]); break;
					case 2: packet.write!BE( aUShort[0.._comps]); break;
					case 4: packet.write!BE( aUInt  [0.._comps]); break;
					case 8: packet.write!BE( aULong [0.._comps]); break;
					default: goto ENC_FAILED;
				}
				break;

				case EncodingType.LE_REAL:
				switch(_encLen){
					case 4: packet.write!LE( aFloat [0.._comps]); break;
					case 8: packet.write!LE( aDouble[0.._comps]); break;
					default: goto ENC_FAILED;
				}
				break;

				case EncodingType.BE_REAL:
				switch(_encLen){
					case 4: packet.write!BE( aFloat [0.._comps]); break;
					case 8: packet.write!BE( aDouble[0.._comps]); break;
					default: goto ENC_FAILED;
				}
				break;

				default:
					goto ENC_FAILED;
			}

			++nValid;
		}

		return nValid;

		ENC_FAILED: 
		throw new ProdException(StreamExc.Server, format!(
			"%s enconding failure, couldn't convert channel format of %s:%d "~
			"to an output format of %s:%d"
		)(_name, _srcType, _srcLen, _encType, _encLen));
	}

	// Determine if value transformations are needed
	bool _passThrough(
		EncodingType _srcType, ushort _srcLen, 
		EncodingType _encType, ushort _encLen
	){
		if((_srcType == _encType)&&(_srcLen == _encLen)){
			return (_encLen >= 1);
		}
		
		return false;
	}

}