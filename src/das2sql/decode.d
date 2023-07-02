/++ Tracer L0 packet decoder that understands L1 coordinates. +/
module tracers.l1.decode;

import std.conv:      to;
import std.exception: enforce;
import std.format:    format;

import tracers.l0.telemdb: as, Row;
import tracers.l0.packet: L0Pkt;

import das2.log:      warnf;
import das2.units:    Units, UNIT_DIMENSIONLESS;

/* ************************************************************************* */

package struct Channel {
	string   _param;
	uint[]   _start = [0]; // Value start location in bits, one element / component
	ushort   _bits  =  0;  // Size of each item
	ushort[] _pad   = [0]; // Padding between repeated items, one element / component
	double   _coordinc;    // Coordinate change between successive items
	uint     _items;
	string   _incdim;
	Units    _incunit;

	string _subpkt;    // A named sub-packet region for sub-commutated fields
	int    _subid;     // ID of this channel withing the named sub-packet region
	int    _substart;  // where subpacket starts in larger APID
	int    _subbits;   // size of subpacket
	ushort _subidbits; // size of the sub-id field

	// Repeated subpackets
	int    _suboccurs;  // Repeated sub-regions in a larger packet
	int    _subpad;     // padding between repeated sub-regions
	ulong  _subinc;     // Coordinate change between successive sub-packets

	// flat array for all extracted items.  Data are stored here byte aligned
	// Total size is components * items * suboccurs * size_each
	ubyte[] _data;

	ulong   _ttRef;    // The current time reference coordinate for extracted data
	uint    _comps;    // Number of components (from _start.length)
	ulong   _szeach;   // The storage size of each item

	bool _hasData;

	bool[] _truncWarn; // Don't issue per component truncation warnings
	                   // more then once

	@property uint items(){return _items;}
	@property string incdim(){ return _incdim;}
	@property Units incunit(){ return _incunit;}
	@property float coordinc(){ return _coordinc;}

	ulong incNanoSec(){
		if(_incdim != "time")
			throw new Exception(format!"Channel %s items do not increment in time!"(_param));
		
		switch(_incunit.toString()){
			case "s": return to!ulong( (cast(double)_coordinc)*1e9);
			case "ms": return to!ulong( (cast(double)_coordinc)*1e6);
			case "μs": return to!ulong( (cast(double)_coordinc)*1e3);
			case "ns": return to!ulong( (cast(double)_coordinc));
			default:
				throw new Exception(format!"Unknown time units %s"(_incunit));
		}
	}

	@property bool hasData(){ return _hasData;}

	/++ Size of each value from the channel, in bits +/
	@property ushort bits(){return _bits;}

	/++ Look for the items:
	 +  start, bits, items, pad, coordinc, incunit, subpkt, subid, substart, 
	 +  subbits, subidbits, suboccurs, subpad
	 +/
	this(ref Row row){

		_hasData = false;

		// Channel information regardless of source
		_param = row["param"].as!string;
		_start = row["start"].as!(uint[]);
		_bits  = row["bits"].as!ushort;   // all components must be same size

		if(_bits == 0)
			throw new Exception("Channel source bit size must be > 0.");

		_items = row["items"].as!uint;
		if(!row["pad"].isNull){
			_pad = row["pad"].as!(ushort[]);
		}
		else{
			_pad.length = _start.length;
			_pad = [0];
		}
		_coordinc = row["coordinc"].isNull ? 0.0 : row["coordinc"].as!float;
		_incunit  = row["incunit"].isNull ? UNIT_DIMENSIONLESS : Units(row["incunit"].as!string);
		_incdim   = row["incdim"].as!string;

		if(!row["subpkt"].isNull)    _subpkt    = row["subpkt"].as!string;
		if(!row["subid"].isNull)     _subid     = row["subid"].as!int;
		if(!row["substart"].isNull)  _substart  = row["substart"].as!int;
		if(!row["subbits"].isNull)   _subbits   = row["subbits"].as!int;
		if(!row["subidbits"].isNull) _subidbits = row["subidbits"].as!ushort;

		if(!row["suboccurs"].isNull) _suboccurs = row["suboccurs"].as!int;
		if(!row["subpad"].isNull)    _subpad    = row["subpad"].as!int;
		if(!row["subinc"].isNull)    _subinc    = row["subinc"].as!int;

		// reserve space for my extraction area.  *Always* round up to the nearest
		// power of 2 bytes for each item
		_szeach = ((_bits / 8) + (_bits % 8 > 0 ? 1 : 0));
		if(_szeach==3) _szeach = 4;
		else{
			if((_szeach > 4)&&(_szeach < 8)) _szeach = 8;
		}
		assert(_szeach > 0);
		
		_comps = to!uint(_start.length);
		
		_data.length = _szeach*_items*_comps;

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

/* ************************************************************************ */

/++ Convert L0Pkts into byte-aligned fields with known coordinates.
 +
 + Each L0 packet can contain many channels of similar values.  These may be
 + repeated voltages in a housekeeping monitor, or repeated science data values
 + in a science packet.  Often the location of a data value within a packet
 + implies a coordinate change.
 +/
package struct Decoder {
	string _inst;
	ushort _apid = 0;
	Channel[] _chans;

	/++ Initial construction... not much here +/
	this(string inst, ushort apid){
		_inst = inst; _apid = apid;
	}

	/++ Extended construction, add a channel and return it's index +/
	int addChan(Row row){
		if(row["start"].isNull)
			return -1;
		_chans ~= Channel(row);
		return to!int(_chans.length - 1);
	}

	/++ Get a channel object +/
	Channel* getChan(size_t index){
		if((index >= 0)&&(index < _chans.length))
			return &(_chans[index]);
		else
			return null;
	}

	@property length(){ return _chans.length; }

	bool extract(L0Pkt[] rowSet){
		throw new Exception("Extracting data from segmented packet sets is not yet implemented");
	}

	/++ Given a packet, run through all channels and extract data +/
	bool extract(ref L0Pkt row){
		if(row.pkt.apid != _apid){
			throw new Exception(format!(
				"Bad input: CCSDS Packet with apid = %d given to decoder for apid %d"
			)(row.pkt.apid, _apid));
		}

		bool bAnySet = false;
		foreach(ref chan; _chans){
			// If we can extract data, GREAT!, otherwise just add fill
			if(chan.extract(row.ttCal, row.pkt.data[0..row.pkt.valid()]))
				bAnySet = true;
		}

		return bAnySet;
	}
}
