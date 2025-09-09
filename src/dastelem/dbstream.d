/++ Stream pre-parsed time series data from the database +/

module dastelem.dbstream;

import std.algorithm: canFind, countUntil, map;
import std.array:     array, join;
import std.exception: enforce;
import std.format:    format;

// TODO: Remove
import std.stdio:     writeln;

import das2.log:       loglevel, debugf, DASLOG_DEBUG;
import das2.time:      DasTime;
import das2.producer:  Property;

import dastelem.dbase: Answer, Connection, DBContentException, Row, 
                       QueryParams, TimeQueryInfo, Value, as, query, rangify;


/* ************************************************************************* */
/* Little utilities */

private string _s(in Value v){  return v.as!(string); }

private Property _toProp(Row row){
	return Property( 
		row["pname"].as!string, row["ptype"].as!string, 
		row["pval"].as!string, row["punits"].as!string
	);
}


/* ************************************************************************* */

struct DimHandler {
	string sName;
}


struct InstHandler {
	string sName;
	string sTable;
	short nPktId;
}

struct DsHandler {
	string sName;
	InstHandler[string] mInst;  // Listing of number of instances of the dataset
	Property[] pProps;
	DimHandler[] pDims;  // Use an array because these are ordered

	// Make a dataset with it's first instance
	this(string sName, string sInst, string sTable, short nId)
	{
		this.sName = sName; 
		mInst[sInst] = InstHandler(sInst, sTable, nId);
	}

	size_t add(string sInst, string sTable, short nId){
		enforce( !(sInst in mInst), "Instance already defined!");
		mInst[sInst] = InstHandler(sInst, sTable, nId);
		return mInst.length;
	}

	size_t add(Property prop){
		pProps ~= [prop];
		return pProps.length;
	}

	bool hasInst(string sInst){
		return ((sInst in mInst) !is null);
	}
	
	bool hasDim(string sDim){
		foreach(ref dim; pDims){
			if(dim.sName == sDim) 
				return true;
		}
		return false;
	}

	string toString(){
		auto rng = mInst.byValue().map!(I => format!"%s from %s as %d"(
			I.sName, I.sTable, I.nPktId
		));
		string sTitle = format!"%s: %s"(sName, rng.join(";  "));

		string sProps = pProps.map!(p => format!"%s"(p)).join("\n       ");
		
		return sProps.length ? format!"%s\n       %s"(sTitle, sProps) : sTitle;
	}
}


/++ Convert a user request for tabel-data into usable DB queries and 
 + das streams.
 +
 + The most common use of this class follows.
 + 
 + Examples:
 + --------------------------
 + auto streamer = DbStreamer(conn, sColl, pDs, pParams);
 + auto qi = streamer.timeQueryInfo();
 + auto pReader = RtDbReader(qi, conn, dtBeg, dtEnd, bWait, bRealtime)
 +
 + streamer.stream(pReader).flushBinWriter;
 + --------------------------
 +
 + Args:
 +   pConn   = A postgresql connection object
 +   sColl   = The name of the collection 
 +   pDs     = Only select the given datasets in a collection
 +   pParams = Only select the given params in the collection (regardless of table)
 +   dtBeg   = The 
 +/
struct DbStreamer(pR) {
private:
	TimeQueryInfo[] _pQueries;
	Property[] _strmProps;
	DsHandler[string] _mDs;
	string[] _pOrder;  // The order in which handlers should be run
	pR _pRowMaker;
	bool _empty;
	ubyte[] _outBuf;

public:

	this(
		ref Connection pConn, string sColl, string sInst = "", string[] pDs = [], 
		string[] pParam = []
	){
		QueryParams p;

		// Save off the schema
		p.query("select dbschema from tset_t where collection = $1", sColl);
		auto mTbl = pConn.execParams(p);
		if(mTbl.length == 0)
			throw new DBContentException(format!"Table collection '%s' not found"(sColl));
		
		// Start collecting collection level properties for the header
		p.query(
			"select pname,ptype,pval,punits from tset_prop_t where collection = $1"~
			" order by pname", sColl
		);

		_strmProps = pConn.execParams(p).rangify().map!(r => _toProp(r)).array;
		
		// For each instance and dataset combination we have to output a dataset

		// Now we dive into the datasets
		string sDsList = pDs.length ? format!"'%s'"(pDs.join("', '")) : "" ;
		string sSel = "select dataset,instance,l2id,datable from tset_ds_inst_t ";
		string sOrd = "order by dataset, instance";
		if(sDsList.length){
			if(sInst.length)
				p.query(
					sSel~format!"where collection = $1 and instance = $2 and dataset in (%s) "(sDsList) ~ 
					sOrd, sColl, sInst
				);
			else
				p.query(
					sSel ~ format!"where collection = $1 and dataset in (%s) "(sDsList) ~ sOrd, sColl
				);
		}
		else{
			if(sInst.length)
				p.query(sSel ~ "where collection = $1 and instance = $2 ", sColl, sInst);
			else
				p.query(sSel ~ "where collection = $1 ", sColl);			
		}

		// Save the Datasets off so that we go in order
		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row[0]);
			if(_pOrder.canFind(sDs)){
				_mDs[sDs].add(_s(row["instance"]), _s(row["datable"]), row["l2id"].as!short );
			}
			else{
				_pOrder ~= [sDs];
				_mDs[sDs] =  DsHandler(sDs, _s(row["instance"]), _s(row["datable"]), row["l2id"].as!short );
			}
		}
		
		// Get the dataset parameters in one query
		if(sDsList.length)
			p.query(
				"select dataset, pname, ptype, pval, punits from tset_ds_prop_t" ~
				format!" where collection = $1 and dataset in (%s) order by dataset,pname"(sDsList),
				sColl
			);
		else
			p.query(
				"select dataset, pname, ptype, pval, punits from tset_ds_prop_t" ~
				" where collection = $1 order by dataset,pname" , sColl
			);
		foreach(row; pConn.execParams(p).rangify())
			_mDs[_s(row[0])].add(_toProp(row));

		if(loglevel() <= DASLOG_DEBUG){
			foreach(ref prop; _strmProps)
				debugf(format!"%s"(prop));
			foreach(ref hndlr; _mDs.byValue())
				debugf(hndlr.toString());
		}


		// The big variable query, creats ancillary items such as frames on demand.
		sSel = "select 
	dataset
	,coord,pdim,param,axis,defout
	,use,datasrc,semantic,vardata,units,shape,
	comps,cnames,frame,compsys,dirs,refbody,bodyfixed,summary
from
	tset_ds_var_t left join tset_ds_dim_t using (collection,dataset,param)
	left join cal_frame_t using (frame)
where 
	collection = $1";
		
		string sWhere = "";
		if(sDsList.length)
			sWhere = format!" and dataset in (%s)"(sDsList);
		
		if(pParam.length)
			sWhere ~= format!" and param in ('%s')"(pParam.join("', '"));
		
		sOrd = "\norder by dataset,seq,use";

		p.query(sSel ~ sWhere ~ sOrd, sColl);
		
		foreach(row; pConn.execParams(p).rangify()){
			string sDs = _s(row[0]);

			writeln(row);
		}
	}

	TimeQueryInfo timeQueryInfo(){
		return TimeQueryInfo();
	}

	// Assumes class (aka reference) semantics for the row maker
	ref DbStreamer stream(pR)(pR pRowMaker){
		_pRowMaker = pRowMaker;
		return this;
	}

	@property ubyte[] front(){ return _outBuf[]; }

	@property bool empty(){return _outBuf[].length == 0; }

	void popFront(){
		//TODO: write me

	}

private:

}




