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

/++ Reads L0 data including bit-fields and sub-commutated regions +/
module dastelem.decode;

import std.algorithm: canFind, map;
import std.array:     array;
import std.bitmanip:  write;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.string:    join, replace, strip;
import std.typecons:  Tuple, tuple;

import das3.log:        warnf;
import das3.producer:   ProdException, StreamExc;

import dastelem.dtypes: jval, JsonValue, 
                        dval, EncodingType, encIsNumeric, encodingType;
                        
import dastelem.packet: isUsableL0Pkt, readAs, BE, LE;

/* ************************************************************************* */

enum MAX_COMP = 3;  // Maximum number of vector components
enum ID_BYTES = 2;  // number of bytes in a stored sub-commutation id

void _setComp(T)(T[] pAry, ref JsonValue jvAry){
	foreach(i, ref jv; jvAry.array){
		pAry[i] = to!T(jv.integer);
	}
}

enum RefType {UNKNOWN=0, FIXED_VAL, CHAN_VAL, PKT_TIME};

package struct ChanDecoder {

	int      _curItem;       // The next item to read out
	int      _ready;         // The actual number of items read.  Could be
	                         //   short due to packet truncation
	bool[]   _truncWarn;     // Per component truncation warning issued.

	// All channels
	string   _name;          // My path in the config data (for error messages)
	uint     _L0Id;          // My L0 ID, used for checks

	// Unpacked information
	int      _bytesEa;       // Storage bytes per item on read-out
	EncodingType _encoding;  // Interpretation of the bytes on read-out
	
	int      _items;         // Then max number of items I'm supposed to get
	int      _comps;         // Number of components in each item

	// Sequence channels
	bool _isSeq;             // True if this is a sequence
	RefType _refType;        // Special reference values
	long[MAX_COMP] _refVal;  // The reference value
	double[MAX_COMP] _incVal;// the increment amount (can be non integer)

	// Packet data channels
	int _bits;               // Size of each item
	int[MAX_COMP] _start;    // Value start locations in bits
	int[MAX_COMP] _pad;      // Padding between repeated items
	int[MAX_COMP] _padEvery; // How often to apply the padding 
	
	// Sub-commutated data IDs
	bool   _subCom;          // If true, channel requires a given sub-comm ID
	short[] _subIds;         // Required sub-com ID
	int    _idItems;         // Number of times the sub-com ID occurs

	int    _idStart;         // Location of first sub-com ID field
	int    _idBits;          // size of the sub-id field
	int    _idPad;           // padding between repeated sub-regions
	EncodingType _idEnc;     // Encoding type for the sub-com ID field


	// flat array for all extracted items.  Data are stored here byte aligned
	// Total size is bytes_each * components * items

	ubyte[] _data;  // <-- Punt this for small vectors, it uses the heap!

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

		_comps = 1; // <-- Until the length of the start or interval arrays say otherwise
		_items    = to!uint(jvChan["items"].jval!int);
		_bytesEa  = jvChan["bytes"].jval!int;

		// we have a problem.  byte and ubyte can be either a number, or a string
		// (yay!)  Assume at this level all encodings are for numbers

		if(encIsNumeric(_idEnc) && !([1,2,4,8].canFind(_bytesEa)) ){
			throw new ProdException(StreamExc.Server, format!(
				"%s, output byte size for numeric data is %d, must one of 1,2,4,8"
			)(_name, _bytesEa));
		}

		_encoding = encodingType( jvChan["enc"].jval!string );

		// Data that comes from pre-programmed sequences
		if("minval" in jvChan){
			_isSeq = true;

			// You can't have a sequence begin without a sequence increment unless 
			// you're only one item long
			if((_items != 1) && !("interval" in jvChan))
				throw new ProdException(StreamExc.Server, format!(
					"%d items channel '%s', sequence increment value is missing."
				)(_items, _name));

			string[] pRef = ("seqref" in jvChan) ? jvChan["seqref"].jval!(string[]) : [];
			string[] pMin = jvChan["minval"].jval!(string[]);
			string[] pInc = ("interval" in jvChan) ? jvChan["interval"].jval!(string[]) : [] ;

			_comps = to!int(pRef.length);

			// Check for a consistent set of sequence reference point types across
			// all vector components
			foreach(i; 1.._comps){
				if(["pkttime","channel"].canFind(pRef[0])){
					if(pRef[i] != pRef[0]){
						throw new ProdException(StreamExc.Server, format!(
							"channel '%s' comp. %d, inconsistant sequence reference type (%s)"
						)(_name, i, pRef[i]));
					}
				}
			}		

			foreach(i; 0.._comps){
				_refVal[i] = 0; // zero the ref, will be set on each read
				
				// Is the reference value taken from an API call or a bit read?
				switch(pRef[i]){

				case "pkttime":
					if(_refType == RefType.init)
						_refType = RefType.PKT_TIME;
					break;
				case "channel":
					if(_refType == RefType.init)
						_refType = RefType.CHAN_VAL;

					// Make sure the start point and item size are defined
					if(!("start" in jvChan) || !("bits" in jvChan)){
						throw new ProdException(StreamExc.Server, format!(
							"channel '%s', comp %d: sequence reference value bit location or "~
							"size is not defined"
						)(_name, i));
					}

					break;
				case "value":
					_refVal[i] = to!long(pRef[i]);
					break;

				default:
					throw new ProdException(StreamExc.Server, format!(
						"channel '%s', unknown sequence reference type %s"
					)(_name, pRef[i]));
				}

				// Allow sequence increments to have underscores in the 
				// values, similar to 7_000_000.
				if(pInc.length > i){
					string sTmp = pInc[i].replace("_","").strip();
					if(sTmp.length > 0)
						_incVal[i] = to!double(sTmp);  // convert & save the increment
					else
						_incVal[i] = 0.0;	  // the empty string case
				}
				else{
					_incVal[i] = 0.0;      // the null array case
				}
			}
		}

		// Data that comes from any L0 packet fields
		if("start" in jvChan){
			_comps = to!int(jvChan["start"].array.length);

			if(_comps > 3){
				throw new ProdException(StreamExc.Server, format!(
					"channel '%s', length %d componet vectors are not yet supported.")(
					_name, _comps
				));
			}

			_setComp(_start, jvChan["start"]);

			_bits = jvChan["bits"].jval!(ushort); // all components must be same size

			if(_bits < 1)
				throw new ProdException(StreamExc.Server, format!(
					"channel '%s', source bit size must be > 0.")(_name)
				);

			// Make sure that the bytes each are big enough.  You can always
			// place output in spares array if desired.
			int nSzCheck = ((_bits % 8) > 0) ? _bits / 8 + 1 : _bits / 8;
			if(_bytesEa < nSzCheck)
				throw new ProdException(StreamExc.Server, format!(
					"%s output bytes size %d is too small for %d bit values"
				)(_name, _bytesEa, _bits));

		}
		else{
			// The only channel that can get away with no start bit is a generator that
			// doesn't have a local reference
			if(!("seqref" in jvChan))
				throw new ProdException(StreamExc.Server, format!(
					"channel '%s', is neither a sequence or a bit-extractor, so what is it?"
				)(_name));
		}	

		// Optional fields from L0 packet reading
		if("pad" in jvChan)
			_setComp(_pad, jvChan["pad"]);

		if("padevery" in jvChan)
			_setComp(_padEvery, jvChan["padevery"]);
		else
			_padEvery = 1;

		// Data that's conditionally set depending on a sub-commutation field
		if("subid" in jvChan){
			enforce(_bits > 0);
			_subCom   = true;
			_subIds   = jvChan["subid"].jval!(short[]);
			if(_subIds.length > 2){
				throw new ProdException(StreamExc.Server, format!(
					"channel '%s', segmenting values across %d sub-comm IDs "~
					"is not yet supported."
				)(_name, _subIds.length));
			}
			if((_subIds.length > 1)&&((_bits % 8) != 0)){
				throw new ProdException(StreamExc.Server, format!(
					"channel '%s', currently using a cheap byte-copy re-assembly for"~
					"segmented, sub-commutated values.  Re-assembling values that are "~
					"not an even number of bytes is not yet supported."
				)(_name));
			}

			_idItems  = jvChan["numids"].jval!int;
			_idStart  = jvChan["idstart"].jval!int;
			_idPad    = jvChan["idpad"].jval!int;
			_idEnc    = encodingType( jvChan["idenc"].jval!string );
			_idBits   = jvChan["idbits"].jval!int;

			if(_idBits > 16){
				throw new ProdException(StreamExc.Server, format!(
					"channel '%s' sub-com IDs are %d bits, expected 16 or less"
				)(_name, _idBits));
			}

			if((_idItems != 1)&&(_idItems != _items)){
				throw new ProdException(StreamExc.Server, format!(
					"channel '%s', number sub-com IDs expected to be 1 or %d, not %d"
				)(_name, _items, _idItems));
			}

			_idData.length = ID_BYTES*_idItems;
			_idVals.length = _idItems;
		}
		
		// reserve space for my extraction area. (_bytesEa == _szeach in old code)
		if(!_isSeq)
			_data.length = _bytesEa*_comps*_items;
		else
			_data.length = long.sizeof *_comps*_items;

		_truncWarn.length = _comps;
		_truncWarn[] = false;
	}

	/++ Return the internal buffer's encoding +/
	Tuple!(EncodingType, short) encoding()
	{
		if(!_isSeq) 
			return tuple(_encoding, cast(short) _bytesEa);
		else
			return tuple(EncodingType.LE_INT, cast(short) 8);
	}

	@property int items(){ return _items;}

	/++ Extract data into internal buffer
	 +  
	 + In the fashion of common bitstream documentation, the 0th order bit is
	 + the HIGH BIT *not* the low bit. 
	 +
	 + Returns:  true if data were extracted, false otherwise
	 +/
	bool decode(L0PKT)(ref L0PKT pkt){

		// Clear the old data first
		_data[] = 0;
		_idVals[] = 0;  // does this work if length == 0 ?
		_curItem = -1;
		_ready = 0;
		
		// There are three options for sub-comm fields:
		// 1. No subcom
		// 2. Get 1 subcom ID
		// 3. Get a subcom ID for each item.

		// Most common case, regular data that is not sub-commutated
		if(!_subCom && !_isSeq){
			_ready = _extractData(pkt);

			_ready = _items; // I need to rethink my life

			_curItem = (_ready > 0) ? 0 : -1;
			return (_ready > 0);
		}

		// second most common case, sequences (usually time values)
		if(_isSeq){
			_ready = _extractSeq(pkt);

			_ready = _items; // I need to rethink my life

			_curItem = (_ready > 0) ? 0: -1;
			return (_ready > 0);
		}
		
		// The dreaded third option... sub-commutated fields
		// First extract all the sub-com IDs
		int nIds = _extractIds(pkt);
		if(nIds) _convertIds(nIds);
		int nRead = _extractData(pkt);  // maybe

		// If the any sub-com Id's match my Id then I have data.

		/*
		if((nIds == 0)||(nRead == 0)){
			_ready = 0;
		}
		else if(nIds == 1){
			_ready = (_idVals[0] == _subIds[$-1]) ? nRead : 0;
		}
		else{
			int nMax = (nIds < nRead) ? nIds : nRead;
			for(int i = 0; i < nMax; ++i){
				if(_idVals[i] == _subIds[$-1]) // last sub-com id says field is ready?
					++_ready;
			}
		}*/

		_ready = _items; // I need to rethink my life

		_curItem = (_ready > 0) ? 0 : -1;
		return (_ready > 0);
	}

	// The number of items waiting to be read in the channel
	@property int readyItems() const{ 
		return _ready;
	}

	int _extractData(L0PKT)(ref L0PKT pkt)
	{
		ubyte[] pSrc = pkt.bytes();

		return _extractTo(
			_data, _encoding, _bytesEa,
			pSrc, _items, _comps, _bits, _start[], _pad[], _padEvery[]
		);
	}

	int _extractIds(L0PKT)(ref L0PKT pkt)
	{
		ubyte[] pSrc = pkt.bytes();

		int[1] aStart = [_idStart];
		int[1] aPad   = [_idPad];

		return _extractTo(
			_idData, _idEnc, ID_BYTES,
			pSrc, _idItems, 1, _idBits, aStart[], aPad[],
		);	
	}

	void _convertIds(int nIds){
		switch(_idEnc){
		case EncodingType.UBYTE:
		case EncodingType.BE_UINT:
			foreach(i; 0..nIds){
				_idVals[i] = _idData[i*2 .. (i+1)*2].readAs!(ushort, BE);
			}
			break;
		case EncodingType.BYTE:
		case EncodingType.LE_UINT:
			foreach(i; 0..nIds){
				_idVals[i] = _idData[i*2 .. (i+1)*2].readAs!(ushort, LE);
			}
			break;
		default:
			throw new ProdException(StreamExc.Server, format!(
					"channel '%s' sub-com IDs are in an unhandled encoding"
				)(_name));
		}
	}

	int _extractSeq(L0PKT)(ref L0PKT pkt)
	{
		// Write the reference value
		if(_refType == RefType.PKT_TIME){
			foreach(i; 0.._comps)
				_refVal[i] = pkt.ttScet();
		}
		else{
			if(_refType == RefType.CHAN_VAL){
				int nRead = _extractTo(
					_data, _encoding, _bytesEa, pkt.bytes(), 1, _comps, _bits, _start[],
				);
				
				if(nRead != 1)
					return 0;
				
				foreach(i; 0.._comps){
					_refVal[i] = _data[i*_bytesEa .. (i+1)*_bytesEa].dval!long(_encoding);
				}
			}
		}

		// Now write the data buffer
		size_t uBlkLen = _bytesEa*_comps;
		foreach(i; 0.._items){
			foreach(j; 0.._comps){
				size_t uBeg = uBlkLen*i + j*_bytesEa;
				
				_data.write!(long,LE)(_refVal[j] + to!long(i*_incVal[j]), uBeg);
			}
		}
		return _items;
	}

	/++ Extract a repeating set of bits to byte aligned output.
	 + 
	 + Extracted items are not byte-swapped, merely byte aligned.  
	 +
	 + Signed values have the sign extended if the destination space is larger than
	 + the source space.  The smallest signed value allowed is 2-bits.  Assumes 2's
	 + complement for any signed values.
	 +
	 + Params:
	 +    pData = Destination byte array.  Must be items * comps * bytesEa long
	 +    encType = The destination encoding type
	 +    bytesEa = The number of output bytes for each item
	 +
	 +    pSrc  = The input data source
	 +    items = The number of items to extract (an item can be a vector)
	 +    comps = The number of componets in each item, this is 1 for scalars
	 +    bits  = The number of source bits in each component
	 +    start = The starting bit offset for first value of each component
	 +    pad   = The number of pad bits between each component
	 +    padEvery = How often to apply the pad between input values: 
	 +               1 means after every read, 2 means after every other, 
	 +               and so forth.
	 + Returns:
	 +    The number of items extracted, which is less then the number of values
	 +    extracted if each item is a vector.
	 +/
	int _extractTo(
		ubyte[] pData, EncodingType encType, int bytesEa, 
		ubyte[] pSrc, int items, int comps, int bits, int[] start,
		int[] pad = [0,0,0], int[] padEvery = [1,1,1]
	){
		// Generic extraction.  Many pre-computed optimizations are possible,
		// especially when data are already byte aligned! As time permits and
		// the need arises, detect these situations in the constructor and 
		// run optimized extractors instead.

		// bits - Size checked in constructor, assume > 0
		// bytesEa - Size checked in constructor, assume big enough

		// Setup for sign extension, if needed.

		bool bExtendSign = ((bits < (bytesEa*8)) && (bits > 1) && (
			(encType == EncodingType.LE_INT) || (encType == EncodingType.BE_INT) || 
			(encType == EncodingType.BYTE)
		));
		
		ubyte uNegCheck, uNegBits; // OR in uNegBits to set 2's complement negative
		if(bExtendSign){
			int iSignBit = (bits - 1) % 8;  // where 7 = highest bit.
			uNegCheck = (0x1u << iSignBit) & 0xFF;
			uNegBits  = (0xFFu << (iSignBit+1)) & 0xFF;  // for partial bytes
		}

		// Pre calc:  If these items are not an even number of bits wide then part
		// of the first byte for each value will need to be masked off.
		ushort uMask = (bits % 8 == 0) ? 0xFFFF /* aka keep all */: 
			cast(ushort) ( ~(0xFFFFu << (bits % 8)) );

		int nItemsRead = 0;
		ulong[MAX_COMP] padAccum = 0;

		for(ulong i = 0; i < items; ++i){  // Item blob

			for(ulong c = 0; c < comps; ++c){  // Component in item

				if(pad[c] && (i > 0) && (i % padEvery[c] == 0))
					padAccum[c] += pad[c];

				ulong iBegBit = start[c] + bits*i + padAccum[c];  // first valid input bit pos.
				ulong iEndBit = iBegBit + bits-1;                 // last valid input bit pos.

				ulong iBegByte = iBegBit / 8;  // The first valid input byte position
				ulong iEndByte = iEndBit / 8;  // The last valid input byte position

				// If end byte is out of reach just stop interpreting stuff, but
				// do try the next loop as vector components may be arranged in
				// series (0x202) instead of in parallel (0x20f).
				if(iEndByte >= pSrc.length){
					if(!_truncWarn[c]){
						warnf("Truncation warning for channel '%s', component %d @ byte %d", 
							   _name, c, pSrc.length - 1
						);
						_truncWarn[c] = true;
					}
					break;
				}

				// Find out how much to shift each byte down assumes bits are numbered
				// as: 0, 1, 2, 3, 4, 5, 6, 7 in serial data transmission definitons, 
				// which is *opposite* of the bit positions for sign bits, etc.
				ubyte uShift = 7 - (iEndBit%8);
				
				// Get the end of the output region.  Memory layout is:
				//     [item][component][byte]
				long iDestBeg = i*comps*bytesEa + c*bytesEa;
				long iDestEnd = iDestBeg + (bytesEa - 1);

				// Clear the output region, it may have sign bits and other junk
				pData[iDestBeg .. iDestEnd+1] = 0u;

				// Extract bits in each item backwards so that we are automatically
				// shifted low.
				long iSrc = iEndByte;  // last source byte
				long iDest = iDestEnd;

				// Fill each destination byte
				while(true){

					// Take this byte and the one before it and add it to a short 
					// TODO: fails if interpt iSrc == 0 (1st byte of whole input packet!)
					ushort uSrc = (pSrc[iSrc-1] << 8) | pSrc[iSrc];

					uSrc = uSrc >> uShift;  // Shift it down

					// If this is the first byte of the input set, mask off earlier bits
					// (mask might be all 1's, so could keep everything)
					if(iSrc == iBegByte)
						uSrc &= uMask;

					pData[iDest] = to!ubyte(uSrc & 0xFFu); // save the last byte

					// If the source or the dest is out of space, I'm done.
					if((iDest == iDestBeg)||(iSrc == iBegByte)){
						break;
					}
					
					--iSrc;  // go to the previous source pair...
					--iDest;
				}

				if(bExtendSign){   // A signed value, may need sign extension

					if(pData[iDest] & uNegCheck){   // Highest bit of last byte is 1 ...

						pData[iDest] |= uNegBits;    // ... set all higher bits to 1
						
						// ... and set all previous bytes in output buffer to 1
						for(long iSignByte = iDest - 1; iSignByte >= iDestBeg; --iSignByte)
							pData[iSignByte] = 0xFFu;
					}
				}
			}
			++nItemsRead;
		}

		return nItemsRead;
	}


	/++ Provide the next item.  
	 +
	 + For sub-commutated data, receiving a empty array does not mean that the
	 + next read will also be empty.  You have to keep reaading for .items() 
	 + times to get everything.
	 +
	 + 
	 +/
	ubyte[] nextItemBytes(){

		if(_curItem >= _items) return [];

		long iBeg = _curItem*(_comps*_bytesEa);
		long iEnd = iBeg +_comps*_bytesEa;

		// Sub-commutated data might not have a valid item on this read
		if(_subCom){

			if(_idVals[ $ > 1 ? _curItem : 0  ] != _subIds[$-1]){
				++_curItem;
				--_ready;
				return [];
			}
			else{
				// HACK ALERT!
				// TODO: Remove this code and replace with a considered and
				//       general handling of split fields!
				
				// re-assemble the split field, by finding the provious ID
				// an then copy this value in to the upper bytes of it and
				// returning the previous one.
				if(_subIds.length > 1){
					
					assert(_idVals.length > 1);
					assert(_subIds.length == 2);

					bool bFound = false;
					for(int iFirstPart = _curItem -1; iFirstPart >= 0; --iFirstPart){
						if(_idVals[iFirstPart] == _subIds[0]){
							_reAssemble(  /* slide in first part */
								_data, 
								_encoding, /* <-- must be BE or LE type */
								_bits/8,                      // size of each value
								iBeg,                         // index of dest bytes
								iFirstPart*(_comps*_bytesEa), // index of extra bytes
								_bytesEa                      // size of each slot
							);
							bFound = true;
							break;		
						}
					}

					if(!bFound){
						++_curItem;
						--_ready;
						return [];
					}
				}
				// End HACK Alert!

				// Nothing special to do if subcom is one item long
				// regular iBeg and iEnd above do the job
			}
		}
		
		_curItem += 1;
		_ready -= 1;

		return _data[iBeg .. iEnd];
	}

	// Hacky reassembly of split values 
	// TODO: Throw this away when general split values are handled.
	void _reAssemble(
		ubyte[] pData, EncodingType et, int nPartSz, long iHiSlot, long iLoSlot,
		int nSlotSz
	){

		assert((_bits >= 8) && ((_bits % 8) == 0));
		assert((nPartSz > 0) && (nPartSz < nSlotSz));

		if((et == EncodingType.BE_INT)||(et == EncodingType.BE_UINT)){

			for(int i = 0; i < nPartSz; ++i){  // Shift current high
				pData[iHiSlot+i] = pData[iHiSlot + nPartSz+i];
				pData[iHiSlot+nPartSz+i] = pData[iLoSlot+nPartSz+i];
			}
		}
		else{
			assert((et == EncodingType.LE_INT)||(et == EncodingType.LE_UINT));

			for(int i = 0; i < nPartSz; ++i){
				pData[iHiSlot+i] = pData[iLoSlot + nPartSz + i];
			}
		}
	}

	/++ Read out data as big endian +/
	bool read(ulong item, ulong comp, ubyte[] pDest){
		assert(pDest.length >= _bytesEa);
		if(_ready == 0) return false;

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

