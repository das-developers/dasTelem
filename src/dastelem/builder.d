/++ Construct codecs from user preferences and mission configuration data +/
module dastelem.builder;

import std.string: join, toUpper;

import dastelem.dbase;
import dastelem.decode: Channel;
import dastelem.encode;
import dastelem.codec;

/++ Returns a Level 0 to Level 1 or Quicklook packet codec configured using
 + database tables and provided filters.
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

   // Create a channel decoder for each channel that matches the given
   // datasets, parameters and apids.

   Channel[] pChan;

   string[] pCols = [
      "subcom", "instrument", "dataset", "param", "use", "apid", "subid", 
      "items", "bytes", "enc", "isseq", "start", "bits", "pad", "padevery",
      "seqbeg", "seqinc", "idstart", "idbits", "numids", "idpad", "idenc"
   ];

   string sQuery = format!("select (\n"~
      "%s\n"~
      ") from \n"~
      "   chan_t left join subcom_t using (subcom) where instrument = '%s'\n"
   )(pCols.join(", "), sInst.toUpper());

   if(pSets.length > 0)
      sQuery ~= format!"   and dataset in ('%s')\n"(pSets.join("', '"));

   if(pParams.length > 0)
      sQuery ~= format!"   and param in ('%s')\n"(pParams.join("', '"));

   if(pSets.length > 0)
      sQuery ~= format!"   and chan_t.apid in (%s)\n"(
         pApid.map!(n => format!"x'%03X'::int"(n)).join(", ")
      );

   sQuery ~= ";";

   foreach(mRow; pConn.exec(sQuery).rangify()){

      string[string] mConfig;
      foreach(sCol; pCols)
         mConfig[sCol] = mRow[sCol].as!string;
      
      pChan ~= Channel(mConfig);
   }

   // Create a dataset encoder for each given dataset, but include only the
   // given parameters.  Construction is multi-stage since arbitary properties
   // can be attached to each parameter of each dateset.  In addition the overall
   // encoder can have properties.

   DsEncoder[] pEncoders;

   string[] pCols = [
      
   ];
   
}