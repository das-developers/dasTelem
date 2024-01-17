/++ Calibrating das3 items +/
module dastelem.calib;

import core.exception: RangeError;

import std.algorithm: map;
import std.array:     array;
import std.conv:      to;
import std.format:    format;
import std.json:      JSONValue;
import std.range:     ElementType;
import std.stdio:     stderr;
import std.sumtype:   SumType, match;
import std.traits:    isArray;

import das2.producer:  ProdException, StreamExc;

import dastelem.dtypes: EncodingType, Encoding, jval, JsonValue;
import dastelem.item:   Item, VAR_ITEM_LEN;

enum MAX_POLY_ORDER = 8;


struct MonotonicMap{
	SumType!(
		byte[][3], short[][3], int[][3], long[][3], float[][3], 
		double[][3], string[][3]
	) values;

	// The 0th index of the internal array maps to this value
	int[3] offsets;

	int comps = 0;

	MonotonicMap opAssign(T)(T thing){
		ElementType!T[3] a;
		if(thing.length > 3){
			throw new RangeError("Max number of vector components is 3 (GR metrics not supported)");
		}
		comps = thing.length;
 		a[0..comps] = thing;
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
				output = b[];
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

/++ Holds calibration tables and calibrates items +/
struct VarCalib {

private:
	/++ If true this is the identity calibrator, it does nothing +/
	bool _identity = true;  
	enum CalType {POLY, MAP, LINERP};
	CalType _calType;

	double[MAX_POLY_ORDER + 1][3] _poly;
	size_t[3] _order = 0;

	MonotonicMap _map;

	string _confPath;
	EncodingType _encTypeOut;
	short _encLenOut;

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
			case "int":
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
					s[iComp] = pJvMap[iComp]["values"].jval!(string[]);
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

public:
	@property bool identity(){return _identity;}

	@property EncodingType encoding(){ return _encTypeOut; }

	@property short sizeEach(){ return _encLenOut; }

	this(ref JsonValue jvCal, string sConfPath, Encoding srcEnc)
	{
		_identity = false;

		// HACK ALERT! Since some dummy, aka me, architected the 
		// DsCodec class backwards, there is no automatic association
		// between headers and data (doo).  The function "calEncode"
		// in codec.d HAS to be changed to match if this function
		// is changed.

		_confPath = sConfPath;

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
		}

		if(_calType == CalType.MAP){
			string sValType = jvCal["valType"].str;
			JsonValue[] pJvCals;
			if("components" in jvCal){
				foreach(iComp; 0..jvCal["components"].array.length)
					pJvCals ~= [jvCal["components"][iComp]["map"]];
			}
			else{
				pJvCals = [ jvCal["map"] ];
			}
			_setMap(pJvCals, sValType, srcEnc);
		}

		if(_calType == CalType.LINERP){
			throw new ProdException(StreamExc.Server, 
				"Linear iterpolation calibration mapping not yet impelmented"
			);
		}
	}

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

		assert(0);
	}
}