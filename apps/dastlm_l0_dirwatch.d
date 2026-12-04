#!/usr/bin/env dub
/+ dub.sdl:
   name "tis_l0_dirwatch"
   dependency "l0tracers" version="*" path=".."
   dependency "dinotify" version="0.4.0"
   dependency "das3d" version="*" path="../../das3d"
   dependency "dpq2" version="*" path="../../deps/dpq2"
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

import std.stdio:  File, writeln;
import std.traits: EnumMembers;

import tracers.cmdline;
import tracers.l0.packet: TrInst;

// //////////////////////////////////////////////////////////////////////// //
// This version has to work without a database connection, so hard-code the 
// token to integer conversions

struct InstId {
	TrInst instrument;
	string instname;
	ubyte  id;
	char[3] model;
	string label;
	string desc;
	this(TrInst instr, ubyte id, char[3] model, string label, string desc){
		this.instrument = instr;
		this.instname = instr.stringof;
		this.id = id;
		this.model = model;
		this.label = label;
		this.desc = desc;
	}
}



// //////////////////////////////////////////////////////////////////////// //

int main(string[] aArgs){
	string prog = "tis_l0_dirwatch";
	string sDest = "localhost:52240";
	bool bListIds = false;

	if(! getCmdOpts(
		prog, // program name
		// summary
		"Watch for new TIS CCSDS packet files and transmit data to the SOC over SSL.",
		prog ~ " [options] CONFIG IN_DIR", // usage
		// description
		prog ~ " watches a given DIRectory for new files, or for file modifications.
		When new files appear they are opened for reading and all Tracers CCSDS packets
		found within the files are transmitted to a remote host over an SSL connection.
		By default data are transmitted to:\v
		\v"~
		sDest
		~"\v
		though this can be changed with the '-o' option below.\v
		\v
		Optionally, files that have been transmitted to the remote host are moved to
		a \"done\" directory.  Since Tracers packets do not identify the hardware 
		generating the data, instance IDs must be supplied for each hardware category
		detected in the data stream.  CDPU data are almost always present, other
		insturments are optional depending on how a test operator commands the
		CDPU.\v
		",
		"Author\v
		Chris Piker <chris-piker@uiowa.edu>", // footer

		// getopt args
		"level|l",
		"The console logging level, one of debug, info, warning, error. Defaults
		to info.", &level,

		"output|o",
		"Select a destination other than "~sDest~" for the packets."	&sDest,

		
	)) return 13;

	Logger log = new CleanLogger(stderr, level);

	if(bListIds)
		return _listIds(log);

	return 0;
}

// //////////////////////////////////////////////////////////////////////// //

int _listIds(ref Logger log){
	writeln("Hardware instance names by instrument type:");
	TrInst instLast = TrInst.INVALID;
	foreach(instance; g_aInstIds){
		if(instance.instrument != instLast )
			writefln("\nKnown %s instances:\n", inst.instname);
		writefln("   %s - %s", instance.model, instance.desc);
	}
	writeln("\nShort-hand Instrument Groups (Assemblies):\n");
	foreach(assembly; g_aAsmIds){
		writefln("%s contains: %s\n", assembly.name, assembly.ids);
	}
}


version(linux) unittest {



}