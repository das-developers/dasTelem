#!/usr/bin/env dub
/+ dub.sdl:
	name "dastlm_l1db_report"
	dependency "das3d" version="*" path="../deps/das3d"
   dependency "dpq2" version="*" path="../deps/dpq2"
   dependency "dastelem" version="*" path="../"
   subConfiguration "das3d" "dft"
   subConfiguration "dpq2" "static"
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

import std.algorithm: any, canFind, map;
import std.array:     array;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.math:      log10, fabs;
import std.process:   environment;
import std.stdio:     writeln;
import std.string:    join, split, replace, startsWith, strip, toLower, toUpper;

import das3.log:      loglevel, debugf, infof, warnf, errorf;
import das3.producer: getCmdOpts;
import das3.time:     DasTime;
import das3.units:    UNIT_TT2000;

import dastelem.dbase: as, rangify, Answer, Connection, isInstrument, 
                       QueryParams, setsByInst;

/* Properties we never output in CDFs */

string[] g_pSkipProps = [
	"CDF_varfmt"
];


/* ************************************************************************ */

int main(string[] pArgs){
	const string name = "dastlm_l1db_skel";
	string sLevel = "info";
	string sPktId;
	bool bQuicklook = false;

	string sDbConn = "postgresql://tlm_ro@localhost/dastelem";
	if("DASTELEM" in environment)
		sDbConn = environment["DASTELEM"];

	if(! getCmdOpts(pArgs,
		name, // name
		"Read Level 1 DB tables and report on export data structures", 
		name ~ " [options] ASSEMBLY AFTER INSTRUMENT DATASET", // usage
		//description
		name ~ " opens a connection to the database and reads level 1 parsing
		rules and then writes data structures that would result from running
		packets through these rules to standard output.  The required arguments
		are:\v
		\v
		\fASSEMBLY   - The name of the instrument assembly\v
		\fAFTER      - A datetime before which the assembly exists\v
		\fINSTRUMENT - An instrument name\v
		\fDATASET    - The dataset to report on",

		"Author: Chris Piker <chris-piker@uiowa.edu>", // footer

		// getopt args
		"level|l",
		"The console logging level, one of debug, info, warning, error.  Defaults
		to info.", &sLevel,
		
		"database|d",
		"A postgres connection string.  Defaults to \""~sDbConn~"\" if not
		specified.", &sDbConn,
		
		"ids|i",
		"Read parsing rules associated with this packet ID.  The value is
		a *hexidecimal* Level 0 Packet Identifier (APIDs in CCSDS) to output.
		The IDs may be prefixed with 'x' or '0x' if desired, but the value will
		be interpreted as hexidecimal even without a prefix.", &sPktId,

		"quicklook|q",
		"Also read quicklook data conversions and apply these parsing rules after
		the level 1 rules to determine the output formats.", &bQuicklook

	)) return 13;


	loglevel(sLevel);

	if(pArgs.length < 5){
		errorf("Instrument and dataset list were not supplied, use -h for help.");
		return 13;
	}

	if(bQuicklook){
		errorf("Quicklook output structures not yet implemented.");
		return 13;
	}

	string sHost  = pArgs[1].toLower();
	string sAfter = pArgs[2];
	string sInst  = pArgs[3].toUpper();
	string sSet   = pArgs[4];
	ushort uPktId;
	long   nAfter; 

	infof("Connecting to %s", sDbConn);
	Connection conn = new Connection(sDbConn);
	scope(exit) destroy(conn);

	try{
		if(!isInstrument(conn, sInst))
			throw new Exception(format!"Invalid instrument name %s"(sInst));

		if(sPktId.length > 0)
			uPktId = _parsePktId(sPktId);

		//pSets = _getDatasets(conn, sInst, pArgs[4..$]);

		nAfter = cast(long) UNIT_TT2000.convert(DasTime(sAfter));
	}
	catch(Exception ex){
		errorf(ex.toString());
		return 13;
	}

	// Get the last leap second
	QueryParams p;
	p.sqlCommand = "select utc_0 from time_seg_t order by tt2k_0 desc limit 1;";
	string sLastLeap = conn.execParams(p)[0][0].as!string;

	// Get auto APID or check the given one
	p.sqlCommand = "select distinct 'x'||to_hex(l0id::int) as l0id from chan_t "~
		"where dataset = $1 and instrument = $2 order by l0id";
	p.argsVariadic(sSet, sInst);
	immutable Answer mApid = conn.execParams(p);
	if(uPktId == 0){
		// No packet ID supplied, just get a unique one
		if(mApid.length > 1){
			string sList = mApid.rangify().map!(row => row[0].as!string).join(", ");
			errorf(format!(
				"The dataset %s may be found in more then one Level 0 ID (%s), select "~
				"one to represent the CDF structure using `-i`."
			)(sSet, sList));
			return 13;
		}
		else{
			uPktId = to!ushort( (mApid[0][0].as!string)[1..$], 16);
		}
	}
	else{
		// packet id supplied, see if we have this one for this dataset
		if(! mApid.rangify()
				.map!(row => to!ushort( (row[0].as!string)[1..$], 16) )
				.canFind(uPktId)){
			errorf(format!"Packet ID x%x is not applicable to datasets %s"(uPktId, sSet));
			return 13;
		}
	}

	// Get mission, assembly and instrument props
	
	p.sqlCommand = "select * from prop_t;";
	immutable Answer mProps = conn.execParams(p);

	p.sqlCommand = "select host,ttbeg from assembly_t where host = $1 and "~
		"ttbeg > to_tt2k($2::timestamp without time zone) order by ttbeg limit 1;";

	p.argsVariadic(sHost, sAfter);
	immutable Answer mAssembly = conn.execParams(p);
	if(mAssembly.length != 1){
		errorf("Could not find any instrument assemblies named %s @ %s", sHost, sAfter);
		return 13;
	}

	p.sqlCommand = "select pname, ptype, pval, punits from aprop_t where "~
		"host = $1 and ttbeg = $2";
	p.argsVariadic(mAssembly[0]["host"].as!string, mAssembly[0]["ttbeg"].as!long);

	immutable Answer mAProps = conn.execParams(p);

	p.sqlCommand = "select pname, ptype, pval, punits from iprop_t where "~
		"instrument = $1;";
	p.argsVariadic(sInst.toUpper());
	immutable Answer mIProps = conn.execParams(p);

	p.sqlCommand = "select pname, ptype, pval, punits from dprop_t where "~
		"instrument = $1 and dataset = $2;";
	p.argsVariadic(sInst.toUpper(), sSet);
	immutable Answer mDProps = conn.execParams(p);	

	CdfVar[] pVars;

	string sQuery = format!(
		"select \n"~
		"  instrument, 'x'||to_hex(l0id::int) as l0id, dataset, param, pdim,\n"~
		"  coord, use, comps, cnames, datasrc, valtype, vardata, units, shape, items,\n"~
		"  bytes, enc, isseq, seqinc\n"~
		"from\n"~
		"  param_t\n"~
		"  join var_t using (instrument, dataset, param)\n"~
		"  left join chan_t using (instrument, dataset, param, use)\n"~
		"where\n"~
		"  instrument = '%s' and dataset = '%s' and (l0id is null or l0id = %d)\n"~
		"order by\n"~
		"  instrument, l0id, dataset, param, use;"
	)(sInst, sSet, uPktId);

	debugf(sQuery);

	p.sqlCommand = sQuery;
	foreach(row; conn.execParams(p).rangify()){

		string sParam = row["param"].as!string;

		p.sqlCommand = "select pname, ptype, pval, punits from pprop_t where "~
		"instrument = $1 and dataset = $2 and param = $3;";
		p.argsVariadic(sInst.toUpper(), sSet, sParam);
		immutable Answer mPProps = conn.execParams(p);

		pVars ~= [CdfVar(mDProps, mPProps, row)];
	}

	// Dependency generation loop, since this looks at multiple variables at
	// once, it has to be separate
	CdfVar*[] ppCoords;
	CdfVar*[] ppData;
	foreach(ref var; pVars){
		if(var.bCoord) ppCoords ~= [&var];
		else ppData ~= [&var];
	}
	
	foreach(CdfVar* pData; ppData){
	
		// For each dimension in my shape, find a coordinate that varies as I do
		// in that shape.
		foreach(CdfVar* pCoord; ppCoords){
			enforce(pData.pShape.length == pCoord.pShape.length, 
				format!"Shape mismatch between %s %s and %s %s"(
					pData.sName, pData.pShape, pCoord.sName, pCoord.pShape
				)
			);

			bool[] pMatch; pMatch.length = pData.pShape.length;
			for(int i = 0; i < pMatch.length; ++i){
				// Don't match 0's
				pMatch[i] = (pData.pShape[i] == pCoord.pShape[i]) && pData.pShape[i];
			}
				
			// Take the last match incase we have coord with a depend
			for(long i = pMatch.length-1; i >= 0; --i){
				if(pMatch[i]){
					pData.pAttribs ~= [Attrib(
						format!"DEPEND_%d"(i), "CDF_CHAR", "\""~pCoord.sName~"\""
					)];
					break;
				}
			}

			if(!pMatch.any){
				infof(format!"Coordinate %s does not match any part of the %s shape"(
					pCoord.sName, pData.sName
				));
			}
		}
	}

	writeGlobalSkel(
		sLastLeap, mProps, sHost.toUpper(), mAProps, sInst, mIProps, 
		sSet, mDProps, pVars, uPktId
	);
	writeVarsSkel(pVars);

	return 0;
}

/* Property value substitutions ******************************************* */

// TODO: The proper way to do this would be to pass down context
//       dictionaries to provide value substitutions.  Do this later
//       for now, just look for a couple substitutions we know and 
//       substitute them

// This is a copy from config.d, which also needs corrections

private string _valSubstitute(string sTplt){
	return sTplt.replace("#[aprop:short_token]","ts1").replace("#[cmd:ql#l1b#l1a]","l1a");
}

/* Das to CDF datatypes *************************************************** */

string cdfType(string sDasType, string sVarType = "", string sProp = "", string sVarName = "")
{
	switch(sDasType){
		case "s": return "CDF_CHAR";
		case "i":
			if(sVarType.canFind("CDF_INT") || sVarType.canFind("CDF_UINT")) 
				return sVarType;
			else
				return "CDF_INT4";
		case "r":
			if(sVarType.canFind("CDF_REAL"))
				return sVarType;
			else
				return "CDF_FLOAT";
		default: break;
	}
	enforce(false, format!(
		"No conversion to CDF types defined for dastype '%s' of property '%s'"~
		" with CDF vartype '%s' of CDF Variable %s"
	)(sDasType, sProp, sVarType, sVarName));
	return "";
}

/* Das to CDF Properties *************************************************** */
string cdfProp(string sDasProp)
{
	switch(sDasProp){
		case "info":  return "CATDESC";
		case "label": return "LABLAXIS";
		//case "pdim":  return "LABLAXIS";
		case "units": return "UNITS";
		case "validMin": return "VALIDMIN";
		case "validMax": return "VALIDMAX";
		default:
			return sDasProp;  // needs conversion
	}
}

/* ************************************************************************* */

string _getProp(ref immutable Answer mProps, string sKey, string sDefault)
{
	foreach(row; mProps.rangify()){
		if(row["pname"].as!string == sKey){
			return row["pval"].as!string;
		}
	}
	return sDefault;
}

void writeGlobalSkel(
	string sLastLeap, ref immutable Answer mProps, // All properties
	string sAssem, ref immutable Answer mAProps, // Assembly properties
	string sInstrument, ref immutable Answer mIProps, // Instrument properties
	string sDataset,    ref immutable Answer mDProps,  // dataset properties
	ref CdfVar[] pVars,   // The variables
	ushort uPktId
){

	string sMission = _getProp(mProps, "Mission_group", "UNKNOWN");

	writeln(format!(
		"! Skeleton table for Mission %s, Platform %s, Instrument %s, "~
		"Dataset %s via ID x%x."
	)(
		sMission, sAssem, sInstrument, sDataset, uPktId
	));
	DasTime dt = DasTime("now");
	writeln(format!"! Generated %s"( dt.isoc(0) ));
	writeln("! Skeleton table created by dastlm_l1db_report\n");

	writeln("#header");
	writeln(format!"%32s: %s"("DATA ENCODING", "IBMPC"));
	writeln(format!"%32s: %s"("MAJORITY","ROW"));
	writeln(format!"%32s: %s\n"("FORMAT","SINGLE"));

	// Output a variable summary here
	ulong uGAttribs = mProps.length + mAProps.length + mIProps.length;

	// Everything should have info, label, lablaxis, units, var_type
	// and fillval, so set to 6 for now.
	int nVAttribs = 6;
	
	writeln("
! Variables  G.Attributes  V.Attributes  Records  Dims  Sizes
! ---------  ------------  ------------  -------  ----  -----"
);
	writeln(format!"     0/%d          %d            %d         0/z      0"(
		pVars.length, uGAttribs, nVAttribs
	));

	writeln(format!"! CDF_LEAPSECONDLASTUPDATED: %s%s%s\n"(
		sLastLeap[0..4], sLastLeap[5..7], sLastLeap[8..10]
	));

	writeln("#GLOBALattributes\n
! Attribute         Entry       Data
! Name              Number      Type       Value
! ---------         ------      ----       -----
");

	foreach(m; [mProps, mAProps, mIProps, mDProps]){
		foreach(row; m.rangify()){
		
			//All the CDF descriptors start with a capital letter
			string sName = row["pname"].as!string;
			if(sName[0..1] != sName[0..1].toUpper())
				continue;

			writeln(format!"%-20s   1:   %s   { \"%s\" } ."(
				format!"\"%s\""(sName), cdfType(row["ptype"].as!string), 
				row["pval"].as!string
			));
		}
	}
}

/* ************************************************************************* */

struct Attrib{  // Attributes saved in CDF lingo
	string sName;
	string sType;
	string sValue;

	this(string sName, string sType, string sValue){
		this.sName = sName; 
		this.sType = sType;
		this.sValue = sValue;
	}
}

struct CdfVar {
	string sName;
	string sType;
	int    nElements = 1;
	int    nDims = 0;
	int[]  pSizes;
	int[]  pShape;
	bool   bRecVary = false;
	Attrib[] pAttribs;
	double[] pNrvVals;
	bool   bCoord;

	this(M, R)(M mDProps, M mPProps, R row)
	{
		string sSet  = row["dataset"].as!string;
		string sPdim = row["pdim"].as!string;
		string sParam = row["param"].as!string;
		string sUse  = row["use"].as!string;
		string sUnits = "";

		// Give it a name
		this.bCoord = row["coord"].as!bool;

		this.pShape = row["shape"].as!(int[]);

		if(this.bCoord){
			if((sUse == "center")||(sUse == "reference"))
				this.sName = (sPdim == "time") ? "Epoch" : sPdim;
			else
				this.sName = format!"%s%s%s"(sPdim, sUse[0..1].toUpper(), sUse[1..$]);
			
			if(! row["units"].isNull() ) sUnits = row["units"].as!string;
			if(sUnits == "TT2000") sUnits = "ns";
		}
		else{
			this.sName = sParam;
		}
		this.pAttribs ~= [ Attrib( "UNITS", "CDF_CHAR", "\""~sUnits~"\"")];

		this.sType = _getType(row);      // Get a it a datatype

		// Set the record variance, dims, sizes and dimension variances
		_setShape(row);

		// Now set attributes, the following are required:
		// catdesc, display_type, fieldnam, fillval, (lblaxis or lbl_ptr_1),
		// format, units, validmin, validmax, var_type
		foreach(prow; mPProps.rangify() ) {
			string sName = cdfProp(prow["pname"].as!string);

			if(sName.length == 0) continue;

			// If you see valid min or valid max for a TT2000, drop it
			if(this.sType == "CDF_TIME_TT2000"){
				if(sName == "VALIDMIN" || sName == "VALIDMAX")
					continue;
			}

			string sRV   = _valSubstitute(prow["pval"].as!string);

			// If the property does not have a capitol first letter it's not ment for CDFs
			// but it may be a meta-property
			if(sName[0..1] != sName[0..1].toUpper()){

				if(sName == "cdfName")
					this.sName = sRV;

				if(sName == "label")
					this.pAttribs ~= [Attrib("FIELDNAM","CDF_CHAR",format!"\"%s\""(sRV))];

				continue;
			}

			if(g_pSkipProps.canFind(sName)) continue;

			string sType = cdfType(prow["ptype"].as!string, this.sType, sName, this.sName);
			
			string sVal  = (sType == "CDF_CHAR") ? format!"\"%s\""(sRV) : sRV; 
			this.pAttribs ~= [ Attrib(sName, sType, sVal) ];
		}

		// Now get ones that come from other sources
		//this.pAttribs ~= [ Attrib("FIELDNAM","CDF_CHAR",format!"\"%s\""(this.sName)) ];

		this.pAttribs ~= [ Attrib(
			"VAR_TYPE", "CDF_CHAR", this.bCoord ? "\"support_data\"" : "\"data\""
		) ];

		// Get the non-record varying values, currently only works for 
		// CDF style where 1 coord = 1 array index
		if(this.bCoord && !this.bRecVary && (this.pSizes.length > 0)){
			string sDataSrc = row["datasrc"].as!string;
			double[] pVals = row["vardata"].as!(string[]).map!(s => to!double(s)).array;

			if(sDataSrc == "vals"){
				this.pNrvVals = pVals;
			}
			else{
				double rBeg = pVals[0];
				double rStep = pVals[1];
				this.pNrvVals.length = this.pSizes[0];
				
				for(int i; i < this.pSizes[0]; ++i){
					this.pNrvVals[i] = rBeg + i*rStep;
				}
			}
		}
	}

private:
	string _getType(R)(R row){
		string sDataSrc = row["datasrc"].as!string;

		if(row["enc"].isNull()||(row["enc"].as!string == "none")){
			if(!(row["units"].isNull()) && (row["units"].as!string == "TT2000"))
				return "CDF_TIME_TT2000";

			if((sDataSrc == "vals")||(sDataSrc == "seq")){
				if(row["valtype"].as!string == "int")
					return "CDF_INT4";
				else
					return "CDF_REAL4";
			}
		}
		else{
			string sEnc = row["enc"].as!string;
			short nBytes =  row["bytes"].as!short;

			switch(sEnc){
			case "byte":   return "CDF_INT1";
			case "ubyte":  return "CDF_UINT1";
			case "BEint":
			case "LEint":  return format!"CDF_INT%d"(nBytes);
			case "BEuint":
			case "LEuint": return format!"CDF_UINT%d"(nBytes);
			case "BEreal":
			case "LEreal": return format!"CDF_REAL%d"(nBytes);
			case "utf8":   return "CDF_UCHAR";
			default: break;
			}

		}
		enforce(false, format!"Can't determine data type for %s"(this.sName));
		return "";
	}

	void _setShape(R)(R row){
		int[] pShape = row["shape"].as!(int[]);

		enforce(pShape.length > 0, format!"Invalid variable shape for %s"(this.sName));

		if((pShape.length > 0)&&(pShape[0] == -1)) this.bRecVary = true;
		else this.bRecVary = false;

		this.nDims = to!int(pShape.length) - 1;

		if(pShape.length > 1){

			foreach(n; pShape[1..$]){
				if(n > 0)
					this.pSizes ~= [n];
			}
		}
	}
}


/* ************************************************************************* */

void writeVarsSkel(ref CdfVar[] pVars)
{

	writeln("\n#VARIABLEattributes\n");

	// Loop through all properties in all the variables 
	string[] pVarAttribs;
	foreach(ref var; pVars){
		foreach(ref attrib; var.pAttribs){
			if(attrib.sName.length == 0) 
				continue;
			if(!pVarAttribs.canFind(attrib.sName))
				pVarAttribs ~= [attrib.sName];
		}
	}

	foreach(s; pVarAttribs)
		writeln(format!"  \"%s\""(cdfProp(s)));

	writeln("
#variables

! No rVariables.

#zVariables");

	foreach(ref var; pVars){

		writeln("
! Variable         Data             Number                    Record    Dimension
! Name             Type             Elements  Dims  Sizes     Variance  Variances
! --------------   --------------   --------  ----  --------  --------  ---------");

		writeln(format!("  %-16s %-16s %-9s %-5s %-9s %-9s %-6s")(
			format!"\"%s\""(var.sName), var.sType, var.nElements, 
			var.pSizes.length, 
			(var.pSizes.length > 0) ? var.pSizes.map!(n=>to!string(n)).join(" ") : "", 
			var.bRecVary ? "T":"F", 
			(var.pSizes.length > 0) ? var.pSizes.map!(n=> (n > 0) ? "T" : "F").join(" ")	: "", 
		));

		writeln("
  ! Attribute      Data
  ! Name           Type             Value
  ! ------------   --------------   ---------------------");

		foreach(attr; var.pAttribs){
			writeln(format!"    %-13s %-16s { %s }"(
				format!"\"%s\""(attr.sName), attr.sType, attr.sValue
			));
		}
		writeln();

		if(!var.bRecVary && var.pNrvVals.length > 0){
			writeln("  ! NRV values follow...\n");

			for(int i = 0; i < var.pNrvVals.length; ++i){
				if(var.pNrvVals[i] == 0.0){
					writeln(format!"  [%d] = 0.0"(i+1));
				}
				else{
					double rExp = log10(fabs(var.pNrvVals[i]));
					if((rExp < 3.0)&&(rExp > -3.0))
						writeln(format!"  [%d] = %.4f"(i+1, var.pNrvVals[i]));
					else
						writeln(format!"  [%d] = %.6e"(i+1, var.pNrvVals[i]));
				}
			}
		}
	}
}

/* *************************************************************************** 
 * Check the given categories with the database, also if the cats string is
 * empty, just return everything (lower cased)
 */
/*
string[] _getDatasets(ref Connection conn, string sInst, string[] pSelSets)
{
	string[] pAllSets = setsByInst(conn, sInst.toUpper());

	if(pAllSets.length == 0)
		throw new Exception(format!("Instrument '%s' is unknown.")(sInst));

	if(pSelSets.length == 0)
		return pAllSets;

	foreach(sSet; pSelSets){
		if(! pAllSets.canFind(sSet)){
			errorf(format!(
				"'%s' is not a valid dataset for %s, expected one or "~
				"more of %s")(sSet, sInst.toUpper(), pSelSets.join(","))
			);
			enforce(false);
		}
	}

	return pSelSets;
}
*/

/* ************************************************************************ */

ushort _parsePktId(string sL0Id)
{
	ushort[] a;
	switch(sL0Id.startsWith("x","X","0x","0X")){
		case 1: sL0Id = sL0Id[1..$]; break;
		case 2: sL0Id = sL0Id[1..$]; break;
		case 3: sL0Id = sL0Id[2..$]; break;
		case 4: sL0Id = sL0Id[2..$]; break;
		default: break;
	}
	return to!ushort(sL0Id, 16);
}

