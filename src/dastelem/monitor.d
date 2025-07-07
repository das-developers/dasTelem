/++ Monitoring data for range violations +/

module dastelem.monitor;

import std.json:      JSONType, JSONValue;

import dastelem.item: Item, VAR_ITEM_LEN;
import dastelem.encode: VarEncoder, chanEncode, calEncode, valEncode, itemTime;

alias JsonValue = JSONValue;
alias DAS3 = StreamFmt.v30;

/* ************************************************************************* */
/* Ds Event extractor container */

enum Alarm {none=0, redLo, yellowLo, yellowHi, redHi};

public struct Event{
	Alarm alarm;        /++ The triggered alarm +/
	DasTime dt;         /++ The time of the event +/
	string name;        /++ The full instrument/dataset/param that triggered +/
	Item compare;       /++ The comparison value +/
	Item value;         /++ Event value +/
}

/++ An input stream that coverts raw packets to alarm events +/
public Monitor!(PR) monitor(PR)(PR packets, JsonValue jvInstConf){
	return Monitor!(PR)(packets, jvInstConf);	
}

public struct Monitor(PR)
	if(isInputRange!R && isUsableL0Pkt!(ElementType!R) )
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

		// Read until events not empty or packets run out
		_loadQueue();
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
	Event[] _pEvents;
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

private struct DsEventSrc(L0PKT) 
	if(isUsableL0Pkt!L0PKT)
{
	VarEncoder   _timeEncoder;
	VarEncoder[] _dataEncoders;

	// Name the indicies
	enum Limit:size_t {validMin = 0, warnMin, nomMin, nomMax, warnMax, validMax };
	Item[6][]    _limits;  // validMin, warnMin, nominialMin, ... validMax

	Appender!(Item[]) _items;  // A reusable heap buffer

	string _sInst;
	string _Ds;

	this(string sInst, string sDs, ref JsonValue jvDs)
	{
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
		foreach(ref encoder; _varEncoders){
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

		_varEncoders ~= [ 
			VarEncoder(jvVar, DATA, sConfPath, tQLEnc[0], tQLEnc[1], calibrator) 
		];

		return true;
	}

	private void _varCodec(ref JsonValue jvVar, string sConfPath)
	{
		// Tell the var how it should encode itself.  This is stream output
		// format dependent
		Encoding tEnc = valEncode!SF(chanEncode(jvVar, pPath));

		_varEncoders ~= [ VarEncoder(jvVar, DATA, sConfPath, tEnc[0], tEnc[1]) ];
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

				Event event;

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

				// If the event alarm state isn't none, then this is a keeper
				if(event.alarm != Alarm.none){
					event.dt = dtEvent;
					event.value = item;
					event.name  = _dataEncoders[iEnc].name();
					events.put(event);
				}
			}
		}
	}
}
