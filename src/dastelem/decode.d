module dastelem.decode;

import dastelme.jhelp:  JsonValue, jval;
import dastelem.packet: isUsableL0Pkt;

const EncodingType[string] g_mEncType;

shared static this(){
	g_mEncType = [
		"byte": BYTE, "ubyte":UBYTE, "utf8":UTF8, "BEint":BE_INT, "BEuint":BE_UINT, 
		"BEreal":BE_REAL,  "LEint":LE_INT,  "LEuint":LE_UINT,  "LEreal":LE_REAL
	];
}

/* ************************************************************************* */

enum MAX_COMP = 3;  // Maximum number of vector components
enum ID_BYTES = 2;  // number of bytes in a stored sub-commutation id

enum RefType {UNKNOWN=0, START=1, PKT_TIME=1};

package struct Channel {

	int      _curItem;       // The next item to read out
	int      _ready;         // The actual number of items read.  Could be
	                         //   short due to packet truncation
	bool[]   _truncWarn;     // Per component truncation warning issued.

	// All channels
	string   _name;          // My path in the config data (for error messages)
	uint     _L0Id;          // My L0 ID, used for checks

	int      _bytesEa;       // Storage bytes per item on read-out
	EncodingType _encoding;  // Interpretation of the bytes on read-out

	int      _items;         // Then max number of items I'm supposed to get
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
	short  _subId;           // Required sub-com ID 
	int    _idItems;         // Number of times the sub-com ID occurs

	int    _idStart;         // Location of first sub-com ID field
	int    _idBits;          // size of the sub-id field
	int    _idPad;           // padding between repeated sub-regions
	EncodingType _idEnc;     // Encoding type for the sub-com ID field


	// flat array for all extracted items.  Data are stored here byte aligned
	// Total size is bytes_each * components * items
	ubyte[] _data;

	// flat array for all extracted sub-comm IDs.  
	// Total size is bytes_each * sub-occurs, where bytes_each == 2
	// Since sub-commutation values are much like packet ID's assume
	// that they fit into a short.
	ubyte[] _idData;
	ushort[] _idVals;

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
		_ready   = 0;
		
		// All channels have these
		_name = pPath.join("/");
		_L0Id = to!uint(pPath[$-1]);

		_comps = 1; // <-- Until the length of the start or seqbeg arrays say otherwise
		_items = row["items"].as!uint;
		_bytesEa = jvChan["bytes"].jval!int;
		_encoding = g_mEncType[ jvChan["enc"].jval!string ];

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
			_subCom   = true;
			_subId    = jvChan["subid"].jval!int;
			_idItems  = jvChan["numids"].jval!int;
			_idStart  = jvChan["idstart"].jval!int;
			_idPad    = jvChan["idpad"].jval!int;
			_idEnc   = g_mEncType[ jvChan["idenc"].jval!string ];
			_idBits = jvCHan["idbits"].jval!int;

			if(_idBits > 16){
				throw new ProdException(StreamExc.Server, format!(
					"channel %s sub-com IDs are %d bits, expected 16 or less"
				)(_name, _idBits));
			}

			if((_idItems != 1)&&(_idItems != _items)){
				throw new ProdException(StreamExc.Server, format!(
					"channel %s sub-com IDs expected to be 1 or %d, not %d"
				)(_name, _items, _idItems));
			}

			_idData.length = ID_BYTES*_idItems;
			_idVals.length = _idItems;
		}
		
		// reserve space for my extraction area. (_bytesEa == _szeach in old code)
		if(!_isSeq)
			_data.length = _bytesEa*_comps*_items;

		_truncWarn.length = _comps;
		_truncWarn[] = false;
	}

	/++ Extract data into internal buffer
	 +  
	 + In the fashion of common bitstream documentation, the 0th order bit is
	 + the HIGH BIT *not* the low bit. 
	 +
	 + Returns:  true if data were extracted, false otherwise
	 +/
	bool extract(L0PKT)(ref L0PKT pkt){

		// Clear the old data first
		_data[] = 0;
		_idVals[] = 0;  // does this work if length == 0 ?
		_curItem = -1;
		_ready = 0;

		ubyte pSrc = pkt.bytes();
		
		// There are three options for sub-comm fields:
		// 1. No subcom
		// 2. Get 1 subcom ID
		// 3. Get a subcom ID for each item.

		// Most common case, regular data that is not sub-commutated
		if(!_subCom && !_isSeq){
			_ready = _extractData(pSrc);
			_curItem = (ready > 0) ? 0 : -1;
			return (_ready > 0);
		}

		// second most common case, sequences (usually time values)
		if(_isSeq){

			if(_refType == PKT_TIME){
				_refVal = pkt.ttScet();
			}
			else{

				// TODO: Add call to long function here since reading the
				//       reference value is only one item, and does not
				//       depend on the sequence length (_items) or the 
				//       number of subcom ids
				int nRead = _extractTo(pSrc, 1); 

				if(nRead == 1)
					_refVal = _data[0 .. _bytesEa]._conv!(_encoding, long);
				else{
					_refVal = 0; _curItem = -1; _ready = 0;
						return false;
				}

			}
			_curItem = 0;
			_ready = _items;
			return true;
		}
		
		// The dreaded third option... sub-commutated fields
		// First extract all the sub-com IDs
		int nIds = _extractIds(pSrc);
		if(nIds) _convertIds(nIds);
		nRead = _extractData(pSrc);  // maybe

		// If the any sub-com Id's match my Id then I have data.
		if((nIds == 0)||(nRead == 0)){
			_ready = 0;
		}
		else if(nIds == 1){
			_ready = (_idVals[0] == _subId) ? nRead : 0;
		}
		else{
			int nMax = (nIds < nRead) ? nIds : nRead;
			for(int i = 0; i < nMax; ++i){
				if(_idVals[i] == _subId) 
					++_ready;
			}
		}

		_curItem = (_ready > 0) ? 0 : -1;
		return (_ready > 0);
	}

	// The number of items waiting to be read in the channel
	@property int ready(){ 
		return _ready;
	}

	private int _extractData(ubyte[] pSrc){
		return _extractTo(
			_data, _bytesEa, _items, _comps, _bits, _start, _pad, _padEvery
		);
	}

	private int _extractIds(ubyte[] pSrc){

		int[] pStart;
		pStart.length = 1; pStart.ptr = &_idStart;
		pPad.length = 1;   pPad.ptr   = &_idPad;

		return _extractTo(
			_subData, ID_BYTES, _idItems, 1, _idBits, pStart, pPad, []
		);	
	}

	private void _convertIds(int nIds){
		switch(_idEnc){
		case UBYTE:
		case BE_UINT:
			foreach(i; 0..nIds){
				_idVals[i] = _idData[i*2 .. (i+1)*2].readAs!(ushort, BE);
			}
			break;
		case LE_UINT:
			foreach(i; 0..nIds){
				_idVals[i] = _idData[i*2 .. (i+1)*2].readAs!(ushort, LE);
			}
		}
		default:
			throw new ProdException(StreamExc.Server, format!(
					"channel %s sub-com IDs are in an unhandled encoding"
				)(_name));
		}
	}

	/++ Extract a repeating set of bits to byte aligned output.
	 + 
	 + Extracted items are not byte-swapped, merely byte aligned
	 +
	 + Params:
	 +    pData = Output byte array.  Must be items * comps * bytesEa long
	 +    bytesEa = The number of output bytes for each item
	 +    pSrc = The input data source
	 +    items = The number of items to extract
	 +    comps = The number of componest in each item
	 +    bits = The number of source bits in each item
	 +    start = The starting bit offset for first value of each component
	 +    pad = The pad amount between each component
	 +    padEvery = How often to apply the pad between input values 1 = 
	 +            after every read, 2 means after every other, and so forth.
	 +
	 + Returns:
	 +    The number of items extracted.  Which if all went right should
	 +    be: components * items.
	 +/
	private int _extractTo(
		ubyte pData, int bytesEa, ubyte[] pSrc, int items, int comps,
		int bits, int[] start, int[] pad, int[] padEvery
	){
		// Generic extraction.  Many pre-computed optimizations are possible,
		// especially when data are already byte aligned! As time permits and
		// the need arises, detect these situations in the constructor and 
		// run optimized extractors instead.

		for(ulong i = 0; i < items; ++i){  // Item in component

			for(ulong c = 0; c < comps; ++c){  // Component in blob

				ulong iBegBit = start[c] + bits*i + pad[c]*i;
				ulong iEndBit = iBegBit + bits;

				ulong iBegByte = iBegBit / 8;  
				ulong iEndByte = iEndBit / 8;

				// If end byte is out of reach just stop interpreting stuff, but
				// do try the next loop as vector components may be arranged in
				// series (0x202) instead of in parallel (0x20f).
				if(iEndByte >= pSrc.length){
					if(!_truncWarn[c]){
						warnf("Truncation warning for channel %s, component %d @ byte %d", 
							   _name, c, pSrc.length - 1
						);
						_truncWarn[c] = true;
					}
					break;
				}

				// Find out how much to shift each byte down
				ubyte uShift = (8 - (iEndBit % 8))%8;

				// Get the end of the output region.  Memory layout is:
				//     [item][component][byte]
				ulong uDest = i*comps*bytesEa + c*bytesEa + (bytesEa - 1);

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

					pData[uDest] = to!ubyte(uSrc & 0xFFu);  // Save the last byte

					--uDest;  // Go back to the previous one
				}
				++nRead;
			}
		}

		return nRead;
	}

	/++ Read out data as big endian +/
	bool read(ulong item, ulong comp, ubyte[] pDest){
		assert(pDest.length >= _bytesEa);
		if(!_hasData) return false;

		ulong uBeg = item*(_comps*_bytesEa) + comp*_bytesEa;
		ulong uEnd = uBeg + _bytesEa;

		if(uEnd >= _data.length) return false;

		ulong s,d;
		for(s = uBeg, d = 0; s < uEnd; ++s, ++d){
			pDest[d] = _data[s];
		}
		return true;
	}


	/++ Zero out the internal buffer, unset the current item +/
	void clear(){
		_data[] = 0;
		_idVals[] = 0;  // does this work if length == 0 ?
		_curItem = -1;
		_ready = 0;
	}
}

