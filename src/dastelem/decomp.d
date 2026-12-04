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

/++ Decompression via plugin modules +/
module dastelem.decomp;

version(Windows){
	import core.runtime;
	import core.sys.windows.winbase: GetProcAddress;
}else{
	import core.sys.posix.dlfcn: dlopen, dlsym, dlerror, RTLD_LAZY, RTLD_LOCAL;
}

import std.conv:   to;
import std.format: format;
import std.json:   JSONValue;
import std.range:  ElementType, isInputRange;
import std.string: toStringz, fromStringz;

static import das3c;
import das3.log:    errorf, loglevel;
import das3.producer: Property, propType, PropType;
import das3.units:    UNIT_DIMENSIONLESS;


import dastelem.packet: L0Pkt, isUsableL0Pkt;

alias JsonValue = JSONValue;

private enum INTERFACE = "cc64-sp-ow-drt-v0.1";

/* Thread local storage for property writes from plugins ****************** */

private Property[] g_pProps;

/++ Get any decompressor properties that have been set via the propWrite 
 + callback.
 +/
Property[] decompProps()
{
	return g_pProps;
}

extern(C) int propWrite(const char* name, const char* type, const char* value)
{
	string sName = cast(string) name.fromStringz();
	PropType ptype = propType(cast(string) type.fromStringz());
	string sValue = cast(string) value.fromStringz();
	g_pProps ~= [ Property(sName, ptype, sValue, UNIT_DIMENSIONLESS) ];

	return cast(int)(g_pProps.length);
}

extern(C) int logWrite(int nLevel, const char* srcfile, int line, const char* msg)
{
	int nCurLevel = loglevel();
	if(nLevel > nCurLevel)
		das3c.daslog_funcf(nLevel, srcfile, null, line, "%s", msg);
	
	return nCurLevel;
}

/* Plugin Interface cc64-sp-ow-drt-v0.1 *********************************** */

struct PlugProp {
	const char* name;
	const char* type;
	const char* value;
}

// Defines a function pointer type
alias LogFunc = extern(C) int function(
	int nLevel, const char* srcfile, int line, const char* msg
);

// Defines a function pointer type
alias PropFunc = extern(C) int function(
	const char* name, const char* type, const char* value
);

// Defines a function pointer type
alias ConfFunc = extern(C) byte function(
	const PlugProp* pExtra, uint uProps, PropFunc putProp, int nLevel, LogFunc logFunc
);

// Defines a function pointer type
alias DecompFunc = extern(C) int function(
	ushort uPktId, ubyte* pBuffer, uint uBufSz, int nLevel, LogFunc logFunc
);

/* ************************************************************************ */

struct Plugin {
	ushort uPktId = 0;
	string sPath;
	bool bDidInit = false;
	void* pDynObj = null;
	ConfFunc confFunc = null;
	DecompFunc dcmpFunc = null;
}

Plugin[] loadPlugins(JsonValue jvConf)
{
	int nLevel = loglevel();
	Plugin[] pPlugins;

	OUTER: foreach(string sPktId; jvConf.object.byKey()){
		
		pPlugins ~= [Plugin()];  // <-- Usable or not, this is our plugin for this packet type.

		pPlugins[$-1].uPktId = to!ushort(sPktId[1..$], 16);

		if(jvConf[sPktId]["interface"].isNull()){
			errorf(format!"Dropping packet type %s, decomp interface not defined."(sPktId));				
			continue;
		}
		string sIFace = jvConf[sPktId]["interface"].str;
		if(sIFace != INTERFACE){
			errorf(format!"Dropping packet type %s, decomp interface '%s' is not supported"(
				sPktId, sIFace
			));
			continue;
		}
		if(jvConf[sPktId]["plugin"].isNull()){
			errorf(format!"Dropping packet type %s, decom plugin not defined."(sPktId));
			continue;
		}

		pPlugins[$-1].sPath = jvConf[sPktId]["plugin"].str; 

		bool bReUse = false;  		          // Have I already tried to load this one?
		for(size_t u = 0; u < (pPlugins.length - 1); ++u){
			if(pPlugins[u].sPath != pPlugins[$-1].sPath)
				continue;

			pPlugins[$-1].bDidInit = pPlugins[u].bDidInit;
			pPlugins[$-1].pDynObj  = pPlugins[u].pDynObj;
			pPlugins[$-1].confFunc = pPlugins[u].confFunc;
			pPlugins[$-1].dcmpFunc = pPlugins[u].dcmpFunc;
			if(!pPlugins[$-1].bDidInit){
				errorf(format!"Also dropping packet type %s, depends on unloadable plugin %s"(
					sPktId, pPlugins[$-1].sPath
				));
			}
			continue OUTER;
		}
		
		// Need to initialize, not re-using an existing plugin
		pPlugins[$-1].pDynObj = dlopen(pPlugins[$-1].sPath.toStringz(), RTLD_LAZY|RTLD_LOCAL);
		if(!(pPlugins[$-1].pDynObj)){
			errorf(format!"Dropping packet type %s, could not load %s because %s"(
				sPktId, pPlugins[$-1].sPath, dlerror().fromStringz
			));
			continue;
		}
		pPlugins[$-1].confFunc = cast(ConfFunc) dlsym(pPlugins[$-1].pDynObj, "configure");
		char* zError = dlerror();
		if(zError){
			errorf(format!(
				"Dropping packet type %s, could not load function 'configure' from %s because %s"
			)(sPktId, pPlugins[$-1].sPath, zError.fromStringz));
			continue;
		}
		pPlugins[$-1].dcmpFunc = cast(DecompFunc) dlsym(pPlugins[$-1].pDynObj, "decompress");
		zError = dlerror();
		if(zError){
			errorf(format!(
				"Dropping packet type %s, could not load function 'decompress' from %s because %s"
			)(sPktId, pPlugins[$-1].sPath, zError.fromStringz));
			continue;
		}

		// Load any user-data for the plugin...
		PlugProp[] pExtra;
		if("extra" in jvConf[sPktId]){
			foreach(string sKey; jvConf[sPktId]["extra"].object.byKey()){
				JsonValue jvProp = jvConf[sPktId]["extra"][sKey];
				pExtra ~= [ PlugProp(
					sKey.toStringz(), 
					jvProp["type"].str.toStringz(),
					jvProp["value"].str.toStringz()
				) ]; 
			}
		}

		// Add in the interface we support
		pExtra ~= [ PlugProp("iface","string",INTERFACE)];

		// Call configure and see if it works
		byte nOkay = (*(pPlugins[$-1].confFunc))(
			pExtra.ptr, to!uint(pExtra.length), &propWrite, nLevel, &logWrite
		);
		if(nOkay < 1){
			errorf(format!"Dropping packet type %s, configure() from %s failed"(
				sPktId, pPlugins[$-1].sPath
			));
			continue;
		}

		// Initialized !
		pPlugins[$-1].bDidInit = true;
	}

	return pPlugins;
}

/* ************************************************************************ */

struct PlugDecomp(R)
	if(isInputRange!R && isUsableL0Pkt!(ElementType!R) )
{

	alias L0PKT = ElementType!R;

	R         _packets;            // The upstream range
	bool      _empty;
	L0PKT     _dcmpRow;	
	Plugin[]  _plugins;             // The plugins that are loaded
	
	this(R packets, Plugin[] pPlugins){
		_packets = packets;
		_plugins = pPlugins;
		_setFront();
	}

	@property ref L0PKT front() return { return _dcmpRow; }

	@property bool empty(){ return _empty; }

	void popFront(){
		_packets.popFront();
		_setFront();
	}	


private:
	void _setFront(){
		_empty = true;  // Assume we couldn't get anything until proven otherwise
		int nLevel = loglevel();
		
		OUTER: while(true){
			if(_packets.empty) return;

			// See if this is one of the packets that needs decompression
			ushort uPktId = to!ushort(_packets.front.id);
			const(Plugin)* pPlug;
			foreach(ref Plugin plug; _plugins){
				if(plug.uPktId == uPktId){
					pPlug = &plug;
					break;
				}
			}

			if(pPlug == null){
				_dcmpRow = _packets.front;
				_empty = false;
				break OUTER;
			}

			if(!pPlug.bDidInit){  // Needs a plugin, but we couldn't load it try next
				_packets.popFront();
				continue;
			}

			// Try to decompress the packet
			_dcmpRow = _packets.front;
			_dcmpRow.origBytes = to!int(_dcmpRow.pkt.bytes.length); //bytes == valid bytes

			int nNewSz = pPlug.dcmpFunc(
				uPktId, 
				_dcmpRow.pkt.data.ptr,          // Using underlying buffer length which
				_dcmpRow.pkt.data.length,       // is longer then the "bytes" length
				nLevel,
				&logWrite
			);

			if(nNewSz < 0){
				_packets.popFront();
				continue;
			}

			_empty = false;                   // It worked
			break OUTER;
		}
	}

}

/* ************************************************************************ */

/++ Get a plugin decompressor where the packet range was assigned using UFCS +/

PlugDecomp!R plugDecomp(R)(R packets, Plugin[] plugins){
	return PlugDecomp!R(packets, plugins);
}
