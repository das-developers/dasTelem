#!/usr/bin/env dub
/+ dub.sdl:
   name "probe_array_null"
   dependency "dpq2" version="*" path="../deps/dpq2"
   dependency "das3d" version="*" path="../deps/das3d"
   dependency "dastelem" version="*" path="../"
   subConfiguration "dpq2" "static"
   subConfiguration "das3d" "dft"
   dflags `-defaultlib=libphobos2.so`
+/

// Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
// SPDX-License-Identifier: MIT-0

/+ Probe: confirm how dpq2 surfaces NULL *elements* inside a binary float4[]
 + result, so the L2 reader can map per-component fill correctly.  Reads only
 + array literals -- no table, no DB writes.  Run with DASTELEM pointed at any
 + reachable PG (read-only is fine):
 +
 +   export DASTELEM='postgresql://tlm_reader@dbhost:5433/tracers_sci'
 +   dub run --single test/probe_array_null.d
 +/

import std.process: environment;
import std.stdio:   writefln, writeln;

import dastelem.dbase: Connection, QueryParams, as, asArray, query;

void probe(ref Connection conn, string sLabel, string sExpr){
	QueryParams p;
	p.query("select " ~ sExpr ~ " as a");
	auto ans = conn.execParams(p);
	auto v = ans[0]["a"];
	writefln("\n%s  ->  %s", sLabel, sExpr);
	if(v.isNull){
		writeln("  column value is NULL (whole array absent)");
		return;
	}
	auto arr = v.asArray;
	writefln("  array length = %d", arr.length);
	foreach(i; 0 .. arr.length){
		auto el = arr[i];
		if(el.isNull)
			writefln("    [%d] NULL", i);
		else
			writefln("    [%d] %s", i, el.as!float);
	}
}

int main(string[] args){
	string sConn = ("DASTELEM" in environment)
		? environment["DASTELEM"]
		: "postgresql://tlm_reader@localhost/tracers_sci";
	auto conn = new Connection(sConn);
	scope(exit) destroy(conn);

	probe(conn, "full      ", "ARRAY[1.0, 2.0, 3.0]::real[]");
	probe(conn, "mid-nulls  ", "ARRAY[1.0, NULL, NULL]::real[]");
	probe(conn, "short (n=2)", "ARRAY[1.0, 2.0]::real[]");
	probe(conn, "long (n=4) ", "ARRAY[1.0, 2.0, 3.0, 4.0]::real[]");
	probe(conn, "all-null   ", "ARRAY[NULL, NULL, NULL]::real[]");
	probe(conn, "whole-null ", "NULL::real[]");
	return 0;
}
