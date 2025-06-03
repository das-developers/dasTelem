#!/usr/bin/env dub
/+ dub.sdl:
   name "dastlm_l1db_monitor"
   dependency "dpq2" version="*" path="../../dpq2"
   dependency "dastelem" version="*" path="../"
+/

import std.algorithm: map, maxElement;
import std.array:     array;
import std.conv:      to;
import std.datetime:  DateTime;
import std.process:   environment;
import std.stdio:     stderr, write, writeln, writef;
import std.string:    format, join;

import das2.log:      loglevel, infof, errorf, debugf;
import das2.time:     DasTime;
import das2.units:    UNIT_TT2000;
import das2.producer:  getCmdOpts;

import dastelem.dbase: as, rangify, Answer, Connection,
                       QueryParams;

/* ************************************************************************ */

int main(string[] aArgs)
{
	string sProg = "dastlm_l1db_monitor";
	string sLevel = "warning";
	bool bListAsm = false;
	string sOutDir = ".";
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

	// Used args have been removed by getCmdOpts
	if(aArgs.length < 3){
		stderr.write(
			"Usage: "~sProg~" [options] ASSEMBLY BEGIN END.  Use '-h' for help.\n"
		);
		return 3;
	}

	// Get the assembly members that actual have something to monitor



	return 0;
}

/* ************************************************************************* */

string[] _getTblsToMonitor(ref Connection conn, string sInst, string sModel)
{

	string sQuery = format!(
"with t as (
  (
    select distinct param from cal_dim_prop_t where
      pname in ('warnMin','nominalMin','nominalMax','warnMax') and 
      instrument = '%s' and (model is null or model = '%s')
  ) union (
    select distinct param from ds_dim_prop_t where
      pname in ('warnMin','nominalMin','nominalMax','warnMax') and 
      instrument = '%s'
  )
)
select distinct l0table(l0id, '%s') as tbl from ds_var_chan_t where 
  instrument = '%s' and param in (select * from t) order by tbl
;")(sInst, sModel, sInst, sModel, sInst);

	QueryParams p; p.sqlCommand = sQuery;
	debugf("\n%s",sQuery);

	return conn.execParams(p).rangify().map!(r => r[0].as!string).array;
}


int listMonitorables(ref Connection conn){
	
	string sQuery = 
"with t as (
  (select instrument, count(distinct param) as alarms from cal_dim_prop_t 
    where pname in ('warnMin','nominalMin','nominalMax','warnMax')
    group by instrument
  )
  union
  (select instrument, count(distinct param) as alarms from ds_dim_prop_t
    where pname in ('warnMin','nominalMin','nominalMax','warnMax')
    group by instrument
  )
) 
select t.instrument, sum(alarms) from t group by instrument order by instrument;";
	
	debugf("\n%s", sQuery);

	QueryParams p; p.sqlCommand = sQuery;
	string[] pInsts;
	int[string] mAlarms;
	foreach(row; conn.execParams(p).rangify()){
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
	sQuery = format!(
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

	debugf("\n%s", sQuery);

	// Loop over all the assemblies and print summaries on 
	// which models can be monitored
	p.sqlCommand = sQuery;
	foreach(row; conn.execParams(p).rangify()){

		writef("ASSEMBLY: %s \"%s\" contains... \n",
			row["assembly"].as!string, row["notes"].as!string
		);
		//writeln(format!"   Monitorable instruments from %s:"(
		//	row["assembly"].as!string
		//));
		//writeln("   Instrument | Model | Associate  | Dissociate");
		//writeln("   -----------+-------+------------+-----------");

		string sSubQuery = format!(
"select 
  instrument,model,from_tt2k(ttbeg) as associate,from_tt2k(ttend) as dissociate
from 
  asm_member_t where assembly = '%s' and instrument in ('%s')
order by
  instrument;"
)(row["assembly"].as!string, pInsts.join("','"));

		debugf("\n%s", sQuery);
		QueryParams subP; subP.sqlCommand = sSubQuery;

		foreach(subRow; conn.execParams(subP).rangify()){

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

