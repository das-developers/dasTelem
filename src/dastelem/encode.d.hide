/++ das3 channel to dataset encoder
 +
 + 
 +/
module dastelem.encode;

import std.algorithm: canFind, map, maxElement;
import std.array:     Appender;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.typecons:  Tuple, tuple;
import std.string:    join, representation, toLower;

import das2.log:      errorf;
import das2.producer: PktBuf, StreamFmt, TagType, ValueType, USE_HEAP;
import das2.units:    Units, UNIT_DIMENSIONLESS;

import dastelem.dbase: Connection, Row, as, rangify;

import dastelem.decode;

alias rep = representation;

/* ************************************************************************* */
/* Utility Functions */ 

private string encoding(ValueType vt, ushort uSrcBits){
	switch(vt){
		case ValueType.BOOL:   return "ubyte";
		case ValueType.STRING: return "utf8";
		case ValueType.REAL:   return "LEreal";
		default:
			return "LEint";
	}
}

private ushort itemBytes(ValueType vt, ushort uSrcBits)
{
	switch(vt){
	case ValueType.BOOL:   return 1;
	case ValueType.STRING:
		ushort uBytes = uSrcBits / 8;
		if(uSrcBits % 8 != 0) ++uBytes;
		return uBytes;

	case ValueType.REAL:  
		if(uSrcBits > 32) return 8;
		else return 4;

	default:
		if(uSrcBits > 32) return 8;
		if(uSrcBits > 16) return 4;
		if(uSrcBits >  8) return 2;
		return 1;
	}
}


/* ************************************************************************* */

/++ This turns into a single physdim on stream-out +/
package struct Param(StreamFmt SF){

	enum CalType {INVALID=0, POLY, MAP};

	string _name;
	ubyte _rank;
	ubyte _comps;
	uint _items;
	string _label;
	string _desc;
	string[] _compname;
	ValueType _rawvt;

	Tuple!(ushort,ushort)[] _sources; // The apid and channel containing the data.

	bool _tryCal;
	CalType _ct;
	Units _calunits;
	string _caldim;      // Physical dim once calibrated
	ValueType _calvt;
	float[][] _caldata;  // use to calibrate

	@property string name(){return _name;};

	this(ref Row row, bool bCalibrate)
	{
		_name = row["param"].as!string;
		_comps = (row["comps"].as!ushort).to!ubyte;
		_rank = (row["rank"].as!ushort).to!ubyte;
		_label = row["label"].as!string;
		_desc  = row["info"].as!string;
		_tryCal = bCalibrate;

		string sValType = row["rawvt"].as!string;
		switch(sValType){
		case "bool":     _rawvt = ValueType.BOOL; break;
		case "datetime": _rawvt = ValueType.DATETIME; break;
		case "int":      _rawvt = ValueType.INT; break;
		case "real":     _rawvt = ValueType.REAL; break;
		case "string":   _rawvt = ValueType.STRING; break;
		default:         
			enforce(false, format!"Unknown value type %s"(sValType));
		}
		if(row["calvt"].isNull){
			_calvt = ValueType.UNKNOWN;
		}
		else{
			sValType = row["calvt"].as!string;
			switch(sValType){
			case "bool":     _calvt = ValueType.BOOL; break;
			case "datetime": _calvt = ValueType.DATETIME; break;
			case "int":      _calvt = ValueType.INT; break;
			case "real":     _calvt = ValueType.REAL; break;
			case "string":   _calvt = ValueType.STRING; break;
			default:         
				enforce(false, format!"Unknown value type %s"(sValType));
			}
		}
		if(row["caltype"].isNull){
			_ct = CalType.INVALID;
		}
		else{
			string sCalType = row["caltype"].as!string;
			switch(sCalType){
				case "poly": _ct = CalType.POLY; break;
				case "map":  _ct = CalType.MAP;  break;
				default:
					enforce(false, format!"Unknown calibration type %s"(sCalType));
			}
		}
		if(row["calunits"].isNull)
			_calunits = UNIT_DIMENSIONLESS;
		else
			_calunits = Units(row["calunits"].as!string);

		if(!row["caldata"].isNull)
			_caldata = row["caldata"].as!(float[][]);
		
		if(!row["complbl"].isNull)
			_compname = row["complbl"].as!(string[]);

		if(!row["caldim"].isNull)
			_caldim = row["caldim"].as!(string).toLower();
	}

	/++ Add a channel source for the parameter
	 + Returns: 
	 +    true if a new source was added, false if this apid & channel were
	 +    already mentioned.
	 +/
	bool addChanSrc(ushort uApid, ushort uChan){
		auto pair = tuple!(ushort,ushort)(uApid, uChan);
		if(!_sources.canFind(pair)){
			_sources ~= pair;
			return true;
		}
		return false;
	}

	/++ Look at my channels and see which will give me the largest
	 + number of items per input packet.  If they are all the same
	 + just return a pointer to the first one.  
	 +/
	Channel* maxChan(Decoder[ushort] mDecoders){
		Channel* pMax = null;
		foreach(pair; _sources){
			ushort apid = pair[0];
			if(apid in mDecoders){

				Channel* pChan = mDecoders[apid].getChan(pair[1]);
				if(!(pChan is null)){
					if(pMax is null){ pMax = pChan; 	}
					else{
						if(pMax.items < pChan.items)
							pMax = pChan;
					}
				}
			}
		}
		return pMax;
	}

	/++ Can this parameter be output as calibrated data? +/
	bool doCal(){
		return (_calvt != ValueType.UNKNOWN)&&
		       (_caldata.length > 0)&&
		       (_ct != CalType.INVALID)&&
		       _tryCal;
	}

	/++ Get the parameter dimension definition for stream out +/
	string physDimDef(Decoder[ushort] mDecoders)
	{

		string sRet;
		bool bDoCal = doCal();

		string sUnits = bDoCal ? _calunits.toString : "";
		string sLabel = bDoCal ? format!"%s (%s)"(_label, _calunits.toLabel): _label;

		static if (SF == StreamFmt.v22){  // das2 //////////////////////////////
			// blow off the rank and just flatten everything in time.
				
			if(_comps == 1){
				sRet = format!(
"  <y name=\"%s\" units=\"%s\" type=\"little_endian_real4\">
    <properties
      yLabel=\"%s\"
      ySummary=\"%s\"
    />
  </y>\n")(_name, sUnits, sLabel, _desc);
			}
			else{
				// Split into N scalar variables (das2 doesn't have vectors)
				string[] pRet;
				string xyz = "xyz";
				foreach(i; 0 .. _comps){
					pRet ~= [format!(
					"  <y name=\"%s_%s\" units=\"%s\" type=\"little_endian_real4\">
    <properties
      yLabel=\"%s\"
      ySummary=\"%s\"
    />
  </y>\n")(_name, _compname[i], sUnits, sLabel, _desc)];
				}
				sRet = pRet.join("\n");
			}

		}
		else{  // das3 /////////////////////////////////////////////////////////

			// For calibrated data use a fill value of NaN
			string sFillProp = !bDoCal ? "" :
				"\n      <p name=\"fill\" type=\"real\">NaN</p>";
			string sSummProp = _desc.length == 0 ? "" :
				format!"\n      <p name=\"summary\">%s</p>"(_desc);

			// We're going to need at least one channel that contains
			// the data in order to get the items and the byte size
			Channel* pChan = maxChan(mDecoders);
			enforce(pChan != null); // or maybe just return ""?

			sRet = format!("
  <data physDim=\"%s\" name=\"%s\">
    <properties>
      <p name=\"label\">%s</p>%s%s
    </properties>\n")(_caldim, _name, _label, sFillProp, sSummProp);

    		string sValType = bDoCal ? to!string(_calvt) : to!string(_rawvt);
    		sValType = sValType.toLower();
    		string sEncoding = encoding(bDoCal ? _calvt : _rawvt, pChan.bits);
    		ushort uItemBytes =  itemBytes(bDoCal ? _calvt : _rawvt, pChan.bits);

			// Rank 1 data are less efficent on the network, but handle multiple
			// channels of different size.  
			//
			// TODO: Rank is the wrong proxy for this decision.  What I *really*
			// mean are data that have the same jSize & kSize no matter the channel
			// from which they are read.

			// There are 4 cases:
			// One item/pkt - scalar      jSize == n/a
			// One item/pkt - vector      jSize == n/a
			// Multi items/pkt - scalars  (has jSize != 0)
			// ulti items/pkt - vectors   (has jSize != 0)

			int nPktItems = 1;
			string sJSize;
			if((pChan.items > 1)&&(_rank > 1)){
				nPktItems = pChan.items;
				sJSize=format!" jSize=\"%s\""(pChan.items);
			}
			if(_comps > 1) nPktItems *= _comps;

    		// Scalars
    		if(_comps == 1){
				sRet ~= format!(
"    <scalar use=\"center\" valType=\"%s\" iSize=\"*\"%s units=\"%s\">
      <packet numItems=\"%d\" itemBytes=\"%d\" encoding=\"%s\" />
    </scalar>
  </data>\n")(
  					sValType, sJSize, sUnits, nPktItems, uItemBytes, sEncoding
  				);
				return sRet;
			}
			else{
				sRet ~= format!(
"    <vector vecClass=\"cartesian\" valType=\"%s\" iSize=\"*\"%s units=\"%s\">\n"
				)(sValType, sJSize, sUnits);

				foreach(i; 0.._comps)
					sRet ~= format!"      <component name=\"%s\"/>\n"(_compname[i]);
				
				sRet ~= format!(
"     <packet numItems=\"%d\" itemBytes=\"%d\" encoding=\"%s\" />
    </vector>
  </data>\n")(nPktItems, uItemBytes, sEncoding);
			}
		
		}
		return sRet;
	}

	/++ Answer the question, what data are ready right now for this parameter
	 + 
	 + If nothing is ready, then (0,0, null) is returned
	 +
	 + Returns: 
	 +   (N_pkts_ready, Time_inc for packets, Read Channel*)
	 +/
	Tuple!(ulong, ulong, Channel*) ready(Decoder[ushort] mDecoders){
		foreach(pair; _sources){
			ushort apid = pair[0];
			if(apid in mDecoders){
				Channel* pChan = mDecoders[apid].getChan(pair[1]);
				if(!(pChan is null)){
					if(pChan.hasData){
						uint items = pChan.items;
						if(_rank == 1){
							ulong uPktInc = pChan.incNanoSec();
							return tuple(cast(ulong)items, uPktInc, pChan);
						}
						else
							return tuple(1UL, 0UL, pChan);
					}
				}
			}
		}
		return tuple(0UL,0UL,cast(Channel*)null);
	}

	/++ Get the reference time from a parameter 
	 +
	 + For this parser, it's assumed that all parameters are associated
	 + with a time coordinate.  This makes it useful for most raw 
	 + instrument data, but no so well suited for location data.
	 +
	 + Returns: A TT2000 time value that is the reference time for
	 +   data in this parameter.
	 +/
	ulong refTime(Decoder[ushort] mDecoders, ulong uCurPkt)
	{

	}


	/++ Actually write one packets worth of a parameter's data +/
	bool physDimWrite(size_t buf_sz, StreamFmt SF)(
		Channel* pChan, ulong uCurPkt, ref PktBuf!(buf_sz, SF) packet 
	){

		assert(pChan.param == _name);

		// Write the data for packet curPkt into the packet buffer.
		// If I am rank 2 then I write everything.  If I am rank 1, I write
		// item # = pkt #
		if(_rank == 1){
			switch(_rawvt){
			case BOOL:
				ubyte uWrite = pChan.readBool(uCurPkt) ? 1 : 0;
				packet.write(uWrite);
				break;
			case UINT:
				if(uSrcBits < 9)
					packet.write(pChan.readUint1(uCurPkt));
				else if(uSrcBits < 17)
					packet.write(pChan.readUint2(uCurPkt));
				else if(uSrcBits < 33)
					packet.write(pChan.readUint4(uCurPkt));
				else
					packet.write(pChan.readUint8(uCurPkt));
				break;
			case INT:
				if(uSrcBits < 9)
					packet.write(pChan.readInt1(uCurPkt));
				else if(uSrcBits < 17)
					packet.write(pChan.readInt2(uCurPkt));
				else if(uSrcBits < 33)
					packet.write(pChan.readInt4(uCurPkt));
				else
					packet.write(pChan.readInt8(uCurPkt));
				break;

				
			}
		}

	}
}

/* ************************************************************************* */

/++ Handle encoding L0 packets to L1 parameters for a single output dataset 
 +
 + This turns into a dataset on stream-out
 +/
package struct Encoder(StreamFmt SF) {
	string _name;
	ushort _l1id = 0;
	ushort _qlid = 0;
	string _label;
	string _desc;
	Param!SF[] _params;
	bool _sentHdr = false;
	bool _doCal = false;
	bool _multipkt = false;  // If true, we have N das packets for each CCSDS pkt

	bool _shapeWarn = false;  // If true, I've already output a shape warning
	bool _incWarn = false;    // If true, I've already output a delta time warn

	@property string name(){return _name;};

	this(ref immutable Row row, bool bCalib){
		_name = row["dataset"].as!string;
		_l1id = row["l1id"].as!ushort;
		_qlid = row["qlid"].as!ushort;
		_label = row["label"].as!string;
		if(!row["info"].isNull) _desc = row["info"].as!string;
		_doCal = bCalib;
	}

	/++ Add a param to the list of items to be encoded for this dataset +/
	ulong addParam(Row row){
		_params ~= Param!SF(row, _doCal);
		return _params.length;
	}

	string paramList(){
		string sList = _params.map!(p => p.name).join("', '");
		return sList;
	}

	/++ Add a datasource location for a parameter +/
	void addParamSrc(string sParam, ushort uApid, ushort uChan){
		foreach(ref param; _params){
			if(param.name == sParam){
				param.addChanSrc(uApid, uChan);
			}
		}
	}

	bool setIfReady(ref Decoder pDecoder, ref Appender!(ubyte[]) buf)
	{
		// If I haven't set a header, do that.
		if(!_sentHdr){
			if(!setHeader(pDecoder, buf))
				return false;
			else
				_sentHdr = true;
		}
		
		return setData(pDecoder, buf);
	}

	/++ Inspect the selected parameters of the dataset and output a 
	 + dataset header.
	 +
	 + Side effect:
	 +   Also determines if N display packets are generated for each
	 +   CCSDS packet read, which is a common occurance.
	 +/
	bool setHeader(ref Decoder pDecoder, ref Appender!(ubyte[]) buf)
	{
		PktBuf!(USE_HEAP, SF) packet;

		packet.tag(TagType.Hx, _doCal ? _l1id : _qlid);

		ubyte uDsRank = _params.map!(p => p._rank).maxElement;
		ubyte uMaxComp = _params.map!(p => p._comps).maxElement;

		// TODO: Make this handle rank 3 data
		enforce(uDsRank <= 2, "At present only rank2 or less data are handled in a general fashion");
		
		// If we have rank 2 data, make sure that all the params have same jSize
		
		uint uJSize = 0;
		if(uDsRank > 1){
			uJSize = _params.map!(p=>p._items).maxElement;
			foreach(ref p; _params[1..$]){
				if((p._items > 1)&&(p._items != uJSize)){
					errorf(
						"In dataset %s, param %s array shape is not compatable with dataset shape.",
						_name, p._name
					);
				}
			}
		}

		static if (SF == StreamFmt.v22){
			// Das2 - Just flatten everything, autoplot can't handle more then
			// one yscan, even though there's nothing preventing it in the ICD.

			// At L1 and QL everything is a function of time (for now)
			packet.write("
<packet>
  <x name=\"UTC\" units=\"us2000\" type=\"little_endian_real8\" />
".rep);
			foreach(ref param; _params)
				packet.write(param.physDimDef(pDecoder));
			packet.write("</packet>\n");
		} 
		else{
			// Das3

			if(uDsRank > 3){
				errorf("das3 streams can only handle rank 3 data or less.");
				return false;
			}
			
			// Even though we can handle rank 2 data *arrays*, we can't handle more
			// 1 physical coordinate dimension in this generic reader.  Basically,
			// we never output a yCoord here.  That requires special code.
			switch(uDsRank){

			case 1:
				packet.writef!("\n<dataset name=\"%s\" rank=\"1\" iSize=\"*\">
  <xCoord physDim=\"time\">
    <scalar use=\"center\" valType=\"datetime\" iSize=\"*\" units=\"TT2000\">
      <packet numItems=\"1\" itemBytes=\"8\" encoding=\"LEint\"/>
    </scalar>
  </xCoord>\n")(_name);
			break;

			case 2:
				// Deep consistancy check here.  In order to output time as 
				// rank2 *all* channels must offer the same number of items
				// for this parameter (in this dataset.)  Otherwise you're
				// going to have to go rank 1 and unroll everything.  This is
				// less efficient, but doable.
				Channel* pBigChan = null;
				Param!SF* pBigParam = null;
				foreach(ref param; _params){
					if(param._rank > 1){

						if(pBigChan == null){
							pBigChan = param.maxChan(pDecoder);
							pBigParam = &param;
						}
						else{
							Channel* pOtherBig = param.maxChan(mDecoders);
							if(pBigChan.items != pOtherBig.items){
								errorf(
									"Inconsistant dataset, param %s jSize = %d, expected %d",
									param._name, pOtherBig.items, pBigChan.items);
							}
							return false;
						}
					}
				}

				// *something's* channel items, else this isn't a rank 2 dataset
				if(pBigChan == null){
					errorf("For dataset %s, no high-rank channels have more then one item",	_name);
					return false;
				}

				if(pBigChan.incdim != "time"){  // Make sure this is a time channel
					errorf("Parameter %s increments in %s, expected an increment in time.",	pBigChan.incdim);
					return false;
				}

				packet.writef!("\n<dataset name=\"%s\" rank=\"2\" iSize=\"*\" jSize=\"%d\">
  <xCoord physDim=\"time\">
    <scalar use=\"reference\" valType=\"datetime\" iSize=\"*\" units=\"TT2000\">
      <packet numItems=\"1\" itemBytes=\"8\" encoding=\"LEint\"/>
    </scalar>
    <scalar use=\"offset\" valType=\"real\" iSize=\"\" jSize=\"%d\" units=\"%s\">
      <sequence minval=\"0.0\" interval=\"%.6e\" />
    </scalar>
  </xCoord>\n")(_name, pBigChan.items, pBigChan.items, pBigChan.incunit, pBigChan.coordinc);
				break;

  			default:
  				errorf("Auto conversion of rank %d datasets has not been implemented.",	uDsRank);
  				return false;
			}
			
			foreach(ref param; _params)
				packet.write(param.physDimDef(mDecoders).rep);
		
			packet.write("</dataset>\n".rep);

		} // das3 output

		buf.put(packet.bytes);
		return true;
	}

	/++ Pull data from decoders and write it to the output.
	 + 
	 + Returns: true if data were written to the output buffer
	 +/
	bool setData(Decoder[ushort] mDecoders, ref Appender!(ubyte[]) buf)
	{
		PktBuf!(USE_HEAP, SF) packet;
		packet.tag(TagType.Pd, _doCal ? _l1id : _qlid);

		// Get the time increment for each packet and the number of packets to write.
		ulong uPkts = 0;
		ulong uTimeInc = 0;
		
		bool bAnyReady = false;

		foreach(ref param; _params){
			auto tReady = param.ready(mDecoders);
			if(tReady[0] != 0)
				bAnyReady = true;
			
			if(uPkts == 0) uPkts = tReady[0];
			else if(tReady[0] != uPkts){
				if(!_shapeWarn)
					errorf("Dataset %s, parameter %s has an inconsistance in-packet to "~
						"out-packet ratio (1 to %d) expected (1 to %d).", 
						_name, param.name, tReady[0], uPkts
					);
				_shapeWarn = true;
				return false;
			}

			if(uTimeInc == 0) uPkts = tReady[1];
			else if (tReady[1] != uTimeInc){
				if(!_incWarn)
					errorf("Dataset %s, parameters %s has an inconsistant inter-packet "~
						"time increment (%d ns) expected (%d ns)", _name, param.name, 
						tReady[1], uTimeInc
					);
				_incWarn = true;
				return false;
			}
		}

		if(!bAnyReady)
			return false;  // Caller should try again

		// output the required number of packets to drain ready data
		foreach(u; 0..uPkts){
			// Just get the reference time from the first parameter
			ulong tt2k = _params[0].refTime(mDecoders, u);
static if(SF == StreamFmt.v22){
			double dUs2k = tt2kToUs2k(tt2k);
			packet.write(dUs2k);
}
else{
			packet.write(tt2k);
}
			foreach(ref param; _params){
				param.physDimWrite(mDecoders, packet, u);
			}
			buf.put(packet.bytes);
			packet.clear();
			packet.tag(TagType.Pd, _doCal ? _l1id : _qlid);
		}

		return true;
	}
}
