// Copyright (C) 2023-2026 Chris Piker <chris-piker@uiowa.edu>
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

/++ Generating codec configurations +/

module dastelem.config;

import std.algorithm: all, canFind, map, sort;
import std.array:     array;
import std.conv:      to;
import std.exception: enforce;
import std.datetime:  Date, DateTime;
import std.format:    format;
import std.json:      JSONValue, parseJSON;
import std.stdio:     stderr;
import std.string:    join, toLower, toUpper, replace, split;

import dpq2: Connection, QueryParams, Answer, Row, Value, Array,
             rangify, as, asArray;

import das3.log:  debugf, infof, warnf, errorf;
import das3.producer: stdAxisSymbol;

private alias JsonValue = JSONValue;  // Just a style thing
private alias parseJson = parseJSON; 

/* ************************************************************************ */

string[string] g_mDbToDasType;

private void _initValType(){
	g_mDbToDasType = [
		"b":"bool", "ba":"boolArray", "dt":"datetime", "dtr":"datetimeRange", 
		"dta":"datetimeArray", "i":"integer", "ir":"integerRange", "ia":"integerArray", 
		"r":"real", "rr":"realRange", "ra":"realArray", "s":"string", "sa":"stringArray"
	];
}

private JsonValue[] _getVersionProps(ref Connection pConn, string sInst)
{
	JsonValue[] pRet;

	string _sInst = sInst.toUpper();
	QueryParams p; 
	p.sqlCommand = "select item,version,revdate from version_t where "~
	"applies is null or applies = $1 order by revdate asc";

	p.argsVariadic(sInst);

	foreach(mRow; pConn.execParams(p).rangify()){
		string sItem = mRow["item"].as!string;

		string sProp = format!(`{"name":"%s_version", "value":"%s"}`)(sItem, mRow["version"].as!string);
		JsonValue jvVerProp = parseJson(sProp);

		DateTime dt = mRow["revdate"].as!DateTime;
		JsonValue jvDateProp = parseJson(format!(
			`{"name":"%s_revdate", "type":"datetime", "value":"%s"}`
		)(sItem, dt.date.toISOExtString()));

		pRet ~= [jvVerProp, jvDateProp];
	}
	return pRet;
}

private JsonValue _assemblyProps(ref Connection pConn, string sInst, string sModel)
{
	JsonValue jvRet = parseJson(`[]`);
	QueryParams p; 
	p.sqlCommand = "select pname,from_tt2k(ttbeg) as dtbeg, from_tt2k(ttend) as dtend ,pval "~
	"from asm_member_t join asm_prop_t using (assembly) "~
	"where instrument = $1 and model = $2 and ptype = 's' "~
	"order by pname, ttbeg asc";

	p.argsVariadic(sInst, sModel);
	debugf("With:  $1 = '%s' and $2 = '%s' ...", sInst, sModel);
	debugf("Query: %s\n", p.sqlCommand);

	foreach(mRow; pConn.execParams(p).rangify()){
		string sProp = mRow["pname"].as!string;
		string sBeg = mRow["dtbeg"].as!DateTime.date.toISOExtString();
		string sEnd = mRow["dtend"].isNull() ?  "2093-07-10" : mRow["dtend"].as!(DateTime).date.toISOExtString();

		string sTimeProp = format!`{"name":"%s", "begin":"%s", "end":"%s", "value":"%s"}`(
			sProp, sBeg, sEnd, mRow["pval"].isNull() ? "" : mRow["pval"].as!string
		);
		JsonValue jvTimeProp = parseJson(sTimeProp);
		jvRet.array ~= [jvTimeProp];
	}
	return jvRet;
}

private JsonValue _mkProp(ref Row mRow, string sPrefix)
{
	string sTmp;
	string[string] mProp; // Build up the array
	foreach(sCol; ["pname", "ptype", "pval", "punits"]){
		switch(sCol){
		case "pname":
			sTmp = mRow[sCol].as!string;
			if(sPrefix.length > 0)
				mProp["name"] = format!"%s%s%s"(sPrefix, sTmp[0..1].toUpper(), sTmp[1..$]);
			else
				mProp["name"] = sTmp;
			break;
		case "ptype":
			sTmp = mRow[sCol].as!string;
			if(sTmp != "s")
				mProp["type"] = g_mDbToDasType[sTmp];
			break;
		case "pval":
			// Delay values substitutions until a data read request is issued
			mProp["value"] = mRow[sCol].as!string;
			break;
		case "punits":
			sTmp = mRow[sCol].as!string;
			if(sTmp.length > 0)
				mProp["units"] = sTmp;
			break;
		default:  enforce(false, "Unrecognized DB Schema change"); break;
		}
	}

	return JsonValue(mProp);
}

private void _addProps(
	ref JsonValue jv, string sPrefix, ref immutable(Answer) mProps,
	string sDataset, string sParam
){
	if(g_mDbToDasType.length == 0)
		_initValType();

	foreach(mRow; mProps.rangify()){
		if((mRow["dataset"].as!string == sDataset)&&
			(mRow["param"].as!string == sParam))
			jv.array ~= _mkProp(mRow, sPrefix);
	}
}

/* Given a big table of properties, pull out the ones for this 
   specific role variable.  The select array is expected to 
   be:  [sDs, sParam, sUse], 
 */
private void _attachVarProps(
	ref JsonValue jvVar, string[] pWhich, ref immutable(Answer) mVProps
){
	string sDs, sParam, sUse;
	foreach(mRow; mVProps.rangify()){
		
		sDs = mRow["dataset"].as!string;
		if(sDs != pWhich[0]) continue;

		sParam = mRow["param"].as!string;
		if(sParam != pWhich[1]) continue;

		sUse = mRow["use"].as!string;
		if(sUse != pWhich[2]) continue;

		// Ding ding, we have a winner!
		if(!("properties" in jvVar))
			jvVar["properties"] = parseJson(`[]`);

		jvVar["properties"].array ~= _mkProp(mRow, "");
	}
}

private void _addProps(
	ref JsonValue jv, string sPrefix, ref Connection pConn, string sTable, 
	string[string] mWhere = null
){

	if(g_mDbToDasType.length == 0)
		_initValType();

	string[] pCols = ["pname", "ptype", "pval", "punits"];
	string sQuery;
	if(mWhere.length == 0){
		sQuery = format!("select %s from %s order by pname;")(
			pCols.join(", "), sTable
		);
	}
	else{
		sQuery = format!("select %s from %s where %s order by pname;")(
			pCols.join(", "), sTable, 
			mWhere.byKeyValue.map!(m => format!"%s = '%s'"(m.key, m.value)).join(" and ")
		);
	}
	
	//infof("Sending: %s", sQuery);
	foreach(mRow; pConn.exec(sQuery).rangify())
		jv.array ~= _mkProp(mRow, sPrefix);
	
}

// Convert an array of string postgresql data into a type json array
private JsonValue _pgAryToJv(T)(immutable(Value) pgVal)
	if(!is(T : bool))
{
	Array pIn = pgVal.asArray;
	T[] pOut;
	pOut.length = pIn.length;
	foreach(i; 0..pIn.length){
		pOut[i] = to!T( pIn[i].as!(string) );
	}
	return JsonValue(pOut);
}

private JsonValue _pgAryToJv(T)(immutable(Value) pgVal)
	if( is(T: bool))
{
	Array pIn = pgVal.asArray;
	T[] pOut;
	pOut.length = pIn.length;
	foreach(i; 0..pIn.length){
		string sVal = pIn[i].as!string;
		pOut[i] = ((sVal.length > 0) && "tT1".canFind(sVal[0]));
	}
	return JsonValue(pOut);
}

private JsonValue _mkParam(
	string sDataset, string sParam, string sPhysDim, ref immutable(Answer) mProps,
	string sAxis = ""
){
	JsonValue jv = parseJson(format!`{"physDim":"%s", "properties":[], "vars":{}}`(sPhysDim));
	_addProps(jv["properties"], "", mProps, sDataset, sParam);
	if(sAxis.length > 0)
		jv["axis"] = sAxis;
	return jv;
}

//private JsonValue* getParam(ref JsonValue jvDs, string sParam){
//	return null;
//}

private bool _addVarChan(
	ref JsonValue jvDs, string sParam, string sUse, string sL0Id, ref JsonValue jvChan
){
	JsonValue* pJvParam = null;

	if(sParam in jvDs["coords"])
		pJvParam = &(jvDs["coords"][sParam]);
	else if (sParam in jvDs["data"])
		pJvParam = &(jvDs["data"][sParam]);
	else {
		errorf("No coordinate or data parameter named '%s' in the dataset", sParam);
		return false;
	}

	if(!(sUse in (*pJvParam)["vars"])){
		errorf("Variable '%s:%s' not defined.", sUse, sParam);
		return false;
	}

	JsonValue* pJvVar = &((*pJvParam)["vars"][sUse]);

	if(!("packet" in *pJvVar)){
		errorf("'packet' section not present in variable '%s:%s'", sParam, sUse);
		return false;
	}

	JsonValue* pJvPkt = &((*pJvVar)["packet"]);
	if(!("channels" in (*pJvPkt))){
		errorf(
			"'channels' dictionary missing from packet section of variable '%s:%s'",
			sParam, sUse
		);
		return false;
	}

	JsonValue* pJvChans = &((*pJvPkt)["channels"]);
		
	// This makes the assumption that one L0 packet supplies only one channel
	// per associated variable. (not that channels can supply cartesian vectors)
	pJvChans.object[sL0Id] = jvChan;

	//infof("My channel is %s", jvChan.toString());
	//infof("And they attach to %s", jvChans.toString());

	return true;
}

// Maps raw to calibrated values, possibly via linear interpolation
immutable(bool) DENSE = true;
immutable(bool) SPARSE = false;

struct CalMap(T){
	bool dense = false; // If true
	int[]  raw = null;
	int offset = 0;
	T[]  calib = null;
}

/++ Generate a mapping of index values to some other value type
 + Params:
 + 	T = The mapped to type
 +
 +    pConn = A database connection
 +
 +    sTable = The table containing the value map
 +
 +    bDense = true if index values should increment by one after an optional offset
 +
 + Returns:
 +   A table of values that is assumed to increase by one raw position each time
 +                
 +/
private CalMap!T _getCalMap(T)(ref Connection pConn, string sTable, bool bDense)
	if(is(T == double) || is(T == int) || is(T == string))
{
	string sQuery;
	static if(is(T == double)){
		sQuery = format!"select from_int,to_real::double precision from \"%s\" order by from_int;"(sTable);
	}
	else if(is(T == int)){
		sQuery = format!"select from_int,to_int from \"%s\" order by from_int;"(sTable);
	}
	else if(is(T == string)){
		sQuery = format!"select from_int,to_string from \"%s\" order by from_int;"(sTable);
	}
	else{
		enforce(false, "Invalid calibration map type");
	}

	//p.argsVariadic(sTable);

	// Get the answer all at once so that we aren't allocating an array one item
	// at a time
	debugf("Query: %s\n", sQuery);
	QueryParams p; p.sqlCommand = sQuery;
	immutable(Answer) mTbl = pConn.execParams(p);
	//debugf(format!"Output %d rows"(mTbl.length));
	
	CalMap!T calMap; 
	calMap.calib.length = mTbl.length;
	calMap.dense = bDense;
	if(calMap.dense){
		calMap.offset = 0;
		foreach(i; 0..mTbl.length){
			calMap.calib[i] = mTbl[i][1].as!T;
			int index = mTbl[i][0].as!int;
			if(index < calMap.offset) calMap.offset = index;

			if(i > 0){
				if( (mTbl[i][0].as!int - mTbl[i-1][0].as!int) != 1)
					enforce(false, format!"Break in dense index map between %d and %d"(i, i-1));
			}
		}
	}
	else{
		calMap.raw.length = mTbl.length;
		foreach(i; 0..mTbl.length){
			calMap.raw[i] = mTbl[i][0].as!int;
			calMap.calib[i] = mTbl[i][1].as!T;
		}	
	}
	
	return calMap;
}


// Given a set of axes, provide a recommended plotting scheme, this is only
// a hint.  TODO: make this more comprehensive
private string _recPlotScheme(string[] pAxes){

	string sBase;
	if(      ["r","θ","φ"].map!(s => pAxes.canFind(s)).all) sBase = "spherical";
	else if( ["φ","θ","a"].map!(s => pAxes.canFind(s)).all) sBase = "spherical";
	else if( ["ρ","φ","z"].map!(s => pAxes.canFind(s)).all) sBase = "cylindrical";
	else if( ["r","φ"    ].map!(s => pAxes.canFind(s)).all) sBase = "polar";
	else if( ["x","y","z"].map!(s => pAxes.canFind(s)).all) sBase = "cartesian3d";
	else sBase = "cartesian2d";

	if(pAxes.canFind("t")) return sBase ~= ":movie";
	else return sBase;
}
			
/++ Returns a Level 0 to Level 1 or Quicklook packet codec configured using
 + database tables and provided filters.
 +
 + The following tables are required: ds_t, ds_dim_t, ds_var_t, ds_var_chan_t
 + for Level 1 output.  cal_t is required for quicklook output.
 +
 + Params:
 +    rPkts -   An input range suppling L0 packets.
 +    pConn -   A postgresql connection object.
 +    sInst -   The instrument for which data are desired.
 +    sModel -  The model name of the instrument for which data are desired.
 +    pL0Id -   If non-empty, drop any input packets that don't match this list of IDs.
 +    pSets -   If non-empty, only stream data for the given datasets.
 +    pParams - If non-empty, only output parameters in this set.
 +    bCalib -  If true, apply quicklook calibrations to the data on output.
 +
 + Returns:
 +    A JSONValue structure. If filter conditions eliminate all possible 
 +    data output, the isNull property of the returned structure will be true.
 +/
JsonValue codecConfig(ref Connection pConn, string sInst, string sModel, 
	const(ushort[]) pL0Id, string[] pSets, string[] pParams, bool bCalib, 
){

	string sINST = sInst.toUpper();

	// The inputs can be overly specified. Filtering by L0 Pkt ID can automatically
	// eliminate some datasets, and filtering by properies can eliminate 
	// others.  Get the list of datasets left after all filters are applied
	string sQuery = "select distinct ds_var_chan_t.dataset, ds_t.seq from ds_var_chan_t"~
	" left join ds_t using (instrument, dataset)";

	string[] pWhere = [format!"ds_var_chan_t.instrument = '%s'"(sINST)];
	if(pL0Id.length > 0) 
		pWhere ~= format!"ds_var_chan_t.l0id in (%s)"(
			pL0Id.map!(n => to!string(n)).join(", ")
		);

	// Here we only care about data params
	if(pParams.length > 0)
		pWhere ~= format!"ds_var_chan_t.param in ('%s')"(pParams.join("', '"));
	if(pSets.length > 0) 
		pWhere ~= format!"ds_var_chan_t.dataset in ('%s')"(pSets.join("', '"));

	sQuery ~= format!" where %s order by ds_t.seq;"(pWhere.join(" and "));

	string[] pDs;
	debugf("Query: %s\n", sQuery);
	foreach(mRow; pConn.exec(sQuery).rangify()){
		pDs ~= mRow[0].as!string;
	}

	if(pDs.length == 0)	
		return JsonValue();

	// Looks like something can be read
	JsonValue jvConf = parseJson(format!(
		`{"properties":[{"name":"instrument", "value":"%s"}], "datasets":{}}`
	)(sINST));

	// Save off the cal level
	jvConf["properties"].array ~= [parseJson(format!`{"name":"cal", "value":"%s"}`(
		bCalib ? "1" : "0"
	))];

	// Get the schema version 
	jvConf["properties"].array ~= _getVersionProps(pConn, sInst);

	// Add Mission, Assembly Instrument and Model Properties
	string[string][string] mReplace;
	jvConf["timedProps"] = _assemblyProps(pConn, sINST, sModel);

	_addProps(jvConf["properties"], "", pConn, "mis_prop_t");
	_addProps(jvConf["properties"], "", pConn, "inst_prop_t", ["instrument":sINST]);
	_addProps(jvConf["properties"], "", pConn, "inst_model_prop_t", 
		["instrument":sInst, "model":sModel]
	);

	// STAGE 1: Build all the datasets identified above
	sQuery = format!(
		"select instrument, dataset, l1id, qlid from ds_t where "~
		"instrument = '%s' and dataset in ('%s') order by seq;"
	)(sINST, pDs.join("', '"));

	foreach(mDs; pConn.exec(sQuery).rangify()){
		string sDs = mDs["dataset"].as!string;

		JsonValue jvDs = parseJson(format!(
			`{"pktId":"%s","name":"%s", "properties":[], "coords":{}, `~
			`"data":{}, "order":[]}`
		)(bCalib ? mDs["qlid"].as!string : mDs["l1id"].as!string, sDs));		
		
		// Add any properties for the dataset
		_addProps(jvDs["properties"], "", pConn, "ds_prop_t", [
			"instrument":sINST, "dataset":sDs
		]);

		// Get all the parameter properties for this dataset, in a bit of a look
		// ahead we let QL properties override L1 properties and model QL override
		// general QL propertes
		QueryParams p;


		if(!bCalib){
			p.sqlCommand = "select dataset, param, pname, ptype, pval, punits from "~
				"ds_dim_prop_t where instrument = $1 and dataset = $2;";
			p.argsVariadic(sINST, sDs);
			debugf("With:  $1 = '%s' and $2 = '%s' ...", sINST, sDs);
		}
		else{
			p.sqlCommand = 
			"select distinct on (dataset,param,pname)\n"~
			"  dataset, param, pname, ptype, pval, punits\n"~
			"from (\n"~
			"    select 0 as grp_ord,dataset,param,pname,ptype,pval,punits from ds_dim_prop_t\n"~
			"    where instrument = $1 and dataset = $2\n"~
			"  union\n"~
			"    select 1 as grp_ord,dataset,param,pname,ptype,pval,punits from cal_dim_prop_t\n"~
			"    where instrument = $1 and dataset = $2 and model is null\n"~
			"  union\n"~
			"    select 2 as grp_ord,dataset,param,pname,ptype,pval,punits from cal_dim_prop_t\n"~
			"    where instrument = $1 and dataset = $2 and model = $3\n"~
			") as s\n"~
			"order by dataset, param, pname, grp_ord desc;\n";
			p.argsVariadic(sINST, sDs, sModel);
			debugf("With:  $1 = '%s' and $2 = '%s' and $3 = '%s'...", sINST, sDs, sModel);
		}

		debugf("Query: %s\n", p.sqlCommand);
		immutable(Answer) mPProps = pConn.execParams(p);


		// Get all the variable level properties for this dataset too.  There usually
		// aren't many of them, but have them ready nonetheless.
		if(!bCalib){
			p.sqlCommand = "select dataset, param, use, pname, ptype, pval, punits from "~
				"ds_var_prop_t where instrument = $1 and dataset = $2;";
			p.argsVariadic(sINST, sDs);
			debugf("With:  $1 = '%s' and $2 = '%s' ...", sINST, sDs);
		}
		else{
			p.sqlCommand = 
			"select distinct on (dataset,param,use,pname)\n"~
			"  dataset, param, use, pname, ptype, pval, punits\n"~
			"from (\n"~
			"    select 0 as grp_ord,dataset,param,use,pname,ptype,pval,punits from ds_var_prop_t\n"~
			"    where instrument = $1 and dataset = $2\n"~
			"  union\n"~
			"    select 1 as grp_ord,dataset,param,use,pname,ptype,pval,punits from cal_var_prop_t\n"~
			"    where instrument = $1 and dataset = $2 and model is null\n"~
			"  union\n"~
			"    select 2 as grp_ord,dataset,param,use,pname,ptype,pval,punits from cal_var_prop_t\n"~
			"    where instrument = $1 and dataset = $2 and model = $3\n"~
			") as s\n"~
			"order by dataset, param, use, pname, grp_ord desc;\n";
			p.argsVariadic(sINST, sDs, sModel);
			debugf("With:  $1 = '%s' and $2 = '%s' and $3 = '%s'...", sINST, sDs, sModel);
		}
			
		debugf("Query: %s\n", p.sqlCommand);	
		immutable(Answer) mVProps = pConn.execParams(p);

		// Get all the params and variables for this dataset
		sQuery = format!("select "~
		"instrument,dataset,param,pdim,axis,use,coord,comps,cnames::text[] as cnames"~
		",datasrc,semantic,vardata::text[] as vardata,units,shape,seq "~
		"from ds_dim_t left join ds_var_t using (instrument,dataset,param) "~
		"where instrument = '%s' and dataset = '%s'")(sINST, sDs);
		if(pParams.length > 0)
			sQuery ~= format!" and (param in ('%s') or coord)"(pParams.join("', '"));
		sQuery ~= " order by seq,use;";
		
		p.sqlCommand = sQuery;

		int[] pDsShape;
		string[int] mDsOrder;
		string[] pAxes;

		debugf("Query: %s\n", sQuery);
		foreach(mVarRow; pConn.execParams(p).rangify()){
			string sParam   = mVarRow["param"].as!string;
			string sPhysDim = mVarRow["pdim"].as!string;
			string sUse     = mVarRow["use"].as!string;

			JsonValue jvParam;
			if( mVarRow["coord"].as!bool == true){

				string sAxis = mVarRow["axis"].as!string;
				/* string sCoordKey;
				switch(sParam){
					case "t":
					case "x":
					case "y":
					case "z":
					case "r":   
					case "ρ": 
					case "θ":
					case "φ":     sCoordKey = sParam; break;
					case "rho":   sCoordKey = "ρ"; break;
					case "theta": sCoordKey = "θ"; break;
					case "phi":   sCoordKey = "φ"; break;
					default:  enforce(false, format!"Unknown coordinate: '%s'"(sParam));
				}
				*/

				if(!(sParam in jvDs["coords"])){
					jvParam = _mkParam(sDs, sParam, sPhysDim, mPProps, sAxis);
					jvDs["coords"][sParam] = jvParam;
					if(!pAxes.canFind(sAxis)) pAxes ~= [sAxis];
				}
				jvParam = jvDs["coords"][sParam];
			}
			else{
				// Loop over data list and find this parameter, if it exists
				if(!(sParam in jvDs["data"])){
					jvParam = _mkParam(sDs, sParam, sPhysDim, mPProps);
					jvDs["data"][sParam] = jvParam;
					mDsOrder[ mVarRow["seq"].as!int ] = sParam;
				}
				jvParam = jvDs["data"][sParam];
			}

			// Similar items for vectors or scalars
			string sSemantic = mVarRow["semantic"].as!string;
			string sUnits   = mVarRow["units"].as!string;
			sSemantic = (sUnits == "TT2000") ? "datetime" : sSemantic;
			JsonValue jvVar = ["semantic": sSemantic, "units":mVarRow["units"].as!string];

			// If this var has any properties, attached them
			// Just as with dimension level properties, specifically calibrated overrides
			// calibrated which over-rides level 1 properties.
			_attachVarProps(jvVar, [sDs, sParam, sUse], mVProps);
			
			int[] pShape = mVarRow["shape"].as!(int[]);
			jvVar["shape"] = pShape;
			if(pDsShape.length < pShape.length){
				pDsShape.length = pShape.length; // inits to 0
			}
			foreach(i; 0..pShape.length){
				if(pDsShape[i] == 0)
					pDsShape[i] = pShape[i];
				else
					enforce(
						(pShape[i] == 0)||(pShape[i] == pDsShape[i]),
						format!"Variable %s:%s shape %s does not match dataset %s shape %s"(
							sParam, sUse, pShape, sDs, pDsShape
						)
					);
			}

			// Handle the packet, sequence or values sub-element
			string sDataSrc = mVarRow["datasrc"].as!string;
			switch(sDataSrc){

			case "vals":
			{
				// Handle real, integer, string etc. differently;
				Value pData = mVarRow["vardata"];
				switch(sSemantic){
				case "integer": jvVar["values"] = _pgAryToJv!int(pData);    break;
				case "real":    jvVar["values"] = _pgAryToJv!double(pData); break;
				case "bool":    jvVar["values"] = _pgAryToJv!bool(pData);   break;
				default:        jvVar["values"] = _pgAryToJv!string(pData); break;
				}
			}
			break;
			
			case "seq":
			{
				Array pData = mVarRow["vardata"].asArray;
				string[] pStr = [
					pData[0].as!(string).replace("_",""), pData[1].as!(string).replace("_","")
				];
				switch(sSemantic){
				case "integer":
					jvVar["sequence"] = ["minval":to!long(pStr[0]), "interval":to!long(pStr[1])];
					break;
				case "real":
					jvVar["sequence"] = ["minval":to!double(pStr[0]), "interval":to!double(pStr[1])];
					break;
				default:
					enforce(false, format!"Unsupported semantic for sequence '%s'"(sSemantic));
				}
			}
			break;

			case "col":
			{
				Array pData = mVarRow["vardata"].asArray;
				string sCol = pData[0].as!string;
				switch(sCol){
				// The available L0 accessors are hard-coded for now, could make metadata for this
				case "tt2k":
					jvVar["column"] = parseJson(`{"name":"tt2k","enc":"LEint","bytes":8}`);	
					break;
				case "ephem":
					jvVar["column"] = parseJson(`{"name":"ephem","enc":"LEreal","bytes":8}`);	
					break;
				default:
					enforce(false,format!(
						"Can't provide DB column '%s'. Only the time columns 'tt2k' and 'ephem'"~
						"are currently supported"
					)(sCol));
					break;
				}
			}
			break;

			case "pkt":
			{
				int nItems = 1;
				if(pShape.length > 1) 
					foreach(i; 1..pShape.length) 
						if(pShape[i] > 0)
							nItems *= pShape[i];

				// Leave an empty hole where the channels will drop into a L0 PktId dictionary
				jvVar["packet"] = parseJson(format!`{"numItems":%d, "channels":{}}`(nItems));
			}
			break;

			default:
				enforce(false, format!"Unknown datasource '%s' for variable %s:%s"(
					sDataSrc, sParam, sUse
				));
				break;
			}

			// If this item is a vector add the component defintions
			short nComps = mVarRow["comps"].as!short;
			if(nComps != 1){
				jvVar["varType"]  = "vector";
				if(mVarRow["cnames"].asArray.length != nComps){
					enforce(false, format!"%s/%s Expected %d vector component names"(
						sParam, sUse, nComps
					));
				}

				foreach(i; 0..nComps){
					string sComp = mVarRow["cnames"].asArray[i].as!string;
					if(i == 0)
						jvVar["components"] = [["name":sComp]];
					else
						jvVar["components"] ~= [["name":sComp]];
				}
			}
			else{
				jvVar["varType"] = "scalar";				
			}

			jvParam["vars"][sUse] = jvVar;
		}

		int[] keys = mDsOrder.keys;
		keys.sort();
		jvDs["order"] = keys.map!(s => mDsOrder[s]).array;
		jvDs["shape"] = pDsShape;
		jvDs["plot"]  = _recPlotScheme(pAxes);
		jvConf["datasets"][sDs] = jvDs;

	}
 
	// STAGE 2: Defined and attach decoders for each L0 packet ID of interest
	
	sQuery = format!("select \n"~
		"   instrument, dataset, param, coord, use, ds_var_chan_t.l0id,\n"~
		"   items, bytes, enc, isseq, start, bits, pad, padevery,\n"~ 
		"   seqref, seqdata::text[] as seqdata, subcom,\n"~ 
		"   subid, idstart, idbits, numids, idpad, idenc\n"~
		"from \n"~
		"   ds_var_chan_t join ds_dim_t using (instrument, dataset, param)\n"~
		"      left join pkt_subcom_t using (subcom, l0id)\n"~
		"where\n"~
		"   instrument = '%s' and dataset in ('%s')\n"
	)(sINST, pDs.join("', '"));

	if(pParams.length > 0)
		sQuery ~= format!"   and (param in ('%s') or coord)\n"(pParams.join("', '"));

	if(pL0Id.length > 0)
		sQuery ~= format!"   and ds_var_chan_t.l0id in (%s)\n"(
			pL0Id.map!(n => format!"x'%03X'::int"(n)).join(", ")
		);

	sQuery ~= "order by\n   dataset, param, ds_var_chan_t.l0id;";
	QueryParams qpGetChans;
	qpGetChans.sqlCommand = sQuery;

	debugf("Query: %s\n", sQuery);
	foreach(mChan; pConn.execParams(qpGetChans).rangify()){

		string sL0PktId = to!string(mChan["l0id"].as!short);
		string sDs = mChan["dataset"].as!string;

		// Do the things that are the same for all channel types
		JsonValue jvChan = parseJson(format!(`{"items":%d, "bytes":%d, "enc":"%s"}`)(
			mChan["items"].as!int, mChan["bytes"].as!short, mChan["enc"].as!string
		));

		// Handle sequence channels
		// TODO: Update DB so that vectors can be a sequence.  decode.d can handle
		//       this but as of right now (2025-03-19) the SQL DB cannot.
		if(mChan["isseq"].as!bool){
			if(mChan["seqref"].isNull) jvChan["seqref"] = null;
			else jvChan["seqref"] = [ mChan["seqref"].as!(string) ];  // <-- fake comp vector

			if(!mChan["seqdata"].isNull()){
				string[] pTmp = mChan["seqdata"].as!(string[]);
				if(pTmp.length > 0) jvChan["minval"] = [pTmp[0]];   // <-- fake comp vector
				if(pTmp.length > 1) jvChan["interval"] = [pTmp[1]];   // <-- fake comp vector
			}
		}
		else{
			// Will at least be a commutated channel, may be a subcom channel
			jvChan["bits"] = mChan["bits"].as!short;
			foreach(i, s; ["start", "pad", "padevery"]){
				if(!(mChan[s].isNull))
					jvChan[s] = mChan[s].as!(int[]);
			}
			
			//Is subcom?
			if(!mChan["subcom"].isNull()){
				jvChan["subid"] = mChan["subid"].as!(int[]);

				// Note on numids.  If numids == items, then we have to look up a
				// subid for each value instead of applying the same ID to all items.
				//
				// When the subcom ID is not the expected value, codec should emitt fill
				foreach(s; ["idstart","numids","idpad"])
					jvChan[s] = mChan[s].as!int;

				jvChan["idbits"]  = mChan["idbits"].as!short;
				jvChan["idenc"] = mChan["idenc"].as!string;
			}
		}

		// Now attach this channel to a variable
		string sParam = mChan["param"].as!string;
		string sUse = mChan["use"].as!string;
		enforce(
			_addVarChan(jvConf["datasets"][sDs], sParam, sUse, sL0PktId, jvChan),
			format!"Could not locate channels object for %s, %s, %s:%s"(
				sINST, sDs, sParam, sUse
		));

	}

	//return jvConf;

	// STAGE 3: Attach calibration data if this is quicklook.  Some calibrations
	//   reference a coordinate frame, which is attached to that variable's cal.
	// 
	//   Try for a model specific calibration if present, if not get a default
	//   version with model == null

	if(!bCalib)
		return jvConf;

	if(g_mDbToDasType.length == 0)
		_initValType();

	/* BUG TO FIX: ************************************************************

	The loop below is over paramters.  If there is more then one parameter with
	the same name in different datasets for the same instrument (which has 
	happened) the rest of this function will get confused.  To fix this the
	driving query below needs to be refactored. A moderatly tricky task that
	will take focus.  -- cwp 2025-07-13
	
	**************************************************************************/

	sQuery = format!(
		"select model, dataset, param, use, physdim, caltype, frame, compsys, dirs,"~
		"caldata::text[][] as caldata, array_length(dirs, 1) as ncomp, "~
		"units, semantic, extsrc, extdate, spkfrm, refbody, bodyfixed, "~
		"summary as fsummary, origin, surface "~
		"from cal_var_t left join cal_frame_t using(frame) where instrument = '%s'"
	)(sINST);
	if(sModel.length > 0)
		sQuery ~= format!" and ((model is null) or (model = '%s'))"(sModel);
	else
		sQuery ~= format!" and model is null";
	if(pParams.length > 0)
		sQuery ~= format!" and param in ('%s')\n"(pParams.join("', '"));
	sQuery ~= format!" and dataset in ('%s')\n"(pDs.join("', '")); 
	sQuery ~= " order by model nulls first, dataset, param;";

	QueryParams p;
	p.sqlCommand = sQuery;

	// Must query as strings in order to handle arrays of unknown dimensionality
	// (bummer), otherwise we have to cast the data as the right type in 
	// order to read it, but we don't know the type until we read it (catch22)

	debugf("Query: %s\n", sQuery);
	foreach(mCal; pConn.execParams(p).rangify()){
		// Get the value which will recive the
		string sDs =    mCal["dataset"].as!string;
		string sParam = mCal["param"].as!string;
		string sUse =   mCal["use"].as!string;
		bool   bNullModel = mCal["model"].isNull();
		
		JsonValue* pParam;
		if(sParam in jvConf["datasets"][sDs]["data"])
			pParam = &(jvConf["datasets"][sDs]["data"][sParam]);
		else if(sParam in jvConf["datasets"][sDs]["coords"])
			pParam = &(jvConf["datasets"][sDs]["coords"][sParam]);
		else
			enforce(false, format!"Parameter %s not present in dataset %s"(sParam, sDs));

		// Calibration can change the physical dimension
		(*pParam)["physDim"] = mCal["physdim"].as!string;

		// TODO: Calibration can also change the dataset axes!!!!
		//       Wow, that's a pain

		// Add properties for the calibration data source and when it was refereneced
		if(!mCal["extsrc"].isNull){

			if(!("properties" in (*pParam)))
				(*pParam)["properties"] = parseJson(`[]`);

			((*pParam)["properties"]).array ~= JsonValue([
				"name":"calDataSource", "value":mCal["extsrc"].as!string
			]);
		}
		if(!mCal["extdate"].isNull){

			if(!("properties" in (*pParam)))
				(*pParam)["properties"] = parseJson(`[]`);

			string sCalDate = mCal["extdate"].as!Date.toISOExtString();

			((*pParam)["properties"]).array ~= JsonValue([
				"name":"calDate", "type":"datetime", "value":sCalDate
			]);
		}

		// Get the cals map
		if(!("cals" in (*pParam))) 
			(*pParam)["cals"] = parseJson(`{}`);

		string sCalType = mCal["caltype"].as!string;
		string sSemantic = mCal["semantic"].as!string;
		(*pParam)["cals"][sUse] = [
			"units": mCal["units"].as!string, "semantic": sSemantic,  "calType": sCalType
		];

		JsonValue* pVarCal = &((*pParam)["cals"][sUse]);
		if(bNullModel)
			(*pVarCal)["calModel"] = null;
		else
			(*pVarCal)["calModel"] = mCal["model"].as!string;

		// Attach

		// Now create either a polynomial or map item for each component
		int nComps = mCal["ncomp"].isNull ? 1 : mCal["ncomp"].as!int;

		// Copy over the variable varType as a default
		(*pVarCal)["varType"] = (*pParam)["vars"][sUse]["varType"].str;

		// If this is a vector, we're going to need a component list
		if(!mCal["compsys"].isNull){
			infof("Vector cal");
			string sSystem = mCal["compsys"].as!string;

			// Ellipsoidal systems are measured on a body, so only positions may use them
			enforce(
				((sSystem != "detic") && (sSystem != "graphic")) || !mCal["origin"].isNull,
				format!(
					"%s/%s/%s: component system '%s' is only valid for a position, but "~
					"frame entry '%s' has no origin"
				)(sDs, sParam, sUse, sSystem, mCal["frame"].isNull ? "" : mCal["frame"].as!string)
			);

			(*pVarCal)["varType"] = "vector";
			(*pVarCal)["system"] = sSystem;

			JsonValue jvVarComps = parseJson(`[]`);
			int[] pDirs = mCal["dirs"].as!(int[]);
			foreach(i; 0..pDirs.length){
				jvVarComps.array ~= parseJson(format!`{"dir":%d,"name":"%s"}`(
					pDirs[i], stdAxisSymbol(mCal["compsys"].as!string, pDirs[i])
				));
			}
			(*pVarCal)["components"] = jvVarComps;
		}
		else{
			(*pVarCal)["varType"] = "scalar";
		}

		string[][] pCalData = mCal["caldata"].as!(string[][]);

		foreach(iComp; 0..nComps){
			// What to attach it to
			JsonValue* pCompCal;
			if(!mCal["compsys"].isNull)
				pCompCal = &((*pVarCal)["components"][iComp]);
			else
				pCompCal = &((*pParam)["cals"][sUse]);


			// Convert string calibration data into the right json type
			if(sCalType != "poly")
				(*pCompCal)["map"] = parseJson(`{}`);

			switch(sCalType){

			case "poly":   // Poly cals only work for real value outputs
				if(sSemantic != "real")
					enforce(false, format!(
						"Polynomial calibrations required real value outputs, not %s"
					)(sSemantic));
				(*pCompCal)["polynomial"] = pCalData[iComp].map!(s => to!double(s)).array;
				break; 

			case "map":   // map cals work for many types of outputs
				switch(sSemantic){
					case "real":
						(*pCompCal)["map"]["values"] = pCalData[iComp].map!(s => to!double(s)).array;
						break;
					case "integer":
						(*pCompCal)["map"]["values"] = pCalData[iComp].map!(s => to!int(s)).array;
						break;
					case "string":
						// First item is the value terminator,it must be one character long.
						enforce( (pCalData[iComp].length > 1) && (pCalData[iComp][0].length == 1), 
							"Value terminator not provided as a separate single string, single "~
							"character array before the map values"
						);
						(*pVarCal)["valTerm"] = pCalData[0][0];
						(*pCompCal)["map"]["values"] = pCalData[iComp][1..$];
						break;
						
					default:
						(*pCompCal)["map"]["values"] = pCalData[iComp];
				}
				(*pCompCal)["map"]["offset"] = 0;
				break;

			case "map_t": // A mapping too large to fit in a single column
				switch(sSemantic){
					case "real":{
						auto calMap = _getCalMap!double(pConn, pCalData[iComp][0], DENSE);
						(*pCompCal)["map"]["values"] = calMap.calib;
						(*pCompCal)["map"]["offset"] = calMap.offset;  // aka val of first index
					}
					break;

					case "integer":
					case "unit":{
						auto calMap = _getCalMap!int(pConn, pCalData[iComp][0], DENSE);
						(*pCompCal)["map"]["values"] = calMap.calib;
						(*pCompCal)["map"]["offset"] = calMap.offset;
					}
					break;

					default:{
						auto calMap = _getCalMap!string(pConn, pCalData[iComp][0], DENSE);
						(*pCompCal)["map"]["values"] = calMap.calib;
						(*pCompCal)["map"]["offset"] = calMap.offset;
					}
					break;
				}
				break;

			case "linerp_t": // Linear interpolations
			case "linerp":
				if(sSemantic != "real")
					enforce(false, format!(
						"Linear interpolations required real value outputs, not %s"
					)(sSemantic));

				if(sCalType == "linerp"){
					int[] pRaw;       pRaw.reserve = pCalData[iComp].length;
					double[] pCalib;  pCalib.reserve = pCalData[iComp].length;
					foreach(iSet; 0.. pRaw.length){
						string[] l = pCalData[iComp][iSet].split(":");
						pRaw[iSet] = to!int(l[0]);
						pCalib[iSet] = to!double(l[1]);
					}
					(*pCompCal)["map"]["values"] = pCalib;
					(*pCompCal)["map"]["indexes"] = pRaw;
				}
				else{
					auto calMap = _getCalMap!double(pConn, pCalData[iComp][0], SPARSE);
					(*pCompCal)["map"]["values"] = calMap.calib;
					(*pCompCal)["map"]["indexes"] = calMap.raw;  // aka val of first index
				}
				break;

			case "multipoly_t": // A twist on polynomials, where the coefficent set
			                  // is a function of data value index in the packet
			   if(sSemantic != "real"){
			   	enforce(false, format!(
			   		"Indexed polynomial coefficents must be real value outputs not %s",
			   	)(sSemantic));
			   }
			   
			   enforce(false, "Handling calibration type polyset_t is not yet implemented");
			   break;

			default:
				enforce(false, format!"Unknown calibration type: %s"(sCalType));
			}
		}

		// Frames bind per variable in das3 (on <ops kind="vector">), not per
		// dimension or stream, so two vars in one param may have different frames.
		// The frame definition rides in the variable's OPerationS set (<ops>) but
		// a summary sentence is produced here as well.
		if(!(mCal["frame"].isNull)){
			JsonValue jvFrame = JsonValue(["name":mCal["spkfrm"].as!string]);
			if(!mCal["bodyfixed"].isNull)
				jvFrame["bodyFixed"] = mCal["bodyfixed"].as!bool;
			if(!mCal["fsummary"].isNull)
				jvFrame["summary"] = mCal["fsummary"].as!string;
			if(!mCal["refbody"].isNull)
				jvFrame["refBody"] = mCal["refbody"].as!string;
			// A frame entry with an origin makes its vectors positions (das3
			// <ops kind="position">)
			if(!mCal["origin"].isNull)
				jvFrame["origin"] = mCal["origin"].as!string;
			if(!mCal["surface"].isNull)
				jvFrame["surface"] = mCal["surface"].as!string;
			(*pVarCal)["frame"] = jvFrame;
		}
	}

	return jvConf;
}

// Other builds for other codecs or for DasCodecs from other input data go here...

/* Plugin Decompression Config ******************************************** */

/++ Get configuration data for plugin decompression +/
JsonValue decompConfig(ref Connection pConn, const(ushort[]) pL0Id) 
{
	if(pL0Id.length == 0)
		return JsonValue();

	string sQuery = "select l0id, dcmp_iface, dcmp_plugin, dcmp_extra from pkt_type_t "~
		"where compressed and l0id in ("~ pL0Id.map!(n => to!string(n)).join(", ") ~")";

	QueryParams p;
	p.sqlCommand = sQuery;

	debugf("Query: %s\n", sQuery);
	JsonValue jvConf = parseJson(`{}`);
	foreach(mRow; pConn.execParams(p).rangify()){
		string sPktId = format!"x%03x"(mRow["l0id"].as!short);
		jvConf[sPktId] = parseJson(`{}`);

		jvConf[sPktId]["interface"] = mRow["dcmp_iface"].isNull() ? 
			null : mRow["dcmp_iface"].as!string;

		jvConf[sPktId]["plugin"] = mRow["dcmp_plugin"].isNull() ? 
			null : mRow["dcmp_plugin"].as!(string).replace("\\/","/");

		// The extra items are stored as a sub dictionary, but strings are
		// assumed for the values
		if(!mRow["dcmp_extra"].isNull){
			jvConf[sPktId]["extra"] = parseJson(`{}`);

			foreach(i, pSet; mRow["dcmp_extra"].as!(string[][]))
			{
				if(pSet.length != 3){
					warnf("Decomp Schema Error for PktID: %s", sPktId);
					continue;
				}
				jvConf[sPktId]["extra"][pSet[0]] = parseJson(
					format!(`{"type":"%s", "value":"%s"}`)(
						pSet[1], pSet[2].replace("\\/", "/")
					)
				);
			}
		}
	}
	return jvConf;
}

/* Unsegmentation config ************************************************** */

JsonValue unsegConfig(ref Connection pConn, const(ushort[]) pL0Id)
{
	string sQuery = 
"select\n"~
"   convention, base, l0id, segments, max_bytes\n"~
"from\n"~
"   pkt_type_t left join pkt_base_t using (convention)\n"~
"where\n"~
"   segments = 0 or segments > 1 and l0id in (\n"~
"      " ~ pL0Id.map!(n => to!string(n)).join(", ") ~ "\n"~
");";

	QueryParams p;
	p.sqlCommand = sQuery;

	debugf("Query: %s\n", sQuery);
	JsonValue jvConf = parseJson(`{}`);
	foreach(mRow; pConn.execParams(p).rangify()){
		string sPktId = format!"x%03x"(mRow["l0id"].as!short);
		jvConf[sPktId] = parseJson(`{}`);

		jvConf[sPktId]["segments"] = mRow["segments"].as!short;
		jvConf[sPktId]["max_bytes_ea"] = mRow["max_bytes"].as!int;
		jvConf[sPktId]["convention"] = mRow["convention"].as!string;
		jvConf[sPktId]["base"] = mRow["base"].as!string;
	}
	return jvConf;
}