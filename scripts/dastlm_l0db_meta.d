#!/usr/bin/env dub
/+ dub.sdl:
   name "dastlm_l0db_meta"
   dependency "dpq2" version="*" path="../../dpq2"
   dependency "das2" version="*" path="../../das2D"
   dependency "dastelem" version="*" path="../"
   subConfiguration "dpq2" "static"
   subConfiguration "das2" "spice"
+/

import std.format: format;
import std.stdio:  File, stdout, stderr;
import std.process: environment;

import das2.log:   loglevel, infof;
import das2.time:  DasTime;
import das2.units: UNIT_TT2000;
import das2.producer: getCmdOpts;

import dastelem.dbase: Connection, QueryParams, addPassword, as, rangify;

/* ************************************************************************ */

int main(string[] aArgs)
{
	string sLevel;
	string sOutPath;
	string sDbConn = "postgresql://tlm_ro@localhost/dastelem";
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getCmdOpts(aArgs,
		"tis_l0db_meta",  // prog name
		"Print hardware models and assemblies from the packet telemetry DB.",
		"tis_l0db_meta [-l LEVEL] [-d DB_CONN]", // usage

		// Description
		"tis_l0db_meta can be use to create the model number configuration
		file for tis_l0_dirwatch.  By reading the model IDs from the database
		a single truth source may be used for all models instead of relying
		on compiled in values that may be out of date.\v
		\v
		Data are output as CSV stream that is parsable by Excel, OpenOffice,
		etc. but is not RFC 4180 compliant in that there are two tables in
		the output stream.  By default information is sent to the standard
		output stream unless the -o option is used to select an output file.",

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

		"output|o",
		"Output to a named file. This is mostly useful on Windows where users
		are less likely to know about shell redirection directives.", &sOutPath
	)) return 13;

	// Connect to the database
	string sConnWithPass = addPassword(sDbConn);
	Connection conn = new Connection(sConnWithPass);
	infof("Connecting to %s", sConnWithPass);
	scope(failure) destroy(conn);

	DasTime dtNow = DasTime("now");

	File fOut = sOutPath.length > 0 ? File(sOutPath, "w") : stdout;

	fOut.writef("\"DAS TELEM META\",\"Exported\",\"%s\"\r\n", dtNow.isoc(0));
	fOut.write("\r\n\r\n"); // table separator
	
	QueryParams p;

	fOut.write("\"[MODELS]\"\r\n");
	fOut.write("\"Instrument\",\"ModelID\",\"ModelToken\",\"Name\",\"Description\"\r\n");

	p.sqlCommand = "select 
		instrument, mid, mtoken, label, title 
	from model_t order by
		instrument, mid;";

	foreach(r; conn.execParams(p).rangify()){
		fOut.write(format!"\"%s\",\"%d\",\"%s\",\"%s\",\"%s\"\r\n"(
			r[0].as!string, r[1].as!short, r[2].as!string, r[3].as!string,r[4].as!string
		));
	}

	fOut.write("\r\n\r\n"); // table separator

	fOut.write("\"[ASSEMBLIES]\"\r\n");
	fOut.write(format!(
		"\"Assembly\",\"Begin\",\"End\",\"CDPU\",\"ACE\",\"ACI\",\"EFI\""~
		",\"MAG\",\"MSC\",\"MAGIC\",\"Description\"\r\n"
	)());

	p.sqlCommand = "select
		host, ttbeg, ttend, cdpu, ace, aci, efi, mag, msc, magic, notes
	from assembly_t order by
		ttbeg, host;
	";
	foreach(row; conn.execParams(p).rangify()){

		fOut.write(format!(
			"\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\","~
			"\"%s\",\"%s\"\r\n"
		)(
			row[0].as!string, 
			row[1].isNull ? "" : UNIT_TT2000.toTime(row[1].as!long).isoShort(),
			row[2].isNull ? "" : UNIT_TT2000.toTime(row[2].as!long).isoShort(),
			row[3].isNull ? "" : row[3].as!string, 
			row[4].isNull ? "" : row[4].as!string,
			row[5].isNull ? "" : row[5].as!string,
			row[6].isNull ? "" : row[6].as!string,
			row[7].isNull ? "" : row[7].as!string, 
			row[8].isNull ? "" : row[8].as!string,
			row[9].isNull ? "" : row[9].as!string,
			row[10].isNull ? "" : row[10].as!string,
		));
	}

	fOut.close();

	return 0;
}