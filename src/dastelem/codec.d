/++ L0 to L1 & Quicklook Stream transformers +/

module dastelem.codec;

import std.algorithm: canFind, map;
import std.array:     array, Appender;
import std.conv:      to;
import std.format:    format;
import std.json:      JSONValue, parseJSON;
import std.range:     ElementType, isInputRange;
import std.stdio:     stderr;
import std.string:    representation, toUpper;
import std.traits:    hasMember;

import das2.log:      debugf, warnf, errorf;
import das2.producer: PktBuf, Property, StreamFmt, TagType, USE_HEAP,
                      writeStreamHdr;

import dastelem.packet: SegState, NOT_SEGMENTED;

// TODO: Remove this
enum MAX_SEGMENTS = 16;


private alias rep = representation;  // Just a style thing
private alias JsonValue = JSONValue;  
private alias parseJson = parseJSON;

/* ************************************************************************* */
/++ Expectations on input L0Pkt elements +/

enum isUsableL0Pkt(T) = hasMember!(T, "id")&&hasMember!(T,"bytes")&&
	hasMember!(T, "header")&&hasMember!(T, "data")&&hasMember!(T, "sclk")&&
	hasMember!(T, "modelName")&&hasMember!(T, "segmented")&&
	hasMember!(T, "segFirst")&&hasMember!(T, "segCont")&&hasMember!(T, "segLast")&&
	hasMember!(T, "expectCkSum")&&hasMember!(T, "checkSum")&&hasMember!(T, "hasTt2k")&&
	hasMember!(T, "ttscet")&&hasMember!(T, "utc");

T propVal(T)(ref JsonValue jvArray, string sName, T missing = T.init)
{
	foreach(ref jv; jvArray.array){
		if(jv["name"].str == sName){
			return to!T(jv["value"].str);
		}
	}

	return missing;
}

/* ************************************************************************* */

/++ Transfrom L0 packet streams to L1/QL packet streams
 +
 + 
 +/
struct StreamCodec(
	size_t MAX_L0IDS = 32, StreamFmt SF = StreamFmt.v30, PR
)
	if(isInputRange!PR && isUsableL0Pkt!(ElementType!PR))
{
	alias L0PKT = ElementType!PR;

private:
	PR       _packets;             // Input range
	string   _inst;                // This instrument
	Appender!(ubyte[]) _outBuf;    // Heap based output buffer

	bool    _quickLook;            // If true, calibrate data

	L0PKT[][ushort] _segSet;       // Accumlator for segmented data
	DsCodec!(L0PKT,SF)[] _codecs;  // One codec for each interleaved dataset

	ushort[MAX_L0IDS] _aL0Ids;
	int _uL0IdLen;
	
	/* Start of public interface */
public:
	this(PR packets, JsonValue jvConf, bool bCalib)
	{
		_packets = packets;
		_inst = propVal(jvConf["properties"], "instrument", "unknown");
		_outBuf.clear();
		_quickLook = bCalib;
		_uL0IdLen = 0;

		// Loop over all the datasets creating decoders
		_codecs.reserve = jvConf["datasets"].object.length;

		foreach(string sDs; jvConf["datasets"].object.byKey()){
			string sDsPath = format!"%s/%s"(_inst, sDs);
			_codecs ~= [ 
				DsCodec!(L0PKT, SF)(jvConf["datasets"][sDs], sDsPath) 
			];

			// Also save off a list of which L0 packet IDs I can parse
			ushort[] pPktsForDs = _codecs[$-1].idLevel0();
			foreach(id; pPktsForDs)
				if(!(_aL0Ids[].canFind(id))){
					_aL0Ids[_uL0IdLen] = id;
					++_uL0IdLen;
				}
		}

		_setHeader(jvConf);  // Set any stream properties
	}

	@property ubyte[] front(){ return _outBuf[]; }

	@property bool empty(){ return _outBuf[].length == 0; }

	void popFront(){
		_setFront();
		if(!_packets.empty()) 
			_packets.popFront();
	}

	/* End of public interface */
private:

	void _setFront(){
		_outBuf.clear();

		// Loop looking for APIDs we're supposed to process
		OUTER: while(true){
			if(_packets.empty) return;

			ushort uApid = _packets.front.pkt.apid;

			// STEP 0: Do I care about this L0 packet type?
			if(!_aL0Ids[].canFind(uApid)){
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

				if(!(uApid in _segSet)){
					_segSet[uApid].length = MAX_SEGMENTS;
				}

				ushort segno = _packets.front.segno;
				_segSet[uApid][segno] = _packets.front;

				if(_packets.front.pkt.group != SegState.Last){
					// Gonna need to read more to get a complete set
					_packets.popFront();
					continue OUTER;
				}

				// Parse channel data from set of segmented packets
				bool bRead = false;
				foreach(ref codec; _codecs){
					if(codec.read(_segSet[uApid][0 .. _packets.front.segno + 1]))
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
				foreach(ref codec; _codecs){
					if(codec.read(_packets.front))
						bRead = true;
				}
				if(!bRead){
					_packets.popFront();
					continue OUTER;
				}
			}

			// STEP 2: Write 1-N L1 packets (someone should have data)
			bool bWrite = false;
			foreach(ref codec; _codecs){
				if(codec.write(_outBuf)) 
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

private:
	// Loop through the properties and output a stream header
	void _setHeader(ref JsonValue jvConf)
	{
		Property[] pProp;
		if("properties" in jvConf){
			pProp = jvConf["properties"].array.map!(j => Property(j)).array;
		}

		// And now for the gift that keeps on giving... the timeoffset kludge
		// from das2. (Ugh, this one of many expediant, and bad, ideas in das2)
		static if(SF == StreamFmt.v22){
			foreach(sDs; jvConf["datasets"]){
				if("x" in jvConf["datasets"][sDs]["coords"]){
					if("offset" in jvConf["datasets"][sDs]["coords"]["x"]["vars"]){
						pProp ~= Property("renderer","waveform");
						break;
					}
				}
			}
		}

		writeStreamHdr!SF(_outBuf, pProp);
	}
}

/++ Make a stream codec input range object using a JSON definition.
 + 
 + Params:
 +    packets = An input range that produces L0 packets
 +    jvConf  = A JSON codec configuration as produced by config.codecConfig 
 +              or it's equivalent
 +    bCalib  = Transform L1 data to L2 using calibration information in the
 +              config
 +/
StreamCodec!(MAX_L0IDS, SF, PR) streamCodec(
	size_t MAX_L0IDS = 32, StreamFmt SF = StreamFmt.v30, PR
)(PR packets, JsonValue jvConf, bool bCalib)
{
	return StreamCodec!(MAX_L0IDS, SF, PR)(packets, jvConf, bCalib);
}

/* ************************************************************************* */

struct DsCodec(L0PKT, StreamFmt SF = StreamFmt.v30) 
	if(isUsableL0Pkt!L0PKT)
{
private:
	string  _name; // remember my path for debug purposes
	ubyte[] _pHeader;
	bool    _headerSet;
	ushort  _pktId;

	// Only params with packet data matter after the header is constructed.
	VarCodec!(L0PKT,SF)[] _pktVars;

public:
	this(ref JsonValue jvDs, string sConfPath)
	{
		_name = sConfPath;
		_headerSet = false;

		PktBuf!(USE_HEAP, SF) packet;
		packet.tag(TagType.Hx, to!ushort(jvDs["pktId"].str));

		long[] pShape = jvDs["shape"].array.map!(jv => jv.integer).array;
		string sDs = jvDs["name"].str;
		static if(SF == StreamFmt.v30){
			packet.writef!"\n<dataset name=\"%s\" rank=\"%d\""(sDs, pShape.length);

			foreach(i, sIdx; ["i","j","k","l","m","n"]){
				if(pShape.length > i){
					packet.writef!" %sSize=\"%s\""( 
						sIdx, pShape[i] == -1 ? "*" : to!string(pShape[1])
					);
				}
			}

			packet.write(">\n".rep);
		}
		else{
			if(pShape.length > 2){
				throw new Exception(format!(
					"Dataset %s is rank %d, direct output to das2 is not possible."~
					" Instead run the das3 output through a rank reduction stream "~
					"procssor."
				)(sDs, pShape.length));
			}
			packet.write("\n<packet>\n".rep);
		}

		// For das3, add any dataset properties
		static if(SF == StreamFmt.v30){
			if("properties" in jvDs){
				packet.write("  <properties>\n".rep);

				foreach(ref JsonValue jvProp; jvDs["properties"].array)
					packet.writef!"%s%s\n"("    ", Property(jvProp).toString!SF());

				packet.write("  </properties>\n".rep);
			}
		}

		// Add coordinates in order by axis
		foreach(sParam; ["x","y","rho","r","theta","phi","z"]){
			if(sParam in jvDs["coords"])
				_makeParam(COORD, sParam, jvDs["coords"][sParam], packet);
		}

		// Add data in order by the given sequence.  If data is present the order
		// array must be too.
		if("data" in jvDs){
			foreach(jv; jvDs["order"].array)
				_makeParam(DATA, jv.str, jvDs["data"][jv.str], packet);
		}

		static if(SF == StreamFmt.v30){
			packet.write("</dataset>\n".rep);
		}
		else{
			packet.write("</packet>\n".rep);
		}
		
		_pHeader = packet.bytes();  // Okay due to "USE_HEAP" above
	}

	/++ Return list of all Level0 IDs I can read something from +/
	ushort[] idLevel0()
	{
		ushort[] pIds;

		return pIds;
	}

	/++ Read from set of segmented level0 packets +/
	bool read(L0PKT[] segSet)
	{
		throw new Exception("Extracting data from segmented packet sets is not yet implemented");
	}

	/++ Read from a single level 0 packet +/
	bool read(ref L0PKT l0Pkt){


		return true;
	}

	/++ Write a packet into a buffer, proceed with header if first call +/
	bool write(ref Appender!(ubyte[]) buf){

		// Check to see if any of my packet variables have data, if any of
		// them do, write a packet for all the parameters, using fill for
		// the ones that aren't present.

		// Also, write the header if you haven't yet
		if(!_headerSet){
			buf.put(_pHeader);
		}

		return true;
	}

private:
	enum COORD = true;
	enum DATA  = false;
	void _makeParam(PK)(
		bool bCoord, string sParam, ref JsonValue jvParam, ref PK packet
	)
	{
		static if(SF == StreamFmt.v30){
			// Write the header for this parameter
			if(bCoord){
				packet.writef!"<%sCoord physDim=\"%s\">"(sParam, jvParam["physDim"].str);
			}
			else{

			}
		}
		else{
			// The codec definition to das2 logic:
			//   The codec max dataset rank is 2
			//   The coords in das2 are: x, yTags, y
			//   The data in das2 are:   y, yscan, z
			//
			// Here's the patterns that convert to das2
			//    X shape [-1,0] -> <x> <y (data)>
			//    X shape [-1,N] -> <x> <yscan yTags=xOffsets, data=Y >
			//    Y shape [-1]   -> <x> <y> <z (data)>
			//    y shape [0,N]  -> <x> <yscan data=Z>
			//    y shape [-1,N] -> <x> <y = yRef ><yscan yTags=yOffsets data=Z>
			//
			// If there is a Z coordinate, it can't convert to das2

			foreach(sCoord; ["z","phi","theta","r","phi"]){
				throw new Exception(format!(
					"'%s' coordinate present, codec output is not das2 compatable."~
					" For das2 clients, run das3 output through a coordinate "~
					"reduction program first."
				)(sCoord));
			}

			packet.writef!"<x name=\"\" units=\"\" type=\"\" />";
		}

		// Now that the header is done, make a var codec for each variable that
		// has packet data
		foreach(string sUse; jvParam["vars"].object.byKey()){
			if( jvParam["vars"][sUse]["shape"].array[0].integer != 0){
				string sConfPath = format!"%s/%s:%s"(_name, sParam, sUse);
				_pktVars ~= [ VarCodec!(L0PKT,SF)(jvParam["vars"][sUse], sConfPath) ];
			}
		}

		// TODO: handle the case where center is calibrated but the center 
		//       varible dosen't exist.  Since we can't garuntee that
		//       cal(ref) + cal(offest) = cal(center)
		//       we have to *replace* the ref & offest with higher rank
		//       center variable (i.e. a cal on the outer join.) 
	}
}

/* ************************************************************************* */

struct VarCodec(L0PKT, StreamFmt SF = StreamFmt.v30) 
	if(isUsableL0Pkt!L0PKT)
{
	string _name; // remember my path for debug purposes

	this(ref JsonValue jvVar, string sConfPath){
		_name = sConfPath;
	}
}

/* ************************************************************************* */