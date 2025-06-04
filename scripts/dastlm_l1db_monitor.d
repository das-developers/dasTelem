#!/usr/bin/env dub
/+ dub.sdl:
   name "dastlm_l1db_monitor"
   dependency "dpq2" version="*" path="../../dpq2"
   dependency "dastelem" version="*" path="../"
+/

import std.algorithm: canFind, map, maxElement;
import std.array:     array;
import std.conv:      to;
import std.datetime:  DateTime;
import std.process:   environment;
import std.stdio:     stderr, write, writeln, writef;
import std.string:    format, join, toLower;

import das2.log:      loglevel, infof, errorf, debugf;
import das2.time:     DasTime;
import das2.units:    UNIT_TT2000;
import das2.producer: getCmdOpts;

import dastelem.dbase:  as, rangify, Answer, Connection, QueryParams;
import dastelem.config: decompConfig, unsegConfig, codecConfig;

// This list of properties comes up all the time, def one to avoid typos.
enum ALARM_PROPS = "'warnMin','nominalMin','nominalMax','warnMax'";

/* ************************************************************************ */

int main(string[] aArgs)
{
	string sProg = "dastlm_l1db_monitor";
	string sLevel = "warning";
	bool bListAsm = false;
	string sOutDir = ".";
	bool bPrnConf = false;
	string sDbConn = "postgresql://tlm_ro@localhost/dastelem";
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getCmdOpts(aArgs,
		sProg,  // prog name
		"Monitor for out-of-range telemetry and write HTML pages",
		sProg ~ " [options] ASM BEGIN END", // usage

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

		"ENVIRONMENT\v
		DASTELEM - Sets default PostgreSQL connection string, may still be
		overridden using the -d option.\v
		\v
		AUTHOR\v
		Chris Piker <chris-piker@uiowa.edu>", // footer

		// arguments
		"level|l",
		"The console logging level, one of debug, info, warning, error.
		Defaults to info.", &sLevel,

		"database|d",
		"A postgres connection string.  Defaults to \""~sDbConn~"\"",
		&sDbConn,

		"out-dir|o",
		"Instead of writing output to the current directory, write to 
		the given directory instead, which will be created if it does
		not exist", &sOutDir,

		"config",
		"A debug option.  Don't actually output any data, just print the 
		decompression and codec configurations that would have been used for
		packet translation.",
		&bPrnConf,

		"list|L",
		"Ignore all positional command arguments and just print a list of
		available assemblies to monitor.  Note that if none of the required
		metadata parameters nominal min/max, warn min/max are present the
		list will return empty.", &bListAsm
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

	// Get a summary of all the configuration we will need to monitor 
	// these parameters
	AsmInfo assembly = AsmInfo(conn, aArgs[1], aArgs[2], aArgs[3]);
	if(!assembly.valid) return 3;

	// Get the list of L0 IDs that we'll need to monitor
	if(assembly.aIds.length == 0){
		errorf("No monitorable L0 packet IDs found.");
		return 4;
	}
	
	//writeln( "Will monitor IDs:");
	//writeln( pIds.map!(u => format!"x%03X"(u)).join(", ") );

	// Load the decompression and unsegmentation configuration files
	JsonValue jvDcmpConf = decompConf(conn, assembly.aIds);
	JsonValue jvUsegConf = unsegConfig(conn, assembly.aIds);

	// Figure out which codec configs to load, there is one each for
	// 


	return 0;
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

struct AsmInfo{
	string name;
	string info;
	bool valid = false;
	DasTime beg;
	DasTime end;
	ushort[] aIds;         // All IDs for alls datasets
	InstInfo[] aCodecInfo; // Info needed for all codec sets

	this(ref Connection conn, string sAsm, string sBeg, string sEnd){
		
		this.name = sAsm.toLower();
	
		if(! checkName(sAsm)){
			errorf("Invalid characters found in assembly name: \"%s\"!", sAsm);
			return assembly;
		}
		QueryParams q = query!("select assembly,notes from asm_t where assembly = '%s';")(sAsm);
		immutable Answer mTbl = conn.execParams(q);
	
		if(mTbl.length != 1){
			errorf("Assembly '%s' not found in the database", sAsm);
			return;
		}
	
		this.info = mTbl[0]["notes"].isNull() ? "" : mTbl[0]["notes"].as!string;
	
		// Now see if it has any members in the given time range
		try{
			this.beg = DasTime(sBeg);
			this.end = DasTime( (sEnd == "forever") ? "2093-07-10" : sEnd);
		}
		catch(Exception ex){
			errorf(ex.msg);
			return;
		}
	
		q = query!(
			"select count(*) from asm_member_t where assembly = '%s' and "~
			"ttbeg < to_tt2k('%s') and ttend > to_tt2k('%s');"
		)(this.name, this.end.isoc(0), assembly.beg.isoc(0));
	
		immutable Answer mTbl2 = conn.execParams(q);	
		if(mTbl2[0]["count"].as!long > 0)
			this.valid = true;
		else
			errorf("Assmebly '%s' has no instruments between %s and %s",
				this.name, this.beg.isoc(0), this.end.isoc(0)			
			);
	
		// Now load up the list of all IDs and the per/instrument codec items
		
		// For each instrument model, see which params have alarm settings and
		// from the params, which L0 IDs we needed to read.

		q = query!(
			"select distinct instrument,model from asm_member_t where assembly = "~
			"'%s' and ttbeg < to_tt2k('%s') and ttend > to_tt2k('%s');"
		)(assembly.name, assembly.end.isoc(0), assembly.beg.isoc(0)); 

		// Loop over instrument models...
		foreach(row; conn.execParams(q).rangify()){

			string sInst = row[0].as!string;
			string sModel = row[1].as!string;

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
select distinct l0id as tbl from ds_var_chan_t where 
  instrument = '%s' and param in (select * from t) order by tbl
;"		
			)(sInst, sModel, sInst, sInst);

			// Add in unique IDs to both the global list and the instrument list
			foreach(subRow; conn.execParams(qSub).rangify()){
				ushort uId = subRow[0].as!ushort;
				if(! pIds.canFind(uId))
					pIds ~= [uId];
			}

		}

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

