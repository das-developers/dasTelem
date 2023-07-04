/++ Construct codecs from user preferences and mission configuration data +/
module dastelem.builder;

import std.string: join, toUpper;

import das2.producer: Property;

import dastelem.dbase;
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
	const(ushort[]) pApid, string[] pSets, string[] pParams, bool bCalib, 
){

	string sINST = sInst.toUpper();

	// Create a multi-channel decoder for each L0 packet ID of interest
	Decoder[ushort] mDecoder;

	string[] pCols = [
		"subcom", "instrument", "dataset", "param", "use", "apid", "subid", 
		"items", "bytes", "enc", "isseq", "start", "bits", "pad", "padevery",
		"seqbeg", "seqinc", "idstart", "idbits", "numids", "idpad", "idenc"
	];

	string sQuery = format!("select (\n"~
		"%s\n"~
		") from \n"~
		"   chan_t left join subcom_t using (subcom) where instrument = '%s'\n"
	)(pCols.join(", "), sINST);

	if(pSets.length > 0)
		sQuery ~= format!"   and dataset in ('%s')\n"(pSets.join("', '"));

	if(pParams.length > 0)
		sQuery ~= format!"   and param in ('%s')\n"(pParams.join("', '"));

	if(pSets.length > 0)
		sQuery ~= format!"   and chan_t.apid in (%s)\n"(
			pApid.map!(n => format!"x'%03X'::int"(n)).join(", ")
		);

	sQuery ~= "order by dataset,param,chan_t.apid;";

	// On the side, keep a list of datasets that will matter, by the nature of the
	// query above, this is already reduced to the datasets we have to care about.
	string[] pDs;

	foreach(mRow; pConn.exec(sQuery).rangify()){

		string[string] mConfig;
		foreach(sCol; pCols)
			mConfig[sCol] = mRow[sCol].as!string;
		
		ushort uApid = mRow["apid"].as!ushort;
		if(!(uApid in mDecoder)){
			mDecoder[uApid] = Decoder(sINST, uApid);
		}

		mDecode[uApid].addChan(mConfig);

		string sDs = mRow["dataset"].as!string;
		if(!pDs.canFind(sDs))
			pDs ~= [sDs];
	}

	// Create a dataset encoder for each given dataset
	DasEncoder!(SF)[string] mEncoder;

	// Mission properties
	sQuery = "select (pname, ptype, pval, punits) from prop_t order by pname;";
	Property[] pGlobalProps;
	foreach(mRow; pConn.exec(sQuery).rangify()){
		pGlobalProps ~= [Property(
			mRow["pname"].as!string, mRow["ptype"].as!string,
			mRow["pval"].as!string, mRow["punits"].as!string
		)];
	}

	// Instrument properties
	QueryParams p;
	p.sqlCommand = "select (pname, ptype, pval, punits) from iprop_t where "~
		"instrument = $1 order by pname;";
	p.argsVariadic(sINST);
	
	foreach(mRow; pConn.execParams(p).rangify()){
		pGlobalProps ~= [Property(
			format!"inst_%s"(mRow["pname"].as!string), mRow["ptype"].as!string,
			mRow["pval"].as!string, mRow["punits"].as!string
		)];
	}

	// Model properties
	QueryParams p;
	p.sqlCommand = "select (pname, ptype, pval, punits) from mprop_t where "~
		"instrument = $1 order by pname;";
	p.argsVariadic(sINST);
	
	foreach(mRow; pConn.execParams(p).rangify()){
		pGlobalProps ~= [Property(
			format!"model_%s"(mRow["pname"].as!string), mRow["ptype"].as!string,
			mRow["pval"].as!string, mRow["punits"].as!string
		)];
	}

	// Now loop over all the datasets
	sQuery = format!(
		"select (instrument, dataset, l1id, qlid) from dataset_t where "~
		"instrument = '%s' and dataset in ('%s') order by seq;"
	)(sINST, pDs.join(", "));

	foreach(mRow; pConn.execParams(p).rangify()){
		string sDs = mRow["dataset"].as!string;

		QueryParams subp;
		subp.sqlCommand = "select pname, ptype, pval from dprop_t where instrument = $1"~
			" and dataset = $2 order by pname;";
		subp.argsVariadic(sINST, sDs);

		Property[] pDsProps = pConn.execParams(p).rangify.map!(mRow => Property(
			mRow["pname"].as!string, mRow["ptype"].as!string, 
			mRow["ptype"].as!string, mRow["punits"].as!string
		)).array;

		ushort uPktId = bCalib ? mRow["qlid"].as!ushort : mRow["l1id"].as!ushort;
		mEncoder[sDs] = DasEncoder!SF(sDs, uPktId, pDsProps, bCalib);

		// Now loop over all the parameters and parameter properites
		subp.subCommand = "select "~
		"instrument,dataset,pdim,param,use,coord,copms,cnames,datasrc,valtype,"~
		"vardata,units,shape "~
		"from param_t left join var_t using (instrument,dataset,param) "~
		"where instrument = $1 and dataset in = $2 order by seq,use;";
		subp.argsVariadic(sINST, sDs);

		foreach(mSubRow; pConn.execParams(subp).rangify()){
			string sParam = mSubRow["param"];

			string[string] mConfig;

			foreach(sCol; pCols)
				mConfig[sCol] = mRow[sCol].as!string;


				QueryParams ssubp;
				ssubp.sqlCommand = "select pname, ptype, pval from pprop_t where instrument = $1"~
					" and dataset = $2 and param = $3 order by pname;";
				ssubp.argsVariadic(sINST, sDs, sParam);

				Property[] pParamProps = pConn.execParams(p).rangify.map!(mRow => Property(
					mRow["pname"].as!string, mRow["ptype"].as!string, 
					mRow["ptype"].as!string, mRow["punits"].as!string
				)).array;

				mEncoder[sDs].addParam(mConfig, pParamParams);
		}
	}

	return DasCodec!(R,SF)(R, sINST, pGlobalParams, mDecoder, mEncoder);
}

// Other builds for other codecs or for DasCodecs from other input data go here...
