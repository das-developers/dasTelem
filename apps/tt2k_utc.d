#!/usr/bin/env dub
/+ dub.sdl:
	name "tt2k_utc"
	dependency "das3d" version="*" path="../deps/das3d"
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

import std.algorithm: equal;
import std.conv:   to;
import std.format: format;
import std.stdio:  stderr, writeln;

import das3.time:  DasTime;
import das3.units: UNIT_TT2000;

int main(string[] argv){

	string nTt2k;

	bool bReverse = false;

	if(argv.length < 2){
		stderr.writeln("No time value specified, use -h for help.");
		return 3;
	}

	foreach(arg; argv[1..$]){
		if(arg.equal("-h") || arg.equal("--help")){
			writeln(
"tt2k_utc - Convert nanoseconds since the TT2000 epoch to a UTC time.
Multiple arguements are understood.  

Usage example with three conversions:
   tt2k_utc 0 699610317716175000 700217826328142000

Reverse usage example with three conversions:
   tt2k_utc -r 2000-01-01T11:58:55.816 2022-03-03T20:10:48.532174976 2022-03-10T20:55:57.144141952

Since current das2C time handling routes everything through a double
prescision value, as of 2023, TT2000 times are only accurate when 
rounded to microseconds.  Nanosecond precision is not yet supported.
This can be seen by preforming the forward and reverse translation of
UTC times specified to nanoseconds precision.
");
			return 0;
		}
		if(arg.equal("-r")) bReverse = true;
	}

	size_t iStart = bReverse ? 2 : 1;

	foreach(arg; argv[iStart..$]){

		if(bReverse){
			DasTime dt = DasTime(arg);
			long nTime = to!long(UNIT_TT2000.convert(dt));
			writeln(format!"%s -> %d"(dt.isoShort(), nTime));

		}
		else{
			long nTime = to!long(arg);
			DasTime dt = UNIT_TT2000.toTime(nTime);
			writeln(format!"%d -> %s"(nTime, dt.isoShort()));
		}
	}
	return 0;
}

