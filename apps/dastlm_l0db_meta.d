#!/usr/bin/env dub
/+ dub.sdl:
   name "dastlm_l0db_meta"
   dependency "dpq2" version="*" path="../deps/dpq2"
   dependency "das3d" version="*" path="../deps/das3d"
   dependency "dastelem" version="*" path="../"
   subConfiguration "dpq2" "static"
   subConfiguration "das3d" "dft"
+/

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

import std.format: format;
import std.stdio:  File, stdout, stderr;
import std.process: environment;

import das3.log:   loglevel, infof;
import das3.time:  DasTime;
import das3.units: UNIT_TT2000;
import das3.producer: getCmdOpts;

import dastelem.dbase: Connection, QueryParams, addPassword, as, rangify,
                       listAssemblies;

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

	fOut.write("\"[INSTRUMENTS]\"\r\n");
	fOut.write("\"Instrument\",\"Notes\"\r\n");

	p.sqlCommand = "select instrument, _comment from inst_t order by instrument";
	foreach(row; conn.execParams(p).rangify()){
		string sInst = row["instrument"].isNull ? "" : row["instrument"].as!string;
		string sNote = row["_comment"].isNull ? "" : row["_comment"].as!string;
		fOut.write(format!"\"%s\",\"%s\"\r\n"(sInst, sNote));
	}

	fOut.write("\r\n\r\n"); // table separator

	fOut.write("\"[MODELS]\"\r\n");
	fOut.write("\"Instrument\",\"ModelID\",\"ModelToken\",\"Name\",\"Description\"\r\n");

	p.sqlCommand = "select instrument, mid, model, _comment
	from inst_model_t order by instrument, mid;";

	foreach(r; conn.execParams(p).rangify()){
		fOut.write(format!"\"%s\",\"%d\",\"%s\",\"%s\"\r\n"(
			r["instrument"].as!string, r["mid"].as!short, r["model"].as!string, r["_comment"].as!string
		));
	}

	fOut.write("\r\n\r\n"); // table separator

	fOut.write("\"[ASSEMBLIES]\"\r\n");
	listAssemblies(conn);

	fOut.close();

	return 0;
}