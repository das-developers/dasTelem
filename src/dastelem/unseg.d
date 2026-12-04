// Copyright (C) 2024-2026 Chris Piker <chris-piker@uiowa.edu>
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

/* Unsegmentor */

/++ Handle unsegmentation of packets, this depends on segno being set in the
 + packet telemetry database by the upstream importer
 +/
module dastelem.unseg;

import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.json:      JSONValue;
import std.range:     ElementType, isInputRange;
import std.string:    toLower;

import das3.log:      errorf, warnf;

import dastelem.packet: isUsableL0Pkt, SegState, NOT_SEGMENTED;
import dastelem.dtypes: jval;

private alias JsonValue = JSONValue;  // The caps bug me


enum MIN_HDR_SZ = 14;  // make this a compile time or DB variable

/++ Unsegment packets as they pass through.
 +
 + Packets that are not part of a segmented set are passed through by 
 + references, making this a light weigh range operator for non-segmented
 + data.  
 +
 + Segment packets are accumlated on the heap, but into a single continuous buffer,
 + and may run a little slower, hopefully the effect in negligible, we'll see.
 +/
Unsegmentor!R unsegment(R)(R packets, JsonValue jvConf){
	return Unsegmentor!R(packets, jvConf);
}

/* ************************************************************************ */

struct CcsdsSegSet(L0PKT)
	if( isUsableL0Pkt!L0PKT)
{
	L0PKT _bigPkt;

	// the last segment I added, segments are expected to arrive in order
	int _lastSegIdx = -1;
	bool _ready = false;

	void clear(){
		_lastSegIdx = -1;
		_bigPkt.valid(0);
		_ready = false;
	}

	@property bool ready(){
		return _ready;
	}

	// Return true if the segment set is complete.
	bool addPkt(ref L0PKT segPkt){
		_ready = false;  // assume we're never ready until proven to be so
		size_t uOldLen;

		enforce(!segPkt.segNone, 
			"Upstream logic error, grouping is None, but CcsdsSegSet in use."
		);

		// If this packet is the first one, flush the queue
		if(segPkt.segFirst){
			// Check that it's a first segment, 
			enforce(segPkt.segno == 0, "Logic error, first pkt in seg set is not at index 0");

			// copy in all the bytes for the new packet, even the header			
			_bigPkt.buffer[0..segPkt.bytes.length] = segPkt.bytes;
			_bigPkt.segState(SegState.None);
			_bigPkt.ttCal = segPkt.ttCal;
			_bigPkt.segno = NOT_SEGMENTED;
			_bigPkt.mtok  = segPkt.mtok;
			_bigPkt.crc   = 0; // Recalculate at end
			_bigPkt.origBytes = segPkt.origBytes;
			_lastSegIdx = 0;
			return false;   // Not a complete set
		}

		// Must be a continuation of some sort, may be last packet
		enforce(segPkt.segno != 0, "Logic error, continuation packet at index 0");

		// Make sure the segment before this one was stored
		if(segPkt.segno != (_lastSegIdx + 1)){
			warnf(format!"Dropping x%03x packet at %s, segment number is %d, expected %d"(
				segPkt.id, segPkt.utc(), segPkt.segno, _lastSegIdx + 1
			));
			goto FAIL;
		}

		// make sure the time fields match
		if(segPkt.ttScet != _bigPkt.ttScet){
			warnf(format!"Dropping x%03x packet at %s, new time %s, does not match seg 0 time %s"(
				segPkt.id, segPkt.utc(), segPkt.ttScet, _bigPkt.ttScet
			));
			goto FAIL;
		}

		uOldLen = _bigPkt.bytes().length;
		// Increase the valid range in the backing buffer
		_bigPkt.valid(_bigPkt.valid + segPkt.data.length);  
		
		// Copy in payload bytes from the new packet	(not the header)
		_bigPkt.buffer[uOldLen .. uOldLen + segPkt.data.length] = segPkt.data;
		
		_lastSegIdx = segPkt.segno;
		_ready = segPkt.segLast;

		if(segPkt.origBytes != 0) 
			_bigPkt.origBytes += (segPkt.origBytes - segPkt.header.length);

		return _ready; // if last segment, we're ready

	FAIL:  // If triggered, empty all packet data, so don't call this for a segno = 0 packet
		_bigPkt.valid(0);
		_lastSegIdx = -1;
		return false;
	}
}

/* ************************************************************************ */
struct Unsegmentor(R)
	if(isInputRange!R && isUsableL0Pkt!(ElementType!R) )
{

	alias L0PKT = ElementType!R;

	R         _packets;            // The upstream range
	CcsdsSegSet!(L0PKT)[uint] _mSegSet;
	int       _dropped;

	// zero is never a legal packet ID, if this is 0, emitt upstream front,
	// if not zero, emitt big pkt with given packet ID
	ushort    _emitt;             
	
	this(R packets, JsonValue jvConf){
		_emitt = 0;
		_packets = packets;
		_dropped = 0;
		if(_packets.empty) return;

		// Going to need a temporary instance of the L0Pkt for checks
		L0PKT tmpRow;

		foreach(string sPktId; jvConf.object.byKey()){
			ushort uPktId = to!ushort(sPktId[1..$], 16);

			bool bMissing = false;
			foreach(sKey; ["base","segments","max_bytes_ea"]){
				if(!(sKey in jvConf[sPktId].object)){
					errorf(format!"Dropping packet type %s, '%s' missing from config"(sPktId, sKey));
					bMissing = true;
					break;
				}
			}
			if(bMissing)
				continue;

			if(jvConf[sPktId]["base"].str.toLower() != "ccsds"){
				errorf(format!"Segmentation convention type %s is not yet supported"(
					jvConf[sPktId]["base"].str
				));
				continue;
			}

			int nSeg = jvConf[sPktId]["segments"].jval!int;
			if(nSeg < 0){
				errorf(format!("Dropping packet type %s, error in config file, "~
					"segments %d < 0")(sPktId, nSeg));
				continue;
			}
			if(nSeg == 0){
				errorf(format!("Dropping packet type %s, reassebling a variable"~
					"number of segments is not yet implemented")(sPktId)
				);
				continue;
			}
			if(nSeg > 64){
				errorf(format!("Dropping packet type %s, only 64 segments are "~
					"currently supported for each set not %d")(sPktId, nSeg));
				continue;
			}

			int nMaxBytes = jvConf[sPktId]["max_bytes_ea"].jval!int;
			if((nMaxBytes*nSeg) > tmpRow.maxBytes){
				errorf(format!("Dropping packet type %s, fully reassembled packets "~
					"must be less then %d bytes long. Can't handle %d byte packets "~
					"(recompile to change the limit)")(
						sPktId, tmpRow.maxBytes, (nMaxBytes*nSeg)
				));
				continue;
			}
			if(nMaxBytes < (MIN_HDR_SZ + 1)){
				errorf(format!("Dropping packet type %s, max_bytes_ea, %d to small "~
					"(less then %d bytes) to be believable")(
					sPktId, nMaxBytes, MIN_HDR_SZ + 1
				));
				continue;
			}

			_mSegSet[uPktId] = CcsdsSegSet!(L0PKT)();  // Okay looks good, save it
		}

		// Examine front, if it's a segment set, then try and build it.
		_accumulate();
	}

	@property bool empty(){
		if(_emitt)
			return !(_mSegSet[_emitt].ready());
		else
			return _packets.empty();
	}


	/++ This return either the upstream packet, a reference to the big packet buffer.
	 + It is assumed that interleaved segmented packets are not received.  Throws
	 + if so.
	 +/
	@property ref L0PKT front(){
		if(_emitt)
			return _mSegSet[_emitt]._bigPkt;
		else
			return _packets.front;
	}

	// We always advance the upstream range when called.  Sometimes we
	// advance it more then once to un-segment a set.
	void popFront(){
		_packets.popFront();
		_accumulate();
	}

	void _accumulate(){
		if(_emitt != 0){                   // Clear the big-packet if any
			_mSegSet[_emitt].clear();
			_emitt = 0;
		}

		// Start accumulating a big packet.  If you get everything for any
		// one set, then set _emitt to non-zero.  If you get a non-segmented
		// packet in between, leave _emitt as zero and stop pop-ing the 
		// upstream range.
		while(true){

			if(_packets.empty)              // Can't keep going
				return;

			if(_packets.front.segNone)     // current packet can go as-is, since
				return;                     // _emitt == 0, this will be read

			ushort uPktId = to!ushort(_packets.front.id);

			if(!(uPktId in _mSegSet)){     // if encountered a segmented packet that
				_packets.popFront();        // I can't unsegment, skip it.
				_dropped += 1;
				continue;
			}

			if(_mSegSet[uPktId].addPkt(_packets.front)){  // Returns true if complete
				_emitt = uPktId;        // setting emitt to non-zero for bigPkt output
				return;
			}

			// else, new packet was a segment, but didn't complete a set try to
			// get more...
			_packets.popFront();
		}
	}
}
