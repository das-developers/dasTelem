#!/usr/bin/env dub
/+ dub.sdl:
	name "tt2k_utc"
	dependency "das2" version="*" path="../../deps/das2D"
	subConfiguration "das2" "spice"
+/

import std.algorithm: equal;
import std.conv:   to;
import std.format: format;
import std.stdio:  stderr, writeln;

import das2.time:  DasTime;
import das2.units: UNIT_TT2000;

int main(string[] argv){

	string nTt2k;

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
");
			return 0;
		}
	}


	foreach(arg; argv[1..$]){
		long nTime = to!long(arg);

		DasTime dt = UNIT_TT2000.toTime(nTime);

		writeln(format!"%d -> %s"(nTime, dt.isoShort()));
	}
	return 0;
}

