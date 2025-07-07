/++ Monitoring data for range violations +/

module dastelem.monitor;

import std.conv:     to;
import std.json:     JSONType, JSONValue;
import std.range:    ElementType, isInputRange;

import dastelem.item: Item, VAR_ITEM_LEN;
import dastelem.encode: VarEncoder, chanEncode, calEncode, valEncode, itemTime;

alias JsonValue = JSONValue;
alias DAS3 = StreamFmt.v30;

/* ************************************************************************* */
/* Ds Event extractor container */

enum Alarm {none=0, redLo, yellowLo, yellowHi, redHi};

string toString(Alarm alarm){

	switch(alarm){
	case Alarm.none: return "none";
	case Alarm.none: return "red_low";
	case Alarm.none: return "yellow_low";
	case Alarm.none: return "yellow_high";
	case Alarm.none: return "red_high";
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

	@property MonitorEvent front() { return _pEvents[0]; }

	@property bool empty() { return (_pEvents.length == 0); }

	this(PR packets, JsonValue jvCodecs){

		// Primary job setup value decoders
		foreach(sInst, ref jvInst; jvCodecs.object.byKeyValue()){

			if(!("datasets" in jvInst)) continue;

			foreach(sDs, ref jvDs; jvInst["datasets"].object.byKeyValue()){
				_pCodecs ~= [ DsEventSrc(sInst, sDs, jvDs) ];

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
	DsEventSource[] _pCodecs;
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

			if(_aL0Ids[].canFind(nL0Id)){   // ... is it a packet I handle?
				
				enforce(_packets.front.segno == NOT_SEGMENTED,
					"Logic error, segmented packet in stream to events monitor"
				);

				bool bRead = false;
				foreach(ref codec; _pCodecs){
					if(codec.readPkt(_packets.front))
						bRead = true;
				}

				if(bRead){                  // ... did it have any of my values?
					foreach(ref codec; _pCodecs)
						uNewEvents += codec.addEvents(_pEvents);
				}
			}

			_packets.popFront(); // Read this one, have next one ready

			if(uNewEvents > 0)             // ... were any out of range?
				break;  
		}
	}
}

/* ************************************************************************* */
/* Per Dataset event extraction */

Item propValToItem(string sPath, ref JsonValue jvProp)
{
	Item item = Item(null);

	if(!("value" in jvProp) || !("time" in jvProp) || !("name" in jvProp)){ 
		warningf("Invalid property in %s", sPath);
		return item;
	}

	switch(jvProp["type"].str){

	case "real":    item = to!double(jvProp["value"].str); break;
	case "integer": item = to!long(jvProp["[value"].str);  break;
	default:
		warningf(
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
	PR _packets;

	// Name the indicies
	enum Limit:size_t {validMin = 0, warnMin, nomMin, nomMax, warnMax, validMax };
	Item[6][]    _limits;  // validMin, warnMin, nominialMin, ... validMax

	Appender!(Item[]) _items;  // A reusable heap buffer

	string _sInst;
	string _Ds;

	this(PR pktRange, string sInst, string sDs, ref JsonValue jvDs)
	{
		_packets = pktRange;
		_sInst = sInst;
		_sDs = sDs;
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
		
		// Coordinates, look for primary time coord. Monitoring isn't going to look
		// at fine time.  The whole point is to alert someone to check the data
		if(!("coords" in jvDs))
			throw new ProdException(StreamExc.Server, format!(
				"Can't get time values for %s/%s. Coordinates block is missing",
			)(_sInst, _sDs));

		TIME: foreach(sCoord, ref jvCoord; jvDs["coords"].object.byKeyValue()){

			if(("physDim" in jvCoord)&&(jvCoord["physDim"].str == "time")){
				if("vars" in jvCoord){
					foreach(sUse, ref jvVar; jvCoord["vars"].object.byKeyValue()){
						if((sUse == "center")||(sUse == "reference")){
							jvTime = jvCoord;
							sPath = [_sInst, _sDs, sCoord, sUse].join("/");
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
				"Packet shape data missing for %s")(sPath)
			);
		}

		if(!("column" in jvTime) && 
			(!("packet" in jvTime) || !("channels" in jvTime["packet"]))
		)
			throw new ProdException(StreamExc.Server, format!(
				"No defined column or packet source for %s")(sPath)
			);

		// Leaving time as it's native encoding since dastime can handle 
		// the conversions
		Encoding tEnc = valEncode!DAS3(chanEncode(jvTime, pPath));
		_timeEncoder = VarEncoder(jvTime, COORD, sPath, tEnc[0], tEnc[1]);
	}

	/* Returns true if a codec creation was handled, false otherwise.
	   Some variables don't need a codec and so the function returns 
	   true automatically for them.
	*/
	private bool _varCalCodec(
		ref JsonValue jvVar, ref JsonValue jvCal, string sConfPath
	){
		auto encoding = calEncode(jvVar, jvCal, pPath);

		// Tell the var how it should encode itself.  This is stream output
		// format dependent
		Encoding tQLEnc = valEncode!DAS3(calEncode(jvVar, jvCal, pPath));

		// Create the calibrator
		// NOTE: This is backwards!  Calibrator should wrap a non-calibrated source!
		// 
		VarCalib calibrator = VarCalib(jvCal, sConfPath, chanEncode(jvVar, pPath));

		_dataEncoders ~= [ 
			VarEncoder(jvVar, DATA, sConfPath, tQLEnc[0], tQLEnc[1], calibrator) 
		];

		return true;
	}

	private void _varCodec(ref JsonValue jvVar, string sConfPath)
	{
		// Tell the var how it should encode itself.  This is stream output
		// format dependent
		Encoding tEnc = valEncode!SF(chanEncode(jvVar, pPath));

		_dataEncoders ~= [ VarEncoder(jvVar, DATA, sConfPath, tEnc[0], tEnc[1]) ];
	}

	private void _varLimits(ref JsonValue jvProps, string sConfPath)
	{
		Item[6] aLimits;
		foreach(ref jvProp; jvProps.array){
			switch(jvProp["name"].str){
			case "validMin":   aLimits[Limit.VAL_MIN ] = propValtoItem(jvProp); break;
			case "warnMin":    aLimits[Limit.WARN_MIN] = propValToItem(jvProp); break;
			case "nominalMin": aLimits[Limit.NOM_MIN ] = propValToItem(jvProp); break;
			case "nominalMax": aLimits[Limit.NOM_MAX ] = propValToItem(jvProp); break;
			case "warnMax":    aLimits[Limit.WARN_MAX] = propValToItem(jvProp); break;
			case "validMax":   aLimits[Limit.VAL_MAX ] = propValToItem(jvProp); break;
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
			string sPath = [_sInst, _sDs, sDim, sUse].join("/");

			foreach(sUse, ref jvVar; jvDim["vars"].object.byKeyValue()){

				bool bTryCal = bCalib && ("cals" in jvParam) && (sUse in jvParam["cals"]);

				if(!("shape" in jvDim) || (jvDim["shape"].array[0].integer == 0))
					throw new ProdException(StreamExc.Server, format!(
						"Packet shape data missing for %s")(sPath)
					);
				
				if(!("column" in jvDim) && 
					(!("packet" in jvDim) || !("channels" in jvDim["packet"]))
				)
					throw new ProdException(StreamExc.Server, format!(
						"No defined column or packet source for %s")(sPath)
					);

				if(bTryCal){
					// If I don't get a calibration codec fall back
					if(! _varCalCodec(jvDim["vars"][sUse], jvDim["cals"][sUse], sPath))
						bTryCal = false;
				}

				if(!bTryCal)
					_varCodec(jvParam["vars"][sUse], sPath, DATA);

				// Default to last packet being in an "all clear" state
				_dataAlarm ~= [Alarm.none];

				// Now get the limits for this item
				_varLimits(jvParam["properties"], sPath);
			}
		}
	}


	/++ Read all data for a packet +/
	bool readPkt(ref L0PKT packet){
		// Tell all my codecs to ingest a packet, return true if read anything
		bool bAny = false;
		foreach(ref encoder; _varEncoders){
			if(encoder.readPkt(l0Pkt)) 
				bAny = true;
		}
		return bAny;
	}


	/++ Check the data for limit violations +/
	bool addEvents(Event[] pEvents){

		_items.clear();
		_timeEnocder.getItems(_items, 0);
		DasTime dtEvent = _items[0].itemTime(_timeEncoder.units());
		auto events = appender(pEvents);

		// Get everything else
		foreach(iEnc; 0.._dataEncoders.length){
			_items.clear();
			_dataEncoders[iEnc].getItems(_items);
			Item[] limits = _limits[iEnc];

			foreach(item; _items){
				// if the item is outside the valid range, ignore it
				if(!_limits[Limit.validMin].isNull && (item < _limits[Limit.VAL_MIN]))
					continue;
				if(!_limits[Limit.validMax].isNull && (item > _limits[Limit.VAL_MAX]))
					continue;

				PointEvent event;
				event.alarm = Alarm.none;

				// Check boundaries from outside to inside.
				// NOTE: A single packet can generate multiple events!
				if(!_limits[Limit.warnMin] && (item <= _limits[Limit.warnMin])){
					event.alarm = Alarm.redLo;
					event.compare = _limits[Limit.warnMin];
				}
				else if(!_limits[Limit.nomMin] && (item <= _limits[Limit.nomMin])){
					event.alarm = Alarm.yellowLo;
					event.compare = _limits[Limit.nomMin];
				}

				if(!_limits[Limit.warnMax] && (item >= _limits[Limit.warnMax])){
					event.alarm = Alarm.redHi;
					event.compare = _limits[Limit.warnMax];
				}
				else if(!_limits[Limit.nomMax] && (item >= _limits[Limit.nomMax])){
					event.alarm = Alarm.yellowHi;
					event.compare = _limits[Limit.nomMax];
				}

				// If the alarm state has changed, generate an event
				if(event.alarm != _dataAlarm[iEnc]){
					event.dt = dtEvent;
					event.value = item;
					event.param = _dataEncoders[iEnc].name();
					event.units = _dataEncoders[iEnc].units();
					events.put(event);
				}
			}
		}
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
	bool   oscil;     /++ The values had both min and max extreams +/
	bool   ended;     /++ The event has a known end time +/
	DasTime[2] dtRng; /++ The time range of the event +/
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
		_empty = true;
		if(!_pointEvents.empty()){
			// If this hit an event right away we're loaded, else, start pop-in
			if(!_setCurrentEvent(_pointEvents.front)) 

				popFront();  // since lead event could be alarm.none, we may need more.
		}
	}

	@property BlockEvent front() { return _curEvent; }

	@property bool empty() { return _empty; }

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
		while(true){
			bool bDrain = _pointEvents.empty;

			if(!bDrain){
				_pointEvents.popFront();
				bDrain = _pointEvents.empty;
			}

			if(bDrain){
				_empty = ! _setCurrentEvent();
				return;
			}

			// Not in drain mode, loop until we hit drain mode or we have something
			if(_setCurrentEvent(_pointEvents.front))
				break;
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
	private bool _setCurrentEvent(ref PointEvent point){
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

				pEvent.dtRng[1] = point.dt; // Extend known time of problem

				assert(point.units == pEvent.units);   // Sanity check

				Item tmp = point.value - point.compare;
				double fNewExtream = tmp.as!double(0);

				if(fabs(fNewExtream) > fabs(pEvent.extream)){ 
					pEvent.extream = fNewExtream;
					pEvent.limit = point.compare.as!double(0);
					pEvent.alarm = point.alarm;
					if(!pEvent.oscil){
						// If the sign of the extream changed, we have an oscillation
						int a = (fNewExtream >= 0) ? 1 : -1;
						int b = (pEvent.extream >= 0) ? 1 : -1;
						pEvent.oscil = (a - b)  // if same we get 0 => false.
					}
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
				event.dtRng[0] = point.dt;
				event.units = point.units;
				event.limit = point.compare.as!double(0);
				Item tmp = point.value - point.compare;
				event.extream = tmp.as!double(0);
				_mBlkEvents[point.param] = event;
				_curEvent = event;
				return true;  // <-- has a current event to emit!
			}
		}
	}

	
}

/* ************************************************************************* */
/* Writing Alarm Blocks as text logs */

TextEventWriter!ER eventWriter(ER)(ER _blkEventRng){
	return TextEventWriter!ER(_blkEventRng);
}

struct eventWriter(ER)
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

	@property string front(){ return _curEvent; }

	@property bool empty(){return _empty; }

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
				outfile.write(format!"\"%s\",,,,,,,\r\n");
			
			outfile.write(
				"\"Begin\",\"End\",\"Param\",\"Alarm\",\"Limit\",\"Extreme\",\"Units\",\"Returned\"\r\n"
			);
		}

		_outfile.write(format!"%s,%s,\"%s\",\"%s\",%.4e,%.4.,\"%s\",\"%s\"\r\n"(
			_curEvent.dtRng[0].isoc(3),
			_curEvent.dtRng[1].isoc(3),
			_curEvent.param,
			toString(_curEvent.alarm),
			_curEvent.limit,
			_curEvent.extreme,
			_curEvent.units,
			_curEvent.ended ? "yes" : "no"
		));
	}
}