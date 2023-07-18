module dastelem.decode;

import dastelme.jhelp:  JsonValue, jval;
import dastelem.packet: isUsableL0Pkt;

/* ************************************************************************* */
/* JSON syntax sugar, should probably go somewhere else */


/* ************************************************************************* */

enum MAX_COMP = 3;  // Maximum number of vector components

enum RefType {UNKNOWN=0, START=1, PKT_TIME=1};

package struct Channel {

	int      _curItem;       // The next item to read out
	
	// All channels
	string   _name;          // My path in the config data (for error messages)
	uint     _L0Id;          // My L0 ID, used for checks

	int      _bytes;         // Storage bytes per item on read-out
	char[6]  _encoding;      // Interpretation of the bytes on read-out

	int      _items;         // Number possible reads for a single L0 pkt
	int      _comps;         // Number of components in each item

	// Sequence channels
	bool _isSeq;             // True if this is a sequence
	long[MAX_COMP] _refVal;  // The reference value
	long[MAX_COMP] _incVal;  // the increment amount
	RefType       _refType;  // Special reference values
	

	// Packet data channels
	int _bits;               // Size of each item
	int[MAX_COMP] _start;    // Value start locations in bits
	int[MAX_COMP] _pad;      // Padding between repeated items
	int[MAX_COMP] _padEvery; // How often to apply the padding 
	
	// Sub-commutated data IDs
	bool   _subCom;          // If true, channel requires a given sub-comm ID
	int    _subId;           // Required sub-com ID 
	int    _subOccurs;       // Number of times the sub-com ID occurs

	int    _subStart;        // Location of first sub-com ID field
	int    _subIdBits;       // size of the sub-id field
	int    _subPad;          // padding between repeated sub-regions
	char[6] _subenc;         // Encoding type for the sub-com ID field


	// flat array for all extracted items.  Data are stored here byte aligned
	// Total size is bytes_each * components * items
	ubyte[] _data;

	bool[] _truncWarn; // Don't issue per component truncation warnings
	                   // more then once

	// The number of items waiting to be read in the channel
	@property int ready(){ 
		return (_curItem >= 0) ? _items - _curItem : 0;
	}

	/++ Construct a single channel reader from a JSON config
	 + 
	 + Channels read 1-N values at a time from a packet.  That way the convert
	 + machinery can run in a tight loop without a bunch of function calls.
	 +
	 + After a channel is extracted into a local buffer the .ready function
	 + will indicate the number of values available to read.  Once .ready 
	 + hits zero, a new packet will need to be loaded.
	 +/
	this(ref JsonValue jvChan, string[] pPath)
	{
		_curItem = -1;  // Status, nothing current to output
		
		// All channels have these
		_name = pPath.join("/");
		_L0Id = to!uint(pPath[$-1]);

		_comps = 1; // <-- Until the length of the start or seqbeg arrays say otherwise
		_items = row["items"].as!uint;
		_bytes = jvChan["bytes"].jval!int;
		_encoding = jvChan["enc"].jval!string;

		// Data that comes from pre-programmed sequences
		if("seqbeg" in jvChan){
			
			string sRef = jvChan.jval!string;
			switch(sRef){

			case "pkttime": 
				_refType = RefType.PKT_TIME; 
				break;
			
			case "start":   
				_refType = RefType.START; 
				// If this squence starts at a particular location, make sure
				// we have on defined.
				if(!("start" in jvChan)){
					throw new ProdException(StreamExc.Server, format!(
						"channel %s sequence reference value bit location is not defined"
					)(_name));
				}
				break;

			default:
				throw new ProdException(StreamExc.Server, format!(
					"channel %s unknown sequence reference type %s"
				)(_name, sRef));
			}

			// Zero out refVal for now.  It will be set on each call to .read()
			_refVal[] = 0;

			if(!("seqinc" in jvChan)){
				throw new ProdException(StreamExc.Server, format!(
					"channel %s sequence increment value is missing.")(_name
				));
				_incVal[] = 0;
				long[] aInc = jvChan.jval!(string[]).map!(s => to!long(s));
				for(i, nVal; aInc){
					if(i >= MAX_COMP)
						break;
					_incVal[i] = aInc[i];
				}
			}

		}

		// Data that comes from any L0 packet fields
		if("start" in jvChan){
			nComp = jvChan["start"].array.length;
			_setComp(_start, jvChan["start"]);

			_bits = jvChan["bits"].jval!(ushort); // all components must be same size

			if(_bits < 1)
				throw new ProdException(StreamExc.Server, format!(
					"channel %s source bit size must be > 0.")(_name)
				);
		}
		else{
			// The only channel that can get away with no start bit is a generator
			if(!("seqbeg" in jvChan))
				throw new ProdException(StreamExc.Server, format!(
					"channel %s is neither a sequence or a bit-extractor, so what is it?"
				)(_name));
		}	

		// Optional fields from L0 packet reading
		if("pad" in jvChan)
			_setComp(_pad, jvChan["pad"]);

		if("padevery" in jvChan)
			_setComp(_padEvery, jvChan["pad"]);

		// Data thats conditionally set depending on a sub-commutation field
		if("subid" in jvChan){
			_subCom = true;
			_subId     = jvChan["subid"].jval!int;
			_subOccurs = jvChan["numids"].jval!int;
			_subStart  = jvChan["idstart"].jval!int;
			_subPad    = jvChan["idpad"].jval!int;
			_subEnc    = jvChan["idenc"].jval!int;
			_subIdBits = jvCHan["idbits"].jval!int;
		}
		
		// reserve space for my extraction area. (_bytes == _szeach in old code)
		if(!_isSeq)
			_data.length = _bytes*_comps*_items;

		_truncWarn.length = _comps;
		_truncWarn[] = false;
	}

	private bool _extractFrom(ubyte[] pSrc){

		// Generic extraction.  Many pre-computed optimizations are possible,
		// especially when data are already byte aligned! As time permits and
		// the need arises, detect these situations in the constructor and 
		// run optimized extractors instead.

		for(ulong i = 0; i < _items; ++i){  // Item in component

			for(ulong c = 0; c < _comps; ++c){  // Component in blob

				ulong iBegBit = _start[c] + _bits*i + _pad[c]*i;
				ulong iEndBit = iBegBit + _bits;

				ulong iBegByte = iBegBit / 8;  
				ulong iEndByte = iEndBit / 8;

				// If end byte is out of reach just stop interpreting stuff, but
				// do try the next loop as vector components may be arranged in
				// series (0x202) instead of in parallel (0x20f).
				if(iEndByte >= pSrc.length){
					if(!_truncWarn[c]){
						warnf("Truncation warning for param %s, component %d @ byte %d", 
							   _param, c, pSrc.length - 1
						);
						_truncWarn[c] = true;
					}
					break;
				}

				// Find out how much to shift each byte down
				ubyte uShift = (8 - (iEndBit % 8))%8;

				// Get the end of the output region.  Memory layout is:
				//     [item][component][byte]
				ulong uDest = i*_comps*_szeach + c*_szeach + (_szeach - 1);

				// Extract bits in each item backwards so that we are automatically
				// shifted low.
				for(long b = iEndByte; b >= iBegByte; --b){  // Byte in item
					
					// Take this byte and the one before it and add it to a short
					ushort uSrc = (pSrc[b-1] << 8) | pSrc[b];

					uSrc = uSrc >> uShift;  // Shift it down

					// If this is the first byte of the set, we might need a mask
					if(b == iBegByte){
						ubyte uKeep = to!ubyte(8 - (uShift + iBegBit - ((iBegBit/8)*8)));
						ushort uMask = cast(ushort)( ~(0xFFFFu << uKeep) );
						uSrc &= uMask;
					}

					_data[uDest] = to!ubyte(uSrc & 0xFFu);  // Save the last byte

					--uDest;  // Go back to the previous one
				}
			}
		}

		return true;
	}

	int _getSubId(ubyte[] pSrc, ulong iBeg, ulong iEnd)
	{
		assert((iEnd - iBeg)%8 == 0, "TODO: Handle subpkt IDs that are not a multiple of 8 bits");
		assert((iBeg % 8) == 0, "TODO: Handle non-byte aligned subpkt IDs");

		ulong uLen = (iEnd - iBeg)/8;
		ulong uBeg = iBeg / 8;

		switch(uLen){
			case 1: return cast(int)pSrc[uBeg];
			case 2: 
				ushort uSid = pSrc[uBeg]*256 + pSrc[uBeg+1];
				return cast(int)uSid;
			case 3:
				uint uIid = pSrc[uBeg]*256*256 + pSrc[uBeg+1]*256 + pSrc[uBeg+2];
				return cast(int)uIid;
			case 4:
				ulong uLid = pSrc[uBeg]*256*256*256 + 
					pSrc[uBeg+1]*256*256 + pSrc[uBeg+2]*256 + pSrc[uBeg+3];
				return to!int(uLid);
			default:
				throw new Exception("Sub packet IDs must be less then 5 bytes long");
		}
	}

	/++ Extract data into internal buffer
	 +  
	 + In the fashion of common bitstream documentation, the 0th order bit is
	 + the HIGH BIT *not* the low bit. 
	 +
	 + Returns:  true if data were extracted, false otherwise
	 +/
	bool extract(ulong ttRef, ubyte[] pSrc){

		clear();         // Clear the old data first
		_ttRef = ttRef;

		// Top level function handles subpackets
		if(_subpkt.length == 0){
			_extractFrom(pSrc);
			_hasData = true;
		}
			
		for(int s = 0; s < _suboccurs; ++s){

			ulong iSubBeg = _substart + s*_subbits + s*_subpad; // units of bits
			ulong iIdEnd = iSubBeg + _subidbits;                // units of bits
			int idSub = _getSubId(pSrc, iSubBeg, iIdEnd);

			if(idSub != _subid) continue;

			// It's us, read it.
			enforce((iSubBeg + _subidbits) % 8 == 0, "TODO: handle non-byte aligned sub-packets");
			ulong uSubDatBeg = (iSubBeg + _subidbits) / 8;
			ulong uSubDatEnd = uSubDatBeg + ((_subbits - _subidbits) / 8);

			enforce((_subbits - _subidbits) % 8 == 0, "TODO: handle subpacket IDs < 8 bits");
			
			ubyte[] pSubPkt = pSrc[uSubDatBeg .. uSubDatEnd];

			_extractFrom(pSubPkt);
			_hasData = true;
		}

		return _hasData;
	}

	/++ Read out data as big endian +/
	bool read(ulong item, ulong comp, ubyte[] pDest){
		assert(pDest.length >= _szeach);
		if(!_hasData) return false;

		ulong uBeg = item*(_comps*_szeach) + comp*_szeach;
		ulong uEnd = uBeg + _szeach;

		if(uEnd >= _data.length) return false;

		ulong s,d;
		for(s = uBeg, d = 0; s < uEnd; ++s, ++d){
			pDest[d] = _data[s];
		}
		return true;
	}

	/++ Mark internal buffer as empty +/
	void clear(){
		_data[] = 0;
		_ttRef = 0L;
		_hasData = false;
	}
}

