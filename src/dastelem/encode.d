/++ Invidudual data channel transformers +/

module dastelem.encode;

import std.algorithm: map;
import std.array:     array;
import std.conv:      to;
import std.json:      JSONValue;

import das2.producer: ProdException, StreamExc, StreamFmt;

import dastelem.packet: isUsableL0Pkt;

alias JsonValue = JSONValue;

/* ************************************************************************* */

/++ A codec for a set of channels that all feed into the same variable
 +
 + This structure is *not* repsponible for a header, it only cares about
 + converting L0 channel data to L1 channel data so the logic is basically
 + the same between das v2 & v3.
 +/
struct VarCodec
{
	string _name;     // remember my path for debug purposes
	uint[] _pL0Ids;
	Channel!L0PKT[int] _channels;
	int _curChan;

	this(ref JsonValue jvVar, string sConfPath)
	{
		_name = sConfPath;
		_curChan = -1;
		
		ulong uReserve = jvVar["packet"]["channels"].length;
		_pL0Ids.reserve = uReserve;
		_channels.reserve = uReserve;

		foreach(sId; jvVar["packet"]["channels"].object.byKey()){
			JsonValue jvChan = jvVar["packet"]["channels"][sId];
			uint uId = to!uint(sId);

			if(uId > int.max){
				throw new ProdException(StreamExc.Server, format!(
					"L0 Packet ID %d is greater then %d"
				)(uId, int.max));
			}
			_pL0Ids ~= [uId];

			_channels ~= [Channel(jvChan, [_name, "packet", "channels", sId])]
		}

	}

	/++ Get the list of Level 0 packet IDs that I understand in some way +/
	int[] idLevel0()
	{
		return _pL0Ids;
	}

	/++ Get the current number of items left in the ready channel +/
	int ready(){
		return (_curChan < 0) ? 0 : _channels[_curChan].ready();
	}

	// Get my channel for this L0 ID, return true if it got something *or* if
	// it could have got something had the right sub-com ID been present.
	bool read(L0PKT)(ref L0PKT l0Pkt)
	{
		int nId = l0Pkt.id();
		_ready = 0;

		if(!(nId in _channels)) 
			return false;

		if(_channels[nId].extract(l0Pkt)){
			_curChan = nId;
			return true;	
		}
	}

	// Write the requested number of component sets to a packet buffer.  Always
	// write, even if you have to output fill
	void write(L1PKT, SF)(uint uItems, ref L1PKT packet){
		// If the stream format is das2, then I have to promote everything to 
		// at least floating point values (yech).
	}
}