#!/usr/bin/env dub
/+ dub.sdl:
   name "dastlm_l0db_meta"
   dependency "dpq2" version="*" path="../../dpq2"
   dependency "dastelem" version="*" path="../"
+/

import das2.log:      loglevel, infof, errorf, debugf;
import das2.time:     DasTime;
import das2.units:    UNIT_TT2000;
import das2.producer:  getCmdOpts;

/* ************************************************************************ */

int main(string[] aArgs)
{
	string sProg = "dastlm_l1db_monitor";
	string sLevel;
	string sOutPath;
	string sDbConn = "postgresql://tlm_ro@localhost/dastelem";
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getCmdOpts(aArgs,
		sProg,  // prog name
		"Monitor for out-of-range telemetry and write HTML pages",
		"tis_l0db_monitor [options] ASM BEGIN END", // usage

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

	return 0;
}

int listMonitorables(conn){
	
	string sQuery = 
"with t as (
  (select instrument from cal_dim_prop_t where pname in (
    'warnMin','nominalMin','nominalMax','warnMax')
  )
  union
  (select instrument from ds_dim_prop_t where pname in (
    'warnMin','nominalMin','nominalMax','warnMax')
  )
) 
select distinct t.instrument from t order by instrument;";
	
	debugf("QUERY: %s", sQuery);

	QueryParams p; p.sqlCmmand = sQuery;
	string[] pInsts = conn.execParams(p).rangify().map!(row => row[1].as!string).array;

	if(pInsts.length == 0){
		infof(
			"No instrument datasets have warning and error limits defined "~
			"in either cal_dim_prop_t or ds_dim_prop_t. Update parameter "~
			"limits metadata in order to trigger monitoring."
		);
		return 0;
	}

}

