#!/usr/bin/env dub
/+ dub.sdl:
   name "dastlm_l1db_monitor"
   dependency "dpq2" version="*" path="../deps/dpq2"
   dependency "dastelem" version="*" path="../"
+/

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

import std.algorithm: canFind, count, map, maxElement;
import std.array:     array;
import std.conv:      to;
import std.datetime:  DateTime;
import std.json:      JSONValue, parseJSON;
import std.range:     ElementType, isInputRange, tee;
import std.process:   environment;
import std.stdio:     File, stderr, stdout, write, writeln, writef;
import std.string:    format, indexOf, join, toLower, toUpper;

import das3.log:      loglevel, infof, errorf, debugf;
import das3.time:     DasTime;
import das3.units:    UNIT_TT2000;
import das3.producer: getCmdOpts;

import dastelem.dbase:   as, rangify, Answer, Connection, QueryParams,
                         PktSrcId, lv0DbReader;

import dastelem.config:  decompConfig, unsegConfig, codecConfig;
import dastelem.decomp:  Plugin, plugDecomp, loadPlugins;
import dastelem.unseg:  unsegment;

import dastelem.monitor: limitMonitor, eventAccum, eventWriter;

alias JsonValue = JSONValue;
alias parseJson = parseJSON; 

// This list of properties comes up all the time, def one to avoid typos.
enum ALARM_PROPS = "'warnMin','nominalMin','nominalMax','warnMax'";

/* ************************************************************************ */

int main(string[] aArgs)
{
	string sProg = "dastlm_l1db_monitor";
	string sLevel = "info";
	bool bListAsm = false;
	bool bRealTime = false;
	bool bWait     = false;
	bool bInstModel;
	// string sOutDir = ".";
	bool bPrnConf = false;
	string sDbConn = "postgresql://tlm_ro@localhost/dastelem";
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getCmdOpts(aArgs,
		sProg,  // prog name
		"Monitor for out-of-range telemetry and write HTML pages",
		sProg ~ " [options] ASM BEGIN END ", // usage

		// Description
		sProg ~ " listens for packets with defined red/yellow limits and 
		outputs HTML alarm state pages.  By default all calibrated and
		uncalibrated parameters with properties warnMin, nominalMin, 
		nominalMax and warnMax are monitored for a single hardware 
		assembly.  The default monitor state can be altered by changing 
		entries in the table monitor_t. The positional command parameters
		are:\v
		\v
		\fASM - The instrument assembly to monitor\v
		\v
		\fBEGIN - Begin time to monitor, can use 'now' as a time value.\v
		\v
		\fEND - The ending time to monitor, can use 'forever' as a time value.\v
		\v
		For BEGIN and END time values should be in ISO-8601 day of month
		format unless the special strings `now` or `forever` are used.
		",

		// Footer
		"ENVIRONMENT\v
		DASTELEM - Sets default PostgreSQL connection string, may still be
		overridden using the -d option.\v
		\v
		EXAMPLES\v
		Display all assemblies that can be monitored for limit violations:\v
		\v
		\f"~sProg~" -L\v
		\v
		Look for limit violations of assembly MEB1 in a past time range:\v
		\v
		\f"~sProg~" MEB1 2024-07-01 2024-08-01\v
		\v
		Start a real time watch of assembly SV2 that runs indefinitly:\v
		\v
		\f"~sProg~" -w SV2 now forever > limit_check.csv\v
		\v
		Ignore assembly membership and find violations for the MAG EM2 model:\v
		\v
		\f"~sProg~" -I MAG/EM2 2024-07-01 2024-08-01\v
		\v
		Ignore assembly membership and find violations a single dataset only:\v
		\v
		\f"~sProg~" -I CDPU/FM1/LVPS 2024-07-01 2024-08-01\v
		\v
		AUTHOR\v
		Chris Piker <chris-piker@uiowa.edu>\v", // footer

		// arguments
		"level|l",
		"The console logging level, one of debug, info, warning, error.
		Defaults to info.", &sLevel,

		"database|d",
		"A postgres connection string.  Defaults to \""~sDbConn~"\"",
		&sDbConn,

		/*
		"out-dir|o",
		"Instead of writing output to the current directory, write to 
		the given directory instead, which will be created if it does
		not exist", &sOutDir,
		*/

		"config",
		"A debug option.  Don't actually output any data, just print the 
		decompression and codec configurations that would have been used for
		packet translation.",
		&bPrnConf,

		"wait|w",
		"Instead of closing the output after a single query, continue to wait
		for new data within the given range.", &bWait,

		"realtime|r",
		"Instead of outputing data as fast as possible, rate limit packets
		so that they output no faster then they would have been collected",
		&bRealTime,

		"list|L",
		"Ignore all positional command arguments and just print a list of
		available assemblies to monitor.  Note that if none of the required
		metadata parameters nominal min/max, warn min/max are present the
		list will return empty.", &bListAsm,

		"inst|I",
		"Ignore assembly information and just check a single instrument instance.
		When this is given the ASM should instead be INST/MODEL, see example
		below.", &bInstModel
	)) return 13;

	loglevel(sLevel);

	infof("Connecting to %s", sDbConn);
	Connection conn = new Connection(sDbConn);
	scope(exit) destroy(conn);

	if(bListAsm)
		return listMonitorables(conn);


	// All other operations require an assembly name
	if(aArgs.length < 4){
		stderr.write(
			"Usage: "~sProg~" [options] ASSEMBLY BEGIN END.  Use '-h' for help.\n"
		);
		return 3;
	}

	string sAsm = aArgs[1];
	string sBeg = aArgs[2];
	string sEnd = aArgs[3];
	if(sEnd.toLower() == "forever"){
		sEnd = "2100-01-01";
		bWait = true;
	}

	// Get a summary of all the configuration we will need to monitor 
	// these parameters
	AsmInfo assembly = bInstModel ? AsmInfo(conn, sAsm) : AsmInfo(conn, sAsm, sBeg, sEnd);

	if(!assembly.bValid) return 3;

	// Get the list of L0 IDs that we'll need to monitor
	if(assembly.pSrcs.length == 0){
		errorf("No monitorable L0 packet IDs found.");
		return 4;
	}
	
	//writeln( "Will monitor IDs:");
	//writeln( pId.map!(u => format!"x%03X"(u)).join(", ") );

	// Load the decompression and unsegmentation configuration files
	JsonValue jvDcmpConf = decompConfig(conn, assembly.allIds());
	JsonValue jvUsegConf = unsegConfig(conn, assembly.allIds());

	// Figure out which codec configs to load, there is one each for 
	// instrument,model pair
	JsonValue jvInstCodecs = parseJson(`{}`);

	foreach(ref InstInfo inst; assembly.pInst){

		infof("Defining codec for: %s-%s  %s\n      Params: %s\n      Packets: %s",
			inst.sName, inst.sModel, inst.pDs.join(", "), inst.pParam.join(", "),
			inst.pId.map!(u => format!"x%03X"(u)).join(", ")
		);

		string sKey = format!"%s_%s"(inst.sName, inst.sModel);

		jvInstCodecs.object[sKey] = codecConfig(
			conn, inst.sName, inst.sModel, inst.pId, inst.pDs, inst.pParam, true
		);
	}

	if(bPrnConf){
		JsonValue jv = parseJson(`{}`);
		jv["codecs"] = jvInstCodecs;
		jv["decomp"] = jvDcmpConf;
		jv["unseg"] = jvUsegConf;
		stdout.write(jv.toPrettyString());
		stdout.write("\n");
		return 0;
	}

	// Load plugins, this doesn't throw, but does generate extra properties
	Plugin[] plugins = loadPlugins(jvDcmpConf);

	long ttBeg = DasTime(sBeg).toTt2k();
	long ttEnd = DasTime(sEnd).toTt2k();

	File fileOut = stdout;

	// Just tell the dbWriter the sets of:
	//   (inst,model,l0ID) to read 

	// Main processing loop:
	// dbReader -> decomp -> unsegment -> Monitor -> eventWrite 
	//
	// textEventWriter() logs to a given file
	// statusPage() continuously updates HTML pages
	
	size_t uPkts = 0;
	size_t uRngEvents = 0;
	try{
		uRngEvents = 
			lv0DbReader(conn, assembly.pSrcs, ttBeg, ttEnd, bWait, bRealTime)
			.plugDecomp(plugins)
			.tee!( _ => uPkts++)
			.unsegment(jvUsegConf)	
			.limitMonitor(jvInstCodecs)
			.eventAccum()
			//.statusPage()
			.eventWriter(stdout)
			.count();
	}
	catch(Exception ex){
		errorf(ex.toString() /* ex.msg */);
		return 13;
	}
	
	if(uRngEvents == 0){
		stderr.writeln(format!"No out of range regions in %d packets"(uPkts));
		return 0;
	}
	else{
		stderr.writeln(format!"%d out of range regions in %d packets"(uRngEvents/2, uPkts));
		return 3;
	}
}

/* ************************************************************************* */
/* Small helpers */

// Avoid typing debugf over and over again
QueryParams query(alias fmt, Args...)(Args args){
	string sQuery = format!(fmt, Args)(args);
	QueryParams p; 
	p.sqlCommand = sQuery;
	debugf("\n%s",sQuery);
	return p;
}

// To protect the DB (even though we are using a read-only account) 
// Checks for valid ASCII DB item names.  Allows special chars: ",-./:_"
bool checkName(string sName){
	foreach(c; sName){
		if(
			(c < 44)||         // ',' or lower
			((c>58)&&(c<65))|| // The chars: ;<=>?@
			((c>90)&&(c<95))|| // The chars: []\^
			(c == 96)||        // '`'
			(c > 122)          // '{' or higher 
		)
			return false;
	}
	return true;
}

/* ************************************************************************* */
/* Determining what to read from just an assembly name */

struct InstInfo{
	string sName;    // The instrument type to monitor
	string sModel;   // The specific model of the instrument to monitor
	ushort[] pId;    // The Level 0 IDs to monitor
	string[] pDs;    // The datasets to monitor
	string[] pParam; // The params in the dataset to monitor (data only)
	                 // coords are automatic

	this(string instrument, string model){
		this.sName = instrument;
		this.sModel = model;
	}

	void addId(ushort uIdL0){
		if(!this.pId.canFind(uIdL0))
			this.pId ~= [uIdL0];
	}

	void addDs(string sDs){
		if(!this.pDs.canFind(sDs))
			this.pDs ~= [sDs];
	}

	void addParam(string sParam){
		if(!pParam.canFind(sParam))
			this.pParam ~= [sParam];
	}
}

struct AsmInfo{
	string sName;
	string sInfo;
	bool bValid;
	DasTime dtBeg;
	DasTime dtEnd;
	PktSrcId[] pSrcs;  // All models + packet IDs for all datasets
	InstInfo[] pInst;  // Info needed for all codec sets

	private void _addSrc(char[3] model, ushort uIdL0){
		PktSrcId src;
		src.model = model;
		src.pktId = uIdL0;
		if(!this.pSrcs.canFind(src))
			this.pSrcs ~= [src];
	}

	private char[3] _str2Model(string sModel){
		char[3] token = '\0';
		foreach(i; 0 .. sModel.length)
			token[i] = sModel[i];
		return token;
	}

	public ushort[] allIds() const {
		ushort[] pIds;
		pIds.length = pSrcs.length;
		foreach(i; 0 .. pSrcs.length )
			pIds[i] = pSrcs[i].pktId;
		
		return pIds;
	}

	/* ********************************************************************** */
	/* Whole assembly version */

	this(ref Connection conn, string sAsm, string sBeg, string sEnd){
		
		bValid = false; 
		this.sName = sAsm.toLower();
	
		if(! checkName(sAsm)){
			errorf("Invalid characters found in assembly name: \"%s\"!", sAsm);
			return;
		}
		QueryParams q = query!("select assembly,notes from asm_t where assembly = '%s';")(sAsm);
		immutable Answer mTbl = conn.execParams(q);
	
		if(mTbl.length != 1){
			errorf("Assembly '%s' not found in the database", sAsm);
			return;
		}
	
		this.sInfo = mTbl[0]["notes"].isNull() ? "" : mTbl[0]["notes"].as!string;
	
		// Now see if it has any members in the given time range
		try{
			this.dtBeg = DasTime(sBeg);
			this.dtEnd = DasTime( (sEnd == "forever") ? "2093-07-10" : sEnd);
		}
		catch(Exception ex){
			errorf(ex.msg);
			return;
		}
	
		q = query!(
			"select count(*) from asm_member_t where assembly = '%s' and "~
			"ttbeg < to_tt2k('%s') and ttend > to_tt2k('%s');"
		)(this.sName, this.dtEnd.isoc(0), this.dtBeg.isoc(0));
	
		immutable Answer mTbl2 = conn.execParams(q);	
		if(mTbl2[0]["count"].as!long > 0)
			this.bValid = true;
		else
			errorf("Assembly '%s' has no instruments between %s and %s",
				this.sName, this.dtBeg.isoc(0), this.dtEnd.isoc(0)			
			);
	
		// Now load up the list of all IDs and the per/instrument codec items
		
		// For each instrument model, see which params have alarm settings and
		// from the params, which L0 IDs we needed to read.

		q = query!(
			"select distinct instrument,model from asm_member_t where assembly = "~
			"'%s' and ttbeg < to_tt2k('%s') and ttend > to_tt2k('%s');"
		)(this.sName, this.dtEnd.isoc(0), this.dtBeg.isoc(0)); 

		// Loop over model in the assembly...
		foreach(row; conn.execParams(q).rangify()){
	
			string sInst = row[0].as!string;
			string sModel = row[1].as!string;
			InstInfo inst = InstInfo(sInst, sModel);

			// Add in the Level 0 IDs, to both the instrument and the assembly
			// Add the datasets and params to the instrument item only
			QueryParams qSub = query!(
"with t as (
  (
    select distinct param from cal_dim_prop_t where
      pname in ("~ALARM_PROPS~") and 
      instrument = '%s' and (model is null or model = '%s')
  ) union (
    select distinct param from ds_dim_prop_t where
      pname in ("~ALARM_PROPS~") and 
      instrument = '%s'
  )
)
select distinct dataset, param, l0id from ds_var_chan_t 
  where instrument = '%s' and param in (select * from t)
  order by dataset,l0id,param
;"		
			)(sInst, sModel, sInst, sInst);

			size_t uParamsWithLimits = 0;
			foreach(subRow; conn.execParams(qSub).rangify()){
				ushort uId = subRow["l0id"].as!ushort;
				string sDs = subRow["dataset"].as!string;
				string sParam = subRow["param"].as!string;
				_addSrc(_str2Model(sModel), uId);
				inst.addId(uId);
				inst.addDs(sDs);
				inst.addParam(sParam);
				++uParamsWithLimits;
			}

			if(uParamsWithLimits > 0)
				this.pInst ~= [inst];
		}
	}

	/* ***************************************************************************** */
	/* Specific version */

	this(ref Connection conn, string sInstModel  /* <-- can include DS too! */ )
	{
		ptrdiff_t i = sInstModel.indexOf('/');
		if((i < 1)||(i == (sInstModel.length - 1))){
			errorf("Invalid instrument and model: '%s'. Provide the instrument and"~
				    " model in the for: 'INST/MODEL'", sInstModel);
			bValid = false; 
			return;
		}

		string sInst = sInstModel[0..i].toUpper();
		string sModel = sInstModel[i+1..$];
		string sDs = "";

		// See if dataset follows the model
		i = sModel.indexOf('/');
		if((i > 0)&&(i < (sModel.length - 1))){
			sDs = sModel[i+1..$];
			sModel = sModel[0..i];  // order is important
		}

		sModel = sModel.toLower();

		if(! checkName(sInst) || ! checkName(sModel) || ! checkName(sModel) ){
			errorf("Invalid characters found in instrument and/or model: \"%s\"!", sInstModel);
			return;
		}

		QueryParams qExists = query!(
			"select count(*) from inst_model_t where instrument = '%s' and model = '%s';"
		)(sInst, sModel);

		immutable Answer mTbl = conn.execParams(qExists);
		if(mTbl[0]["count"].as!long == 1){
			bValid = true;
		}
		else {
			errorf("Invalid instrument/model specification.");
			return;
		}

		// Single instrument assmebly covering a huge time range
		if(sDs.length){
			this.sName = format!("%s/%s/%s")(sInst, sModel, sDs);
			this.sInfo = "Single instrument, single dataset";
		}
		else{
			this.sInfo = "Single instrument";
			this.sName = format!("%s/%s")(sInst, sModel);
		}

		this.dtBeg = DasTime(1970, 1, 1);
		this.dtEnd = DasTime(2100, 1, 1);

		// Add in the Level 0 IDs, to both the instrument and the assembly
		// Add the datasets and params to the instrument item only
		QueryParams qParams;

		if(sDs.length > 0){
			 qParams = query!(
"with t as (
  (
    select distinct param from cal_dim_prop_t where
      pname in ("~ALARM_PROPS~") and 
      instrument = '%s' and (model is null or model = '%s') and dataset = '%s'
  ) union (
    select distinct param from ds_dim_prop_t where
      pname in ("~ALARM_PROPS~") and 
      instrument = '%s' and dataset = '%s'
  )
)
select distinct dataset, param, l0id from ds_var_chan_t 
  where instrument = '%s' and param in (select * from t) and dataset = '%s'
  order by dataset,l0id,param
;"		
			)(sInst, sModel, sDs, sInst, sDs, sInst, sDs);
		}
		else{
			 qParams = query!(
"with t as (
  (
    select distinct param from cal_dim_prop_t where
      pname in ("~ALARM_PROPS~") and 
      instrument = '%s' and (model is null or model = '%s')
  ) union (
    select distinct param from ds_dim_prop_t where
      pname in ("~ALARM_PROPS~") and 
      instrument = '%s'
  )
)
select distinct dataset, param, l0id from ds_var_chan_t 
  where instrument = '%s' and param in (select * from t)
  order by dataset,l0id,param
;"		
			)(sInst, sModel, sInst, sInst);
		}

		InstInfo inst = InstInfo(sInst, sModel);

		size_t uParamsWithLimits = 0;
		foreach(subRow; conn.execParams(qParams).rangify()){
			ushort uId = subRow["l0id"].as!ushort;
			string sLoopDs = subRow["dataset"].as!string;
			string sParam = subRow["param"].as!string;
			_addSrc(_str2Model(sModel), uId);
			inst.addId(uId);
			inst.addDs(sLoopDs);
			inst.addParam(sParam);
			++uParamsWithLimits;
		}

		if(uParamsWithLimits > 0)
			this.pInst ~= [inst];
	}
}

/* ************************************************************************* */

string[] _getTblsToMonitor(ref Connection conn, string sInst, string sModel)
{
	QueryParams q = query!(
"with t as (
  (
    select distinct param from cal_dim_prop_t where
      pname in ("~ALARM_PROPS~") and 
      instrument = '%s' and (model is null or model = '%s')
  ) union (
    select distinct param from ds_dim_prop_t where
      pname in ("~ALARM_PROPS~") and 
      instrument = '%s'
  )
)
select distinct l0table(l0id, '%s') as tbl from ds_var_chan_t where 
  instrument = '%s' and param in (select * from t) order by tbl
;"		
	)(sInst, sModel, sInst, sModel, sInst);

	return conn.execParams(q).rangify().map!(r => r[0].as!string).array;
}

int listMonitorables(ref Connection conn){
	
	QueryParams q = query!(
"with t as (
  (select instrument, count(distinct param) as alarms from cal_dim_prop_t 
    where pname in ("~ALARM_PROPS~") group by instrument
  )
  union
  (select instrument, count(distinct param) as alarms from ds_dim_prop_t
    where pname in ("~ALARM_PROPS~") group by instrument
  )
) 
select t.instrument, sum(alarms) from t group by instrument order by instrument;"
	);
	string[] pInsts;
	int[string] mAlarms;
	foreach(row; conn.execParams(q).rangify()){
		pInsts ~= [row[0].as!string];
		mAlarms[pInsts[$-1]] = to!int(row[1].as!string);
	}

	if(pInsts.length == 0){
		infof(
			"No instrument datasets have warning and error limits defined "~
			"in either cal_dim_prop_t or ds_dim_prop_t. Update parameter "~
			"limits metadata in order to trigger monitoring."
		);
		return 1;
	}

	// Okay get the assemblies that contain this instrument, not that
	// this is likely too many assemblies as the model number is not 
	// being considered at this point.
	q = query!(
"with t as (
  select assembly,from_tt2k(min(ttbeg)) as utc_begin 
  from asm_member_t where instrument in ('%s') group by assembly
) 
select t.assembly, t.utc_begin, notes 
from t left join asm_t using (assembly) order by utc_begin;"
	)(pInsts.join("','"));

	size_t uMaxInst = pInsts.map!(a => a.length).maxElement;
	string sFmt = format!(
		"   %%-%us  FROM: %%s to %%s  MON_PARAMS: %%2d  SOURCE: %%s\n"
	)(uMaxInst+4);

	// Loop over all the assemblies and print summaries on 
	// which models can be monitored
	foreach(row; conn.execParams(q).rangify()){

		writef("ASSEMBLY: %s \"%s\" contains... \n",
			row["assembly"].as!string, row["notes"].as!string
		);
		//writeln(format!"   Monitorable instruments from %s:"(
		//	row["assembly"].as!string
		//));
		//writeln("   Instrument | Model | Associate  | Dissociate");
		//writeln("   -----------+-------+------------+-----------");

		QueryParams qSub = query!(
"select 
  instrument,model,from_tt2k(ttbeg) as associate,from_tt2k(ttend) as dissociate
from 
  asm_member_t where assembly = '%s' and instrument in ('%s')
order by
  instrument;"
)(row["assembly"].as!string, pInsts.join("','"));

		foreach(subRow; conn.execParams(qSub).rangify()){

			DateTime dt = subRow["associate"].as!DateTime;
			string sAsc = format!"%04d-%02d-%02d"(dt.year,dt.month,dt.day);
			dt = subRow["dissociate"].as!DateTime;
			string sDis = format!"%04d-%02d-%02d"(dt.year,dt.month,dt.day);

			string sInst = subRow["instrument"].as!string;
			string sModel = subRow["model"].as!string;

			// Now dig out the L0IDs that match this instrument and model
			// combine this to denote the tables to watch
			string[] pTbls = _getTblsToMonitor(conn, sInst, sModel);
			string sTbls = pTbls.join(", ");

			string sMember = format!"%s,%s"(sInst, sModel);
			writef(sFmt, sMember, sAsc, sDis, mAlarms[sInst], sTbls);
		}

		writef("\n");
	}

	write("Only parameters with one or more of the properties: "~
		"warnMin, nominalMin, nominalMax, or warnMax are monitored.\n"~
		"To monitor an instrument parameter, define one or more of "~
		"these properties in either ds_dim_prop_t or cal_dim_prop_t.\n"
	);

	return 0;
}

