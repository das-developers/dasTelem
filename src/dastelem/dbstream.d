/++ Stream pre-parsed time series data from the database +/

module dastelem.dbstream;

import std.algorithm: map;
import std.array:     array;
import std.format:    format;

import das2.time:      DasTime;
import das2.producer:  Property;

import dastelem.dbase: Answer, Connection, DBContentException, Row, 
                       QueryParams, TimeQueryInfo, Value, as, query, rangify;

/* ************************************************************************* */

struct DsHandler {
	Property[] _dsProps;

	this(ref Connection pConn, string sName, string sInst = ""){


	};
}


/++ Convert a user request for tabel-data into usable DB queries and 
 + das streams.
 +
 + The most common use of this class follows.
 + 
 + Examples:
 + --------------------------
 + DbStreamer streamer = DbStreamer(conn, sColl, pDs, pParam, dtBeg, dtEnd);
 +
 + streamer.timeQueryInfo()                // Create a list of time queries
 +	  .rtDbReader(conn, bWait, bRealTime)   // A range object that returns Rows
 +   .streamer.streamFrom()                // A range object that returns Byte-Ranges
 +   .flushBinWriter();                    // Binary data writer from das2D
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
	DsHandler[] _datasets;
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
		p.query("select schema from tset_t where collection = $1", sColl);
		auto mTbl = pConn.execParams(p);
		if(mTbl.length == 0)
			throw new DBContentException(format!"Table collection '%s' not found"(sColl));
		
		// Start collecting collection level properties for the header
		p.query(
			"select pname,ptype,pval,punits from tset_prop_t where colloction = $1"~
			" order by pname", sColl
		);

		_strmProps = pConn.execParams(p).rangify().map!(r => _toProp(r)).array;
		
		// For each instance and dataset combination we have to output a dataset

		// Now we dive into the datasets
		p.query(
			"select dataset, count(*) from tset_ds_inst_t where collection = $1 "~
			"group by dataset order by dataset", sColl
		);

		foreach(row; pConn.execParams(p).rangify()){
			

		}
	}

	TimeQueryInfo timeQueryInfo(){
		return timeQueryInfo();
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
	string _s(in Value v){  return v.as!(string); }

	Property _toProp(Row row){
		return Property( 
			row["pname"].as!string, row["ptype"].as!string, 
			row["pval"].as!string, row["punits"].as!string
		);
	}

}




