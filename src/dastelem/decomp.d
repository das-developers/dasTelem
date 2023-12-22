/++ Decompression via plugin modules +/
module dastelem.decomp;

import std.json:      JSONValue;
import std.range:     ElementType, isInputRange;

import dastelem.packet: isUsableL0Pkt;

alias JsonValue = JSONValue;

/* Plugin Interface cc64-sp-ow-drt-v0.1 *********************************** */

struct Property {
	const char* name;
	const char* type;
	const char* value;
}

alias LogFunc = extern(C) int function(int nLevel, const char* srcfile, const char* msg);

alias PropFunc = extern(C) int function(const char* name, const char* type, const char* value);

alias ConfFunc = extern(C) byte function(int nLevel, LogFunc logMsg, PropFunc putProp);

alias DecompFunc = extern(C) int function(
	ushort uPktId, ubyte* pBuffer, uint uBufSz, const Property* pProps,
	uint uPropSz, PropFunc putProp, int nLevel, LogFunc logMsg
);

/* ************************************************************************ */

struct Plugin {
	int  nFailedLoad;    // Times I tried to load this and failed
	void* pDynObj;
	ConfFunc initFunc;
	DecompFunc decompFunc;
}

struct PlugDecomp(R)
	if(isInputRange!R && isUsableL0Pkt(ElementType!R) )
{

	alias L0PKT = ElementType!R;   // Source of data

	JsonValue _conf;               // Configuration info

	Plugin[] _plugins;             // The plugins that are loaded

	Plugin*[ushort] _mCall;

	this(R packets, JsonValue jvConf){
		
		
	}

	@property ref L0Pkt front() return { return _row; }

	@property bool empty(){ return _empty; }

private:


}

/* ************************************************************************ */

PlugDecomp!R plugDecomp(R)(R packets, JsonValue jvConf){
	return PlugDecomp!R(packets, jvConf);
}

