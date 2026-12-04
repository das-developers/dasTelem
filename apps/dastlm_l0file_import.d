#!/usr/bin/env dub
/+ dub.sdl:
	dependency "das3d" version="*" path="../deps/das3d"
   dependency "dpq2" version="*" path="../deps/dpq2"
   dependency "dastelem" version="*" path="../"
   subConfiguration "das3d" "dft"
   subConfiguration "dpq2" "static"
+/

// Copyright (C) 2024-2026 Chris Piker <chris-piker@uiowa.edu>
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


/* IN WORK:

For this program to be created the following tables will need to be considerd
carefully and probably changed:

  pkt_base_t - The packet convention, collects fields for a common header convention
               that can be used to route and store packets without getting into the 
               weeds.
             
  pkt_hdr_t -  Common header fields, each of these has a named purpose and is not
               typically part of instrument scence records (though it can affect them)
  
  pkt_type_t - Provides a particular packet type following a convention

/* Static ***************************************************************** */

string DBCONN = "postgresql://tlm_ro@localhost/dastelem";
const string PROG = "dastlm_l0file_import";

/* ************************************************************************ */

int main(string[] aArgs)
{

	string sDbConn = DEF_OUT;
	string level = "info";
	bool bNoPrompt = false;
	bool bRawCcsds = false;
	string sModelsFor = "";
	bool uFlight = 0;       // Important default, ignore flight assemblies
	bool bEmbedded = false; // Important default, ignore embedded models
	string sAssem;
	string sModels;
	bool bListAsm = false;
	bool bDryRun = false;

	if(! getCmdOpts(aArgs,
		PROG,  // prog name

		"Read 1-N Level 0 packet files and output packets to the database",

		PROG ~ " [options] CONVENTION FILE1 [FILE2 FILE3 ...]",//usage

		// Description
		PROG ~ " reads packets, generates associated time values, and then
		inserts the packets into a PostgreSQL database.  The atomic unit of
		information is a level 0 packet which is parsed according to the given
		convention.  Packets are not altered as they flow through the program,
		merely routed to a bulk storage table and tagged with ancillary 
		information such as a calibrated time.",

		// footer
		"EXAMPLES\v
		* Explicitly identify packets as belonging to the flight model (FM) of 
		instruments named MAG and PART.  Assume headers of type AHEADER.\v
		\f"~PROG~" aheader -M mag_fm,part_fm file.itf\v
		\v
		* Import data for a named assembly from multiple files\v
		\f"~PROG~" -A tis_emu3 file1.itf file2.itf file3.itf\v
		\v
		* Import non-flight packets with embedded model numbers:\v
		\f"~PROG~" -E file.itf\v
		\v
		* Import data for an assembly named 'orbit_sim1' that is missing ITF headers\v
		\f"~PROG~" -c -A orbit_sim1 file.ccsds\v
		\v
		* Import flight data, throws an error if embedded model numbers are detected\v
		\f"~PROG~" --flight file.itf\v
		\v
		SEE ALSO\v
		dastlm_l0db_reader - Output packet from the database\v
		\v
		AUTHOR\v
		Chris Piker <chris-piker@uiowa.edu>", 

		// getopt arguments
		"level|l",
		"The console logging level, one of debug, info, warning, error.
		Defaults to info.", &level,

		// TODO Add time correction arguments here, for GPS outages etc.

		"no-sync|n",
		"Assume unwrapped CCSDS packets, don't attempt to look for the ITF sync
		word 0xC830FAFE (big endian) to find the start of a packet", &bRawCcsds,

		"database|d",
		"A postgres connection string.  Defaults to \""~DEF_OUT~"\"",
		&sDbConn,

		"test|t",
		"Test run.  Gather all needed metadata but don't actually write any
		packets into the database.  Instead just print a text listing of the
		insert operations that would have occured.", &bDryRun,

		"Assembly|A", "Denote the collection of hardware represented by the
		packets using an assembly name.  Assemblies are tagged collections
		of instrument hardware models and are stored in the tracers 
		packet telemetry database in the asm_t table.", &sAssem,

		"Models|M", "Denote the collection of hardware represented in the 
		packets.  The format is a comma separated list of model names WITHOUT
		SPACES.  To the see possible choices use the -M option.  If the input
		file only contains data for some models, a complete list need not
		be specified.", &sModels,

		"Embedded|E", "Read embedded model numbers from the packets.  This
		assumes that all packets have valid model serial numbers in byte
		13, bits 2 through 5.  Typically such data are generated by 
		tis_l0_dirwatch.  Not compatable with -A, -F or -M.
		", &bEmbedded,

		"Flight|F", "Check that these data have the given flight platform
		ID and that the timestamp is later than the mission sim date.
		Not compatable with -A, -E or -M", &uFlight,

		"list-models|m", "List hardware models defined in the database for
		a given instrument name.", &sModelsFor,

		"list-assemblies|a", "List all assemblies defined in the database.", 
		&bListAsm,

		"yes|y", "Skip the hardware version check prompt",&bNoPrompt
	)) exit(13);

	Logger log = new CleanLogger(stderr, level);

	Tuple!(size_t, size_t) tRet;
	int nRet = 0;
	size_t nTotalInput = 0;

	try{
		// Connect to the database
		string sConnWithPass = addPassword(sDbConn);
		Connection conn = new Connection(sConnWithPass);
		log.infof("Connecting to %s", sConnWithPass);
		scope(exit) destroy(conn);

		// The -L option takes us down a whole different path, we're not even a das
		// reader at that point
		if(sModelsFor.length > 0)
			return listModels(conn, sModelsFor);
		
		// The -A option also takes us down a whole different path too.
		if(bListAsm > 0)
			return listAssemblies(log, conn);

		if(aArgs.length < 1){
			log.warningf(
				"No files listed.  Successfully did nothing.  (Hint use -h for help)"
			);
			return 0;
		}

		// Determining the Hardware models. This super-annoying cascade is triggered
		// by the fact that the hardware model is *not* present in the CCSDS packets
		// and even if it was, it would likely be *wrong* during I&T.  To make life
		// Even *more* difficult, ACE insists that thier packets not be patched
		// before insertion into the DB.  All of this makes determining the hardware
		// model overly complicated, error-prone, and flustrating.
		// 
		// Assignment of models is based off the platform bits:
		//
		//   platform 0: Explicit list (the default).  Model numbers must be
		//      supplied to the file reader as an explicit list.  This list may
		//      provided by a database assembly for convienence.  This is most
		//      handy for TIS-EMU data.
		//
		//   platform 1: Tracers satellite 1 (A).  This is the official set of
		//      instruments bolted to tracers 1.  ALL packet times must be from
		//      mission sim or later.
		//
		//   platform 2: Tracers satellite 2 (B).  The official set of instruments
		//      bolted to tracers 2. ALL packet times must be from mission sim
		//      or later.
		//
		//   platform 3: Embedded model numbers.  This exists if data were streamed
		//      by a program that had to put the model numbers somewhere, so they
		//      were encoded in the packets themselves.  Only tis_l0file_fix and
		//      tis_l0dir_watch are capable of this.
	
		Assembly assem;
		if(uFlight > 0){
			if((uFlight != 1)&&(uFlight != 2)){
				log.errorf("Invalid satellite number %d\n", uFlight);
				return 13;
			}
			assem.setAssembly(conn, log, format!"tracers%d"(uFlight));
		} 
		else{
			if(!bEmbedded){
				// First apply assemblies
				assem.setAssembly(conn, log, sAssem);

				// Now overlay individual instruments
				foreach(sMod; sModels.split(','))
					assem.setModel(conn, sMod);

				// Make sure something was set
				if(!assem.anySet()){
					log.errorf("Neither a platform nor specific instrument models selected. "~
						"Can not determine data storage tables.");
					return 14;
				}

				if(!bNoPrompt && !assem.verify(stdin, stderr))
					return 14;
			}
		}

		// main loops
		size_t nPktsRead = 0;
		if(bDryRun){
			tRet = aArgs[1..$]
				.tee!( a => log.infof("Reading file %s", a) )
				.fileRange()
				.pktReader(bRawCcsds, "2020-01-01")
				.tee!( _ => ++nTotalInput)
				.segFinder(DROP_BAD)
				.chunks(1000)  // process 1000 packets at a time.
				.batchDryRun(log, conn, bEmbedded, assem, cast(size_t)1000); // buffer for 1000 packets at a time
		}
		else{
			tRet = aArgs[1..$]
				.tee!( a => log.infof("Reading file %s", a) )
				.fileRange()
				.pktReader(bRawCcsds, "2020-01-01")
				.tee!( _ => ++nTotalInput)
				.segFinder(DROP_BAD)
				.chunks(1000)  // process 1000 packets at a time.
				.batchCopyIn(log, conn, bEmbedded, assem, cast(size_t)1000); // buffer for 1000 packets at a time
		}
	}
	catch(Exception e){
		stderr.writeln(e);
		nRet = 15;
	}

	//log.info(format!"Total Input Packets: %d"(nTotalInput));

	if((tRet[1] > 0)&&(nRet == 0)) nRet = 3;

	if(bDryRun){
		log.info(format!"%d of %d packets would have been commited to the database."(
			tRet[0], nTotalInput
		));
	}
	else{
		log.info(format!"%d of %d packets were commited to the database."(
			tRet[0], nTotalInput
		));
		log.info(format!"%d of %d packets were dropped by DB writer."(
			tRet[1], nTotalInput
		));
	}
	
	if(nRet) log.errorf("Import errors detected!");
	else     log.infof("No import errors detected. (yay!)");
	return nRet;
}