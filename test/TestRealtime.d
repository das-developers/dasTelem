#!/usr/bin/env dub
/+ dub.sdl:
   name "testrealtime"
   targetName "TestRealtime"
   targetType "executable"
   dependency "dpq2" version="*" path="../deps/dpq2"
   dependency "das3d" version="*" path="../deps/das3d"
   dependency "dastelem" version="*" path="../"
   subConfiguration "dpq2" "static"
   subConfiguration "das3d" "dft"
+/

// Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
// SPDX-License-Identifier: MIT-0

/++ TestRealtime -- feed the L2 reader unit-test tables with live rows.
 +
 +  A deliberately dumb table-filler: it knows the two unittest tables it writes
 +  to and nothing about dasTelem metadata.  rt1_t is fed at 5 Hz, rt2_t at 1 Hz,
 +  so the reader's real-time (-w) path can be checked for the property that a
 +  fast table updates at its own cadence and is never throttled to the slow
 +  table's rate.
 +
 +  The DB computes each timestamp (to_tt2k of the current UTC instant), so the
 +  writer carries no TT2000 logic -- exactly how a non-das telemetry importer
 +  would behave.  Connects via $DASTELEM, which after `make test_setup` grants
 +  tlm_reader insert rights inside the unittest schema.
 +
 +  Usage:  TestRealtime [SECONDS]      (default 20)
 +
 +  AUTHOR: Chris Piker <chris-piker@uiowa.edu> via Claude Opus 4.8 (1M context)
 +/

import core.thread: Thread;
import core.time:   dur;

import std.conv:    to;
import std.format:  format;
import std.math:    sin, cos, PI;
import std.process: environment;
import std.stdio:   stderr;

import dastelem.dbase: Connection, addPassword;

int main(string[] args)
{
	double rSecs = 20.0;
	if(args.length > 1) rSecs = to!double(args[1]);

	string sConn = "postgresql://tlm_reader@localhost/tracers_sci";
	if("DASTELEM" in environment) sConn = environment["DASTELEM"];
	sConn = addPassword(sConn);

	stderr.writefln("TestRealtime: feeding unittest.rt1_t (5 Hz) + rt2_t (1 Hz) "~
	                "for %.1f s", rSecs);

	Connection conn = new Connection(sConn);
	scope(exit) destroy(conn);

	enum double HZ         = 5.0;   // rt1 (fast) cadence
	enum int    SLOW_EVERY = 5;     // rt2 (slow): every 5th tick -> 1 Hz
	immutable long nTicks = cast(long)(rSecs * HZ);
	immutable auto period = dur!"msecs"(cast(long)(1000.0 / HZ));

	long nRt1 = 0, nRt2 = 0;
	foreach(i; 0 .. nTicks){
		double t = i / HZ;   // seconds since start, for the waveform phase

		// rt1: one sine channel (~5 s period).  Every 25th sample is sent NULL
		// to exercise the reader's NULL -> fill path on the live feed.
		string sY = (i > 0 && i % 25 == 0) ? "NULL" : format!"%.6f"(sin(2*PI*t/5.0));
		conn.exec(format!(
			"insert into unittest.rt1_t(x_coord, y_data) "~
			"values (to_tt2k(timezone('UTC', clock_timestamp())), %s)"
		)(sY));
		++nRt1;

		// rt2: sine + cosine (~10 s period), one row per second.
		if(i % SLOW_EVERY == 0){
			conn.exec(format!(
				"insert into unittest.rt2_t(x_coord, y_data, z_data) "~
				"values (to_tt2k(timezone('UTC', clock_timestamp())), %.6f, %.6f)"
			)(sin(2*PI*t/10.0), cos(2*PI*t/10.0)));
			++nRt2;
		}

		Thread.sleep(period);
	}

	stderr.writefln("TestRealtime: done -- inserted %d rt1 rows, %d rt2 rows",
	                nRt1, nRt2);
	return 0;
}
