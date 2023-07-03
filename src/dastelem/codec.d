/++ L0 to L1 & Quicklook Stream transformers +/
module dastelem.codec;

import std.algorithm: canFind;
import std.array:     Appender;
import std.conv:      to;
import std.format:    format;
import std.range:     ElementType, isInputRange;
import std.stdio:     stderr;
import std.string:    toUpper;

import das2.log:      debugf, warnf, errorf;
import das2.producer: StreamFmt;

import dastelem.decode;
import dastelem.encode;

/++ Returns a Level 0 to Level 1 packet transcoder configured using database tables 
 +
 + The following tables are required: dataset_t, param_t, var_t, chan_t for 
 + Level 1 output.  cal_t is required for quicklook output.
 +
 + Params:
 +    rPkts - An input range suppling L0 packets.
 +    pConn - A postgresql connection object.
 +    sInst - The instrument for which data are desired.
 +    iModel - The model number of the instrument for which data are desired.
 +    pApid - If non-empty, drop any input packets that don't match this list of IDs.
 +    pSets - If non-empty, only stream data for the given datasets.
 +    pParams - If non-empty, only output parameters in this set.
 +    bQL - If true, apply quicklook calibrations to the data on output.
 +/
DasCodec!(SF, R) dasCodec(StreamFmt SF, R)(
	R rPkts, ref Connection pConn, string sInst, ubyte iModel, 
	const(ushort[]) pApid, string[] pSets, string[] pParams, bool bQL, 
){

	// Create the decoders for the given datasets

	return null;
}

/* ************************************************************************* */
/++ Expectations on input L0Pkt elements +/

enum isUsableL0Pkt(T) = hasMember!(T, "id")&&hasMember!(T,"bytes")&&
  hasMember!(T, "header")&&hasMember!(T, "data")&&hasMember!(T, "sclk")&&
  hasMember!(T, "modelName")&&hasMember!(T, "segmented")&&
  hasMember!(T, "segFirst")&&hasMember!(T, "segCont")&&hasMember!(T, "Last")&&
  hasMember!(T, "expectCkSum")&&hasMember!(T, "checkSum")&&hasMember!(T, "hasTt2k")&&
  hasMember!(T, "ttscet")&&hasMember!(T, "utc");

/* ************************************************************************* */

struct DasCodec(StreamFmt SF, PR)
   if(isInputRange!R && isUsableL0Pkt!(ElementType!R))
{  
   alias L0Pkt = ElementType!(R);

private:
   PR       _packets;   // Input range
   string   _inst;      // This instrument
   Appender!(ubyte[]) _outBuf;  // Heap based output buffer

   bool    _quickLook;  // If true, calibrate data

   L0Pkt[][ushort] _segSet;  // Accumlator for segmented data

   Decoder[ushort] _decoders; // One decoder for each ccsds APID
   Encoder!(SF)[string] _encoders; // One encoder for each das packetID

   /* Start of public interface */
public:
   this(
      PR packets, ref Connection pConn, string sInst, string[] pDataSets,  
      string[] pParams, bool bQuicklook = false, ubyte uModel = 0
   ){
      _inst = sInst.toUpper();
      _rows = rows;
      _outBuf.clear();

      // Get datasets to output
      //   from component channels
      //     from source apids
      
      // Find out what my datasets are
      QueryParams qDs;
      qDs.sqlCommand = "select instrument,dataset,l1id,qlid,label,info 
from dataset_t where instrument = $1 order by seq;";
      qDs.argsVariadic(_inst.toUpper());

      immutable(Answer) mDs = pConn.execParams(qDs);
      if(mDs.length == 0){
         throw new Exception(format!"DB does not define any datasets for %s."(_inst));
      }

      foreach(ds; mDs.rangify()){
         string sDs = ds["dataset"].as!string;
         if((pSets.length == 0)||pSets.canFind(sDs)){
            _encoders[sDs] = Encoder!SF(ds, bQuicklook);
         }
      }

      // Get the list of parameters to stream in each dataset.  If no parameter
      // sub-select was provied, just send everything in each dataset
      bool bAnyOut = false;
      foreach(ref encoder; _encoders){
         QueryParams qParam;
         qParam.sqlCommand = "select 
  seq, param, comps, rank, label, complbl, info, param_t.valtype as rawvt, 
  caltype, cal_t.physdim as caldim, cal_t.units as calunits,
  cal_t.valtype as calvt, caldata 
from 
  param_t left join cal_t using (instrument,dataset,param)
where 
  instrument = $1 and dataset ilike $2 order by seq;";
         qParam.argsVariadic(_inst, encoder.name);
         debugf("query:  %s\n  args: %s, %s", qParam.sqlCommand, _inst, encoder.name);

         immutable(Answer) mParams = pConn.execParams(qParam);
         debugf("result: %d rows", mParams.length);

         foreach(param; mParams.rangify()){
            string sParam = param["param"].as!string;
            if((pParams.length == 0)||pParams.canFind(sParam)){
               encoder.addParam(param);
               bAnyOut = true;
            }
         }

         if(!bAnyOut)
            continue;

         // Find the APIDs with channels that can supply the parameters
         bool bAnyIn = false;
         
         QueryParams qChan;
         qChan.sqlCommand = format!("
select
  param_t.seq, param_t.param, param_t.rank, param_t.comps,
  chan_t.start, chan_t.bits, chan_t.items, chan_t.pad, chan_t.coordinc,
  chan_t.incunit, chan_t.incdim, chan_t.apid, 
  chan_t.subpkt, chan_t.subid, subpkt_t.start as substart, subpkt_t.bits as subbits,
  subpkt_t.idbits as subidbits, subpkt_t.occurs as suboccurs, 
  subpkt_t.pad as subpad, subpkt_t.nanoinc an subinc
from
  param_t left join( chan_t left join subpkt_t using (apid,subpkt))
  using (instrument,dataset,param)
where 
  param_t.instrument = '%s' and param_t.dataset='%s' and param in (
    '%s'
  )
order by 
  seq, apid;")(_inst, encoder.name, encoder.paramList());
         debugf("query: %s", qChan.sqlCommand);

         immutable(Answer) mChan = pConn.execParams(qChan);
         debugf("result: %d rows", mChan.length);

         foreach(chan; mChan.rangify()){
            ushort uApid = chan["apid"].as!ushort;
            string sChanParam = chan["param"].as!string;
            if(!(uApid in _decoders)){ // make decoders on demand
               _decoders[uApid] = Decoder(_inst, uApid);
            }

            int nChanIdx = _decoders[uApid].addChan(chan);
            if(nChanIdx < 0){
               warnf("Ignoring ill-defined channel for param %s in %0x3X", 
                  sChanParam, uApid
               );
               continue;
            }

            // Add lookup for a particular channel in a particular APID
            // for a particular parameter in a particular dataset.
            encoder.addParamSrc(
               chan["param"].as!string, uApid, nChanIdx.to!(ushort)
            );
            bAnyIn = true;
         }

         if(!bAnyIn)
            errorf(
               "No decoder channels are defined for instrument %s, dataset %s.",
               _inst, encoder.name
            );
      }

      // Set the front item
      _setFront();      
   }

   @property ubyte[] front(){ return _outBuf[]; }

   @property bool empty(){ return _outBuf[].length == 0; }

   void popFront(){
      _rows.popFront();
      _setFront();
   }

   /* End of public interface */
private:

   void _setFront(){
      _outBuf.clear();

      // Loop looking for APIDs we're supposed to process
      OUTER: while(true){
         if(_rows.empty) return;

         ushort uApid = _rows.front.pkt.apid;

         // Try again if these are packets I don't care about
         if(!(_rows.front.pkt.apid in _decoders)){
            _rows.popFront();
            continue; 
         }

         // If these are segmented packets, we may need to accumulate more
         // packets first
         if(_rows.front.segno != NOT_SEGMENTED){

            if(_rows.front.segno >= MAX_SEGMENTS){
               errorf("Segment number %d is greater then %d, dropping packet",
                  _rows.front.segno, MAX_SEGMENTS
               );
               _rows.popFront();
               continue;
            }

            if(!(uApid in _segSet)){
               _segSet[uApid].length = MAX_SEGMENTS;
            }

            ushort segno = _rows.front.segno;
            _segSet[uApid][segno] = _rows.front;

            if(_rows.front.pkt.group != SegState.Last){
               // Gonna need to read more to get a complete set
               _rows.popFront();
               continue;
            }
               
            // Parse channel data from set of segmented packets
            bool bOkay = _decoders[_rows.front.pkt.apid].extract(
               _segSet[uApid][0 .. _rows.front.segno + 1]
            );
            if(!bOkay){
               _rows.popFront();
               continue OUTER;
            }     
         }
         else{
            // Not a segmented packet, should be a stand-alone decodeable
            // chunk
            if(!_decoders[_rows.front.pkt.apid].extract(_rows.front)){
               _rows.popFront();
               continue OUTER;
            }
         }

         // Step two, loop over all outbound datasets, send any that have data
         bool bAnySet = false;
         foreach(ref encoder; _encoders){
            if(encoder.setIfReady(_decoders[_rows.front.pkt.apid], _outBuf)) 
               bAnySet = true;
         }

         if(!bAnySet){
            // Nothing added to the output buffer... try again
            _rows.popFront();
            continue OUTER;
         }
         
         break OUTER;  // buffer has been set
      }
   }
}
