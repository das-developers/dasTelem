// Copyright (C) 2025-2026 Chris Piker <chris-piker@uiowa.edu>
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

/++ Monitoring data for range violations +/

module dastelem.monitor;

import std.algorithm: canFind;
import std.array:     RefAppender, Appender, appender;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.json:      JSONType, JSONValue;
import std.math:      fabs;
import std.range:     ElementType, isInputRange;
import std.stdio:     File;
import std.string:    indexOf, join, endsWith;

import das3.log:      debugf, warnf, infof, errorf, loglevel, DASLOG_DEBUG;
import das3.producer: ProdException, StreamExc, StreamFmt;
import das3.time:     DasTime;
import das3.units:    Units;

import dastelem.calib:  VarCalib;
import dastelem.packet: isUsableL0Pkt, NOT_SEGMENTED;
import dastelem.item:   Item, VAR_ITEM_LEN;
import dastelem.encode: Encoding, VarEncoder, chanEncode, calEncode, valEncode, itemTime;

alias JsonValue = JSONValue;
alias DAS3 = StreamFmt.v30;

/* ************************************************************************* */
/* Ds Event extractor container */

enum Alarm {none=0, redLo, yellowLo, yellowHi, redHi};

private bool _isRed(Alarm alarm){
	return (alarm == Alarm.redHi) || (alarm == Alarm.redLo);
}

private bool _isYellow(Alarm alarm){
	return (alarm == Alarm.yellowHi) || (alarm == Alarm.yellowLo);
}

private bool _isHi(Alarm alarm){
	return (alarm == Alarm.yellowHi) || (alarm == Alarm.redHi);
}

private bool _isLo(Alarm alarm){
	return (alarm == Alarm.yellowLo) || (alarm == Alarm.redLo);
}

string toString(Alarm alarm){

	final switch(alarm){
	case Alarm.none:     return "none";
	case Alarm.redLo:    return "red_low";
	case Alarm.yellowLo: return "yellow_low";
	case Alarm.yellowHi: return "yellow_high";
	case Alarm.redHi:    return "red_high";
	}
}

/* Note, returning to normal IS an event! */
public struct PointEvent{
	string param;       /++ The full instrument/dataset/param that triggered +/
	Alarm alarm;        /++ The triggered alarm +/
	DasTime dt;         /++ The time of the event +/
	Item compare;       /++ The comparison value +/
	Item value;         /++ Event value +/
	Units units;        /++ Value units +/
}

/++ An input stream that coverts raw packets to alarm events +/
public LimitMonitor!(PR) limitMonitor(PR)(PR packets, JsonValue jvInstConf){
	return LimitMonitor!(PR)(packets, jvInstConf);	
}

public struct LimitMonitor(PR)
	if(isInputRange!PR && isUsableL0Pkt!(ElementType!PR) )
{
	alias L0PKT = ElementType!PR;

	@property PointEvent front() { 
		return _pEvents[0]; 
	}

	@property bool empty() { 
		return (_pEvents.length == 0); 
	}

	this(PR packets, JsonValue jvCodecs){

		_packets = packets;

		// Primary job setup value decoders
		foreach(inst; jvCodecs.object.byKeyValue()){
			string sInst = inst.key;
			ptrdiff_t i = sInst.indexOf('_');
			enforce((i>0) && (i<(sInst.length - 1)), format!(
				"Missing instrument model from '%s' in the form: INST_MODEL")(sInst)
			);
			string sModel = sInst[i+1..$];
			sInst = sInst[0..i];
			JsonValue jvInst = inst.value;
			if(!("datasets" in jvInst)) continue;

			foreach(ds; jvInst["datasets"].object.byKeyValue()){
				string sDs = ds.key;
				JsonValue jvDs = ds.value;

				_pCodecs ~= [ DsEventSrc!L0PKT(sInst, sModel, sDs, jvDs) ];

				// Save off list of packet ID's I care about
				foreach(id; _pCodecs[$-1].idLevel0()){
					if(!(_pL0Ids[].canFind(id)))
						_pL0Ids ~= [id];
				}
			}
		}

		_loadQueue();  // Read until events not empty or packets run out
	}

	/++ Reads packets until out-of-range events are found.
	 + Not getting any events is the normal situation.  If everything
	 + is working properly, the event queue never get's anything!
	 +/
	void popFront(){

		_pEvents = _pEvents[1..$]; // drop the first item

		// If no events, try to get some
		if(_pEvents.length == 0)
			_loadQueue();
	}

private:
	PR _packets;
	DsEventSrc!(L0PKT)[] _pCodecs;
	PointEvent[] _pEvents;
	int[]   _pL0Ids;  // would like to make this a stack item

	void _loadQueue()
	{
		enforce(_pEvents.length == 0, "Logic error events queue not empty");

		while(true){
			if(_packets.empty)              // Are there any more packets?
				return;

			size_t uNewEvents = 0;
			int nL0Id = _packets.front.id;  

			if(_pL0Ids[].canFind(nL0Id)){   // ... is it a packet I handle?
				
				enforce(_packets.front.segno == NOT_SEGMENTED,
					"Logic error, segmented packet in stream to events monitor"
				);

				bool bRead = false;
				foreach(ref codec; _pCodecs){
					// Calling readPkt clears out any data hanging around
					if(codec.readPkt(_packets.front))
						bRead = true;
				}

				if(bRead){                  // ... did it have any of my values?
					auto app = appender(&_pEvents);
					foreach(ref codec; _pCodecs){
						uNewEvents += codec.addEvents(app);
					}
				}
			}

			_packets.popFront(); // Read this one, have next one ready

			if(uNewEvents > 0){             // ... were any out of range?
				//infof("%d out of range points!", uNewEvents);
				break;  
			}
		}
	}
}

/* ************************************************************************* */
/* Per Dataset event extraction */

Item propValToItem(string sPath, ref JsonValue jvProp)
{
	Item item = Item(null);

	if(!("value" in jvProp) ||  !("name" in jvProp)){ 
		warnf("Invalid property in %s", sPath);
		return item;
	}

	string sType = "string";
	if("type" in jvProp)
		sType = jvProp["type"].str;

	switch(sType){

	case "real":    item = to!double(jvProp["value"].str); break;
	case "integer": item = to!long(jvProp["value"].str);  break;
	default:
		warnf(
			"Don't know how to compare against non-numeric limits in %s property %s",
			sPath, jvProp["name"].str
		);
		break;
	}
	return item;
}

/++ An input range that produces alarm state events. 
 +
 + Each out-of range generates an event.  Data that was out of range
 + but returns to in-range generates an event as well.
 +/
private struct DsEventSrc(L0PKT) 
	if(isUsableL0Pkt!L0PKT)
{
	VarEncoder   _timeEncoder;
	VarEncoder[] _dataEncoders;
	Alarm[] _dataAlarm;

	enum COORD = true;
	enum DATA  = false;
	enum MAX_IDS = 16;
	enum sMAX_IDS = "16";

	// Name the indicies
	string[] _sLimits = ["validMin","warnMin","nomMin","nomMax","warnMax","validMax" ];
	enum Limit:size_t {validMin = 0, warnMin, nomMin, nomMax, warnMax, validMax };
	Item[6][]    _limits;  // validMin, warnMin, nominialMin, ... validMax

	Appender!(Item[]) _items;  // A reusable heap buffer

	string _sInst;
	string _sModel;
	string _sDs;
	int[MAX_IDS] _aPktIds;       // My packets, don't care about others
	size_t _nIds;

	bool _hasData;  // <-- support for the readPkt() addEvents() chain

	this(string sInst, string sModel, string sDs, ref JsonValue jvDs)
	{
		_sInst = sInst;
		_sModel = sModel;
		_sDs = sDs;
		_nIds = 0;
		_hasData = false;
		_setTimeEncoder(jvDs);  // Time is special and always 1st
		_setDataEncoders(jvDs);  // Data params are different
	}

	// Return list of all Level0 IDs I can read something from
	public int[] idLevel0()
	{
		// Ask my var codects which L0 packet IDs they care about. Only looks at
		// the data encoders since time is assumed to be in the associated packet.
		int[] pIds;
		foreach(ref encoder; _dataEncoders){
			foreach(int nL0Id; encoder.idLevel0())
				if(!pIds.canFind(nL0Id)) pIds ~= [nL0Id];
		}

		return pIds;
	}

	void _setTimeEncoder(ref JsonValue jvDs){

		JsonValue jvTime;
		string[] pPath;
		
		// Coordinates, look for primary time coord. Monitoring isn't going to look
		// at fine time.  The whole point is to alert someone to check the data
		if(!("coords" in jvDs))
			throw new ProdException(StreamExc.Server, format!(
				"Can't get time values for %s/%s. Coordinates block is missing",
			)(_sInst, _sDs));

		TIME: foreach(coord; jvDs["coords"].object.byKeyValue()){

			string sCoord = coord.key;
			JsonValue jvCoord = coord.value;

			if(("physDim" in jvCoord)&&(jvCoord["physDim"].str == "time")){
				if("vars" in jvCoord){
					foreach(var; jvCoord["vars"].object.byKeyValue()){

						string sUse = var.key;
						JsonValue jvVar = var.value;

						if((sUse == "center")||(sUse == "reference")){
							jvTime = jvVar;
							pPath = [_sInst, _sModel, _sDs, sCoord, sUse];
							break TIME;  // If only
						}
					}
				}
			}
		}

		if(jvTime.isNull)
			throw new ProdException(StreamExc.Server, format!(
				"Couldn't find reference or center for time values in %s/%s"
			)(_sInst, _sDs));
			
		if(!("shape" in jvTime) || (jvTime["shape"].array[0].integer == 0)){
			throw new ProdException(StreamExc.Server, format!(
				"Packet shape data missing for %s")(pPath.join("/"))
			);
		}

		if(!("column" in jvTime) && 
			(!("packet" in jvTime) || !("channels" in jvTime["packet"]))
		)
			throw new ProdException(StreamExc.Server, format!(
				"No defined column or packet source for %s")(pPath.join("/"))
			);

		// Leaving time as it's native encoding since dastime can handle 
		// the conversions
		Encoding tEnc = valEncode!DAS3(chanEncode(jvTime, pPath));
		string sPath = pPath.join("/");
		_timeEncoder = VarEncoder(jvTime, COORD, sPath, tEnc[0], tEnc[1]);
	}

	/* Returns true if a codec creation was handled, false otherwise.
	   Some variables don't need a codec and so the function returns 
	   true automatically for them.
	*/
	private bool _varCalCodec(
		ref JsonValue jvVar, ref JsonValue jvCal, string[] pPath
	){
		auto encoding = calEncode(jvVar, jvCal, pPath);

		// Tell the var how it should encode itself.  This is stream output
		// format dependent
		Encoding tQLEnc = valEncode!DAS3(calEncode(jvVar, jvCal, pPath));

		string sConfPath = pPath.join("/");

		// Create the calibrator
		// NOTE: This is backwards!  Calibrator should wrap a non-calibrated source!
		// 
		VarCalib calibrator = VarCalib(jvCal, sConfPath, chanEncode(jvVar, pPath));

		_dataEncoders ~= [ 
			VarEncoder(jvVar, DATA, sConfPath, tQLEnc[0], tQLEnc[1], calibrator) 
		];

		foreach(id; _dataEncoders[$-1].idLevel0()){
			if((_nIds == 0) || (!(_aPktIds[0.._nIds].canFind(id)))){
				enforce(_nIds < MAX_IDS, "At most "~sMAX_IDS~" packet IDs supported per dataset");
				_aPktIds[_nIds] = id;
				++_nIds;
			}
		}

		return true;
	}

	private void _varCodec(ref JsonValue jvVar, string[] pPath)
	{
		// Tell the var how it should encode itself.  This is stream output
		// format dependent
		Encoding tEnc = valEncode!DAS3(chanEncode(jvVar, pPath));

		string sConfPath = pPath.join("/");
		_dataEncoders ~= [ VarEncoder(jvVar, DATA, sConfPath, tEnc[0], tEnc[1]) ];
	}

	private void _varLimits(ref JsonValue jvProps, string[] pPath)
	{
		Item[6] aLimits;
		string s = pPath.join("/");
		foreach(ref jv; jvProps.array){
			switch(jv["name"].str){
			case "validMin":   aLimits[Limit.validMin ] = propValToItem(s, jv); break;
			case "warnMin":    aLimits[Limit.warnMin]   = propValToItem(s, jv); break;
			case "nominalMin": aLimits[Limit.nomMin ]   = propValToItem(s, jv); break;
			case "nominalMax": aLimits[Limit.nomMax ]   = propValToItem(s, jv); break;
			case "warnMax":    aLimits[Limit.warnMax]   = propValToItem(s, jv); break;
			case "validMax":   aLimits[Limit.validMax ] = propValToItem(s, jv); break;
			default: break;
			}
		}
		_limits ~= [ aLimits ];
	}


	private void _setDataEncoders(ref JsonValue jvDs)
	{
		if(!("data" in jvDs))
			throw new ProdException(StreamExc.Server, format!(
				"Can't get data values for %s/%s. 'data' block is missing",
			)(_sInst, _sDs));

		foreach(jv; jvDs["order"].array){
			string sDim = jv.str;
			JsonValue jvDim = jvDs["data"][sDim];

			foreach(var; jvDim["vars"].object.byKeyValue()){

				string sUse = var.key;
				JsonValue jvVar = var.value;
				string[] pPath = [_sInst, _sModel, _sDs, sDim, sUse];

				bool bTryCal = ("cals" in jvDim) && (sUse in jvDim["cals"]);

				if(!("shape" in jvVar) || (jvVar["shape"].array[0].integer == 0))
					throw new ProdException(StreamExc.Server, format!(
						"Packet shape data missing for %s")(pPath.join("/"))
					);
				
				if(!("column" in jvVar) && 
					(!("packet" in jvVar) || !("channels" in jvVar["packet"]))
				)
					throw new ProdException(StreamExc.Server, format!(
						"No defined column or packet source for %s")(pPath.join("/"))
					);

				if(bTryCal){
					// If I don't get a calibration codec fall back
					if(! _varCalCodec(jvDim["vars"][sUse], jvDim["cals"][sUse], pPath))
						bTryCal = false;
				}

				if(!bTryCal)
					_varCodec(jvDim["vars"][sUse], pPath);

				// Default to last packet being in an "all clear" state
				_dataAlarm ~= [Alarm.none];

				// Now get the limits for this item
				_varLimits(jvDim["properties"], pPath);
			}
		}
	}

	/++ Read any data you can from this packet 
	 +
	 + Returns:
	 +   true if this packet provides data this Dataset reader cares about,
	 +   false otherwise
	 +/
	bool readPkt(ref L0PKT packet){

		int nPktId = to!int(packet.id);

		// If this is not a packet I care about, don't try to read it 
		// and clear out existing good data!
		if(!_aPktIds[0.._nIds].canFind(nPktId))
			return false;

		// Tell my time codec to ingest data, return false if it can't
		if(!_timeEncoder.readPkt(packet)){
			errorf(format!"Couldn't get time values for the '%s' variable from an x%03x packet"(
				_timeEncoder.name, packet.id
			));
			return false;
		}

		// Tell all my codecs to ingest a packet, return true if read anything
		_hasData = false;
		foreach(ref encoder; _dataEncoders){
			if(encoder.readPkt(packet)) 
				_hasData = true;
		}

		debugf("New data for %s/%s", _sInst, _sDs);

		return _hasData;
	}


	/++ Check the data for limit violations +/
	size_t addEvents(RefAppender!(PointEvent[]) events)
	{
		size_t uAdded = 0;

		if(!_hasData)
			return 0;

		_items.clear();
		if(_timeEncoder.getItems(_items, 1) == 0){
			debugf(format!"No time data in %s"(_timeEncoder.name));
			return 0;
		}

		Item[] pItems = _items[];
		DasTime dtEvent = pItems[0].itemTime(_timeEncoder.units());
		
		// Get everything else
		foreach(iEnc; 0.._dataEncoders.length){

			if(_dataEncoders[iEnc].readyItems() == 0)
				continue;

			_items.clear();
			_dataEncoders[iEnc].getItems(_items);
			pItems = _items[];
			Item[] pLimits = _limits[iEnc];

			if(pItems.length > 0){
				debugf("%d items parsed for %s", pItems.length, _dataEncoders[iEnc].name);
			
			
				if(loglevel() <= DASLOG_DEBUG){
					foreach(i; 0 .. 6){
						if(!pLimits[i].isNull())
							debugf("   => %s: %s", _sLimits[i], pLimits[i]);
					}
					debugf("   => %s", dtEvent);
				}

				if(_dataEncoders[iEnc].name == "CDPU/LVPS/efi_p120dv_i/center"){
					debugf("Howdy");
				}
			}

			foreach(item; pItems){

				debugf("   => %s", item.toString());	

				// if the item is outside the valid range, ignore it
				if(!pLimits[Limit.validMin].isNull && (item < pLimits[Limit.validMin]))
					continue;
				if(!pLimits[Limit.validMax].isNull && (item > pLimits[Limit.validMax]))
					continue;

				PointEvent event;
				event.alarm = Alarm.none;

				// Check boundaries from outside to inside.
				// NOTE: A single packet can generate multiple events!
				if(!pLimits[Limit.warnMin].isNull && (item <= pLimits[Limit.warnMin])){
					event.alarm = Alarm.redLo;
					event.compare = pLimits[Limit.warnMin];
				}
				else if(!pLimits[Limit.nomMin].isNull && (item <= pLimits[Limit.nomMin])){
					event.alarm = Alarm.yellowLo;
					event.compare = pLimits[Limit.nomMin];
				}

				if(!pLimits[Limit.warnMax].isNull && (item >= pLimits[Limit.warnMax])){
					event.alarm = Alarm.redHi;
					event.compare = pLimits[Limit.warnMax];
				}
				else if(!pLimits[Limit.nomMax].isNull && (item >= pLimits[Limit.nomMax])){
					event.alarm = Alarm.yellowHi;
					event.compare = pLimits[Limit.nomMax];
				}

				// If the alarm state is not none, or has has changed to none, 
				// generate an event
				if(event.alarm != Alarm.none || event.alarm != _dataAlarm[iEnc]){
					event.dt = dtEvent;
					event.value = item;
					event.param = _dataEncoders[iEnc].name();
					event.units = _dataEncoders[iEnc].units();
					events.put(event);
					_dataAlarm[iEnc] = event.alarm;
					++uAdded;
				}
			}
		}
		
		return uAdded;
	}
}

/* ************************************************************************* */
/* Event Accumlation into Alarm Blocks */

EventAccum!PR eventAccum(PR)(PR rng){
	return EventAccum!PR(rng);
}

struct BlockEvent {
	string param;   /++ Full parameter name +/
	Alarm  alarm;     /++ The highest problem +/
	bool   oscil;     /++ The values had both min and max extremes +/
	bool   ended;     /++ The event has a known end time +/
	DasTime[2] dtRng; /++ The time range of the event +/
	ulong  numOut;    /++ Number of points out of range in the event +/
	double extreme;   /++ The furthest departure from a range +/
	double limit;     /++ The limit that was most egregiously surpassed +/
	Units  units;     /++ The value units +/
}

/++ Extended event input range
 + 
 + A single out of range value starts an extended event as long as values
 + are out of range the event continues.  Once data return to normal the, 
 + extended event ends. If the upstream range is empty, all open entended
 + events are closed.
 +/
struct EventAccum(ER) 
	if(isInputRange!ER && is (ElementType!ER : PointEvent) )	
{
public:
	this(ER eventRng){
		_pointEvents = eventRng;
		_empty = true;  // <-- in case _setCurrentEvent is never called

		if(!_pointEvents.empty()){
			// If this hit an event right away we're loaded, else, start pop-in
			if(_setCurrentEvent(_pointEvents.front)) 
				_empty = false;
			else
				popFront();  // since lead event could be alarm.none, we may need more.
		}
	}

	@property BlockEvent front() { 
		return _curEvent; 
	}

	@property bool empty() { 
		return _empty; 
	}

	void popFront(){
		/* Event rounting:

	  	New PointEvent Exists ->
	   1. If new point event is none, see if it closes any open block events

	      -> If it doesn't ignore it (next event)
		   -> If it does, close the event and set it current 
		        Then remove the closed event from the event list (done)

      2. If a new point event is non-none see if it contributes to an
		   existing block event.
		
		   -> If it doesn't, start a new event and set it current (done)
		   -> if it does update the corresponding block event (next event)

		PointEvent source drained ->

			Start closing events each time popFront is called.
			If no more events to close, set empty

		*/
		_empty = true;

		while(true){
			bool bDrain = _pointEvents.empty;

			if(!bDrain){
				_pointEvents.popFront();
				bDrain = _pointEvents.empty;
			}

			if(bDrain){
				if(_setCurrentEvent())
					_empty = false; // if can't drain, I'm done
				return;
			}

			// Not in drain mode, loop until we hit drain mode or we have something
			if(_setCurrentEvent(_pointEvents.front)){
				_empty = false;
				break;
			}
		}
	}

private:
	bool _empty;
	BlockEvent _curEvent;
	BlockEvent[string] _mBlkEvents;
	ER _pointEvents;

	/* Drain Mode:
	   This version of the function closes out the oldest open block event 
	   and sets it current.  If no open block events exist, it return false. 
	
		If this returns false, you're empty.
	*/
	private bool _setCurrentEvent(){

		bool bSetOne = false;
		
		foreach(string sParam, ref BlockEvent event; _mBlkEvents){

			// Close off an event, extend time since we don't know how long the
			// problem persisted since a valid point never came in.
			if(event.dtRng[1].year < 2000 )
				event.dtRng[1] = event.dtRng[0] + 8.0;
			else
				event.dtRng[1] += 8.0;
			event.ended = false;  // <-- didn't actually see an in-range value!
			
			_curEvent = event;
			_mBlkEvents.remove(sParam);
			bSetOne = true;
			break;
		}
		return bSetOne;
	}

	/* Fill Mode:
		This version of the function updates block events from input point events
	   and returns true if enough events were provided to set one current. 
	
		Basically if this returns false, keep feeding events if you have more
	*/
	private bool _setCurrentEvent(PointEvent point){

		/+ 
		New PointEvent Exists ->
	   1. If new point event is none, see if it closes any open block events

	      -> If it doesn't ignore it (next event)
		   -> If it does, close the event and set it current 
		        Then remove the closed event from the event list (done)

      2. If a new point event is non-none see if it contributes to an
		   existing block event.
		
		   -> If it doesn't, start a new event and set it current (done)
		   -> if it does update the corresponding block event (next event)
		+/
		if(point.alarm == Alarm.none){
			if(point.param in _mBlkEvents){
				debugf("Closed out of range region for: %s", point.param);
				_curEvent = _mBlkEvents[point.param];
				_mBlkEvents.remove(point.param);
				_curEvent.dtRng[1] = point.dt;
				_curEvent.ended = true;
				return true;  // <-- has a current event to emit
			}
			return false;    // <-- none alarm closed nothing
		}
		else{
			if(point.param in _mBlkEvents){
				// Can be used to update an event
				BlockEvent* pEvent = &(_mBlkEvents[point.param]);

				pEvent.numOut += 1;
				pEvent.dtRng[1] = point.dt; // Extend known time of problem

				assert(point.units == pEvent.units);   // Sanity check

				double fNewExtreme = point.value.as!double(0);

				// Handle out of range low or high
				if( (_isHi(pEvent.alarm) && (fNewExtreme > pEvent.extreme)) ||
					 (_isLo(pEvent.alarm) && (fNewExtreme < pEvent.extreme))
				){ 
					pEvent.extreme = fNewExtreme;
					pEvent.limit = point.compare.as!double(0);
					
					// See if I had a change from a high alarm to a low alarm
					if(!pEvent.oscil){
						if(_isHi(pEvent.alarm) != _isHi(point.alarm))
							pEvent.oscil = true;
					}

					// Never swap out a red for a yellow, even if we oscillate
					if(_isYellow(pEvent.alarm))
						pEvent.alarm = point.alarm;
				}

				return false;  // <-- event not closed, need more points
			}
			else{
				// Start a new event and make it current
				BlockEvent event;
				event.param = point.param;
				event.alarm = point.alarm;
				event.oscil = false;
				event.ended = false;
				event.numOut = 1;
				event.dtRng[0] = point.dt;
				event.units = point.units;
				event.limit = point.compare.as!double(0);
				event.extreme = point.value.as!double(0);
				_mBlkEvents[point.param] = event;
				_curEvent = event;
				return true;  // <-- has a current event to emit!
			}
		}
	}

	
}

/* ************************************************************************* */
/* Writing Alarm Blocks as text logs */

EventWriter!ER eventWriter(ER)(
	ER _blkEventRng, File outfile, string sAsmDesc = ""
){
	return EventWriter!ER(_blkEventRng, outfile, sAsmDesc);
}

struct EventWriter(ER)
	if(isInputRange!ER && is (ElementType!ER : BlockEvent) )
{

	this(ER events, File outfile, string sAsmInfo = ""){
		_events  = events;
		_outfile = outfile;
		_empty = _events.empty;
		_asmInfo = sAsmInfo;
		if(!_empty){
			_curEvent = _events.front;
			_writeCurrent(true);
		}
	}

	@property BlockEvent front(){ 
		return _curEvent; 
	}

	@property bool empty(){
		return _empty; 
	}

	void popFront(){
		_events.popFront();
		_empty = _events.empty;

		if(!_empty){
			_curEvent = _events.front;
			_writeCurrent();
		}
	}

private:
	ER _events;
	ElementType!ER _curEvent;
	bool _empty;
	File _outfile;
	string _asmInfo;

	void _writeCurrent(bool bAddHdr = false){

		if(bAddHdr){
			if(_asmInfo.length > 0)
				_outfile.write(format!"\"%s\",,,,,,,\r\n"(_asmInfo));
			
			_outfile.write(
				"\"Begin\",\"End\",\"Param\",\"Alarm\",\"Limit\",\"Extreme\","~
				"\"Units\",\"PtsOutOfRng\",\"Oscillated\",\"Returned\"\r\n"
			);
		}

		string sEnd = _curEvent.dtRng[1].year > 0 ? _curEvent.dtRng[1].isoc(3) : "";

		string sEnded = "";
		if(sEnd.length > 0)
			sEnded = _curEvent.ended ? "yes" : "no";

		string sParam = _curEvent.param;
		if(sParam.endsWith("/center"))
			sParam = sParam[0 .. $ - 7];

		_outfile.write(format!"%s,%s,\"%s\",\"%s\",%.4e,%.4e,\"%s\",%d,\"%s\",\"%s\"\r\n"(
			_curEvent.dtRng[0].isoc(3),
			sEnd,
			sParam,
			toString(_curEvent.alarm),
			_curEvent.limit,
			_curEvent.extreme,
			_curEvent.units,
			_curEvent.numOut,
			_curEvent.oscil ? "yes" : "no",
			sEnded
		));
	}
}
