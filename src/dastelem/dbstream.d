// Copyright (C) 2025-2026 Chris Piker <chris-piker@uiowa.edu>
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

/++ Stream pre-parsed (Level 2) time-series table data from the database as a
 +  das2/das3 stream.
 +
 +  This is the L2 analog of the L0 packet reader (dastelem.dbase Lv0DbReader):
 +  instead of CCSDS packet blobs it reads typed SQL columns and emits one das
 +  stream packet per row.  The whole translation is driven by the tset_* and
 +  cal_frame_t metadata tables -- there are no telemetry decisions in this code,
 +  only a faithful mapping from (metadata + row data) to a legal das stream.
 +
 +  Milestone 1 scope: external rank-1 datasets, an internal geometric vector
 +  (e.g. a GSM 3-vector), multiple `use` roles per dimension, heterogeneous
 +  multi-dataset streams via a client-side k-way time merge, batch (time-sorted)
 +  output.  Real-time (-w) and das2 output are architected for but not built
 +  here.
 +
 +  Composition (reference+offset -> value, norm = magnitude, min/max/std_dev =
 +  aspects) is the CONSUMER's job, performed per-dimension by role.  This encoder
 +  never composes: it emits each variable tagged with its `use` and adds nothing.
 +
 +  AUTHOR: Chris Piker <chris-piker@uiowa.edu> via Claude Opus 4.8 (1M context)
 +/

module dastelem.dbstream;

import core.time:     dur, Duration, MonoTime;
import core.thread:   Thread;

import std.algorithm: canFind, countUntil, filter, map, sort;
import std.array:     appender, array, join, Appender;
import std.socket:    Socket, SocketSet;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.string:    representation, split, toUpper;
import std.typecons:  Rebindable;

import das3.log:       loglevel, debugf, infof, warnf, DASLOG_DEBUG;
import das3.time:      DasTime;
import das3.units:     Units, UNIT_US2000;
import das3.producer:  Property, PktBuf, ProdException, StreamExc,
                       StreamFmt, TagType, USE_HEAP, writeStreamHeader;

import dastelem.dbase: Answer, Connection, DBContentException, QueryParams,
                       Row, Value, as, asArray, query, rangify;
import dastelem.dbtime: TimeCoord, TimeKey, KeyVariant, TimeStore, timeStoreOf,
                       chooseVariant, keyLess;


/* ************************************************************************* */
/* Little utilities */

private string _s(in Value v){ return v.as!(string); }

private Property _toProp(Row row){
	return Property(
		row["pname"].as!string, row["ptype"].as!string,
		row["pval"].as!string, row["punits"].as!string,
		row["psep"].isNull ? "" : row["psep"].as!string
	);
}

/* Merge property lists; later entries override earlier ones by name.  Used to
 + layer dim -> var -> per-component overrides onto one das2 plane (das2 has no
 + grouping, so a plane carries the union, and duplicate attribute names are
 + illegal XML -> last write wins). */
private Property[] _mergeProps(Property[] pBase, Property[] pOver){
	Property[] pRet = pBase.dup;
	foreach(p; pOver){
		bool bFound = false;
		foreach(ref r; pRet) if(r.name == p.name){ r = p; bFound = true; break; }
		if(!bFound) pRet ~= p;
	}
	return pRet;
}

/* Render a das2.2 <properties .../> attribute block for a plane.  Names are
 + axis-prefixed (label -> yLabel) by Property.toXmlStr!v22(sAxis).  Mirrors
 + codec.d legacyProps but Property[]-based.  Empty list -> "". */
private string _legacyPropsV22(Property[] pProps, string sAxis, string sIndent){
	if(pProps.length == 0) return "";
	auto items = pProps.map!(p => p.toXmlStr!(StreamFmt.v22)(sAxis)).array;
	if(pProps.length < 3)
		return format!"%s<properties %s/>\n"(sIndent, items.join("  "));
	return format!"%s<properties\n%s  %s\n%s/>\n"(
		sIndent, sIndent, items.join(format!"\n%s  "(sIndent)), sIndent
	);
}

/* Recommended plot scheme from the set of coordinate axis letters.  Mirrors
 + config.d _recPlotScheme so L2 datasets get the same hint L1 datasets do. */
private string _plotScheme(string[] pAxes){
	string sBase;
	if(      ["r","θ","φ"].map!(s => pAxes.canFind(s)).array.all) sBase = "spherical";
	else if( ["φ","θ","a"].map!(s => pAxes.canFind(s)).array.all) sBase = "spherical";
	else if( ["ρ","φ","z"].map!(s => pAxes.canFind(s)).array.all) sBase = "cylindrical";
	else if( ["r","φ"    ].map!(s => pAxes.canFind(s)).array.all) sBase = "polar";
	else if( ["x","y","z"].map!(s => pAxes.canFind(s)).array.all) sBase = "cartesian3d";
	else sBase = "cartesian2d";
	return sBase;
}

private bool all(bool[] b){ foreach(v; b) if(!v) return false; return true; }

/* Coordinate plot-axis order, used to order <coord> elements and pick the
 + dataset plot scheme.  Matches dbstream/codec aCoOrder. */
private static immutable string[] aCoOrder = ["x","y","ρ","r","θ","φ","z","a"];


/* ************************************************************************* */
/* Output encoding derived from a backing-table column's SQL type.
 +
 + We preserve the source precision (float4 stays 4 bytes, not upcast to 8) so
 + the stream is both faithful and bandwidth-cheap.  Host is little-endian and
 + das clients byte-swap as needed, so everything goes out LE. */

enum PgKind { F4, F8, I2, I4, I8, BOOL, TXT, UNKNOWN }

struct ColEnc {
	PgKind kind = PgKind.UNKNOWN;
	string sEnc;     // das encoding token: LEreal | LEint | byte | utf8
	int    nBytes;   // itemBytes; -1 means variable length ({N}-prefixed utf8)
	string sFill;    // fill string for the <packet> header
	string sSelCast; // SQL cast appended to the column in the SELECT list, or ""
}

// Wire form of a boolean: one signed byte, 1/0, with -1 as fill.  das3 v3.0
// has no boolean encoding of its own, semantic="bool" on a byte is the form.
// The fill is stated numerically because a binary reader sees bytes, not the
// T/F/* glyphs a utf8 bool would use.
private enum byte BOOL_FILL = -1;

// information_schema.columns surface for one column.  udt_name carries the
// concrete storage type (float4/int8/...) and, for an array column, the element
// type prefixed with '_' (e.g. real[] -> data_type 'ARRAY', udt_name '_float4').
struct ColInfo { string dataType; string udtName; int charMaxLen = -1; }

// Resolve the per-element encoding from a column's udt_name.  Array columns map
// to their *element* encoding (the array-ness is tracked on the VarEmitter);
// itemBytes is therefore the element width either way.
ColEnc colEnc(ColInfo ci, string sCol = ""){
	string udt = (ci.dataType == "ARRAY" && ci.udtName.length && ci.udtName[0] == '_')
		? ci.udtName[1 .. $] : ci.udtName;
	ColEnc e;
	switch(udt){
	case "float4": e = ColEnc(PgKind.F4, "LEreal", 4, "NaN"); break;
	case "float8": e = ColEnc(PgKind.F8, "LEreal", 8, "NaN"); break;
	case "int2":   e = ColEnc(PgKind.I2, "LEint",  2, to!string(short.min)); break;
	case "int4":   e = ColEnc(PgKind.I4, "LEint",  4, to!string(int.min));   break;
	case "int8":   e = ColEnc(PgKind.I8, "LEint",  8, to!string(long.min));  break;
	case "bool":   e = ColEnc(PgKind.BOOL, "byte", 1, to!string(BOOL_FILL)); break;
	case "numeric":
		// Arbitrary-precision decimal; das has no such type, so it is read as
		// float8 via a cast in the SELECT (dpq2 can't hand us binary numeric
		// as a double).  Precision beyond ~16 digits is lost, which is the
		// same loss any plotting client would take anyway.
		e = ColEnc(PgKind.F8, "LEreal", 8, "NaN",
		           (ci.dataType == "ARRAY") ? "::float8[]" : "::float8");
		break;
	case "varchar":
	case "bpchar":
		// Bounded varchar(N) ships FIXED width on purpose: it is chosen for short
		// token-like fields, the trailing space pad costs little on the wire,
		// and clients strip it before display.  N is characters, used here as
		// bytes; a longer multi-byte UTF-8 value is truncated at a character
		// boundary in _writeStr.  Free text belongs in an unbounded column.
		if(ci.charMaxLen > 0){
			e = ColEnc(PgKind.TXT, "utf8", ci.charMaxLen, "");
			break;
		}
		goto case "text";
	case "text":
		// Unbounded text goes out as itemBytes="*" with NO valTerm, which in das3
		// v3.0 means every value carries a {N} byte-count prefix.  No terminator
		// has to be found that is absent from the data, so free text with spaces,
		// ';', quotes or newlines is fine.  A var-width string may only have the
		// empty fill; a NULL becomes "{0}".  PG text can't hold 0x00, the one byte
		// the {N} form forbids.
		e = ColEnc(PgKind.TXT, "utf8", -1, "");
		break;
	default:
		throw new DBContentException(format!(
			"Backing-table column '%s' type '%s' (udt %s) is not supported by the L2 reader"
		)(sCol, ci.dataType, ci.udtName));
	}
	return e;
}

unittest{
	// Bounded varchar keeps the fixed-width path; unbounded text and varchar go
	// out {N}-prefixed with the empty fill the das3 header rules require.
	ColEnc e = colEnc(ColInfo("character varying", "varchar", 6));
	assert(e.kind == PgKind.TXT && e.nBytes == 6 && e.sEnc == "utf8");
	e = colEnc(ColInfo("character varying", "varchar", -1));
	assert(e.kind == PgKind.TXT && e.nBytes < 0 && e.sFill == "");
	e = colEnc(ColInfo("text", "text", -1));
	assert(e.kind == PgKind.TXT && e.nBytes < 0 && e.sEnc == "utf8" && e.sFill == "");
	e = colEnc(ColInfo("ARRAY", "_float4", -1));
	assert(e.kind == PgKind.F4 && e.nBytes == 4 && e.sSelCast == "");
	e = colEnc(ColInfo("boolean", "bool", -1));
	assert(e.kind == PgKind.BOOL && e.nBytes == 1 && e.sEnc == "byte" && e.sFill == "-1");
	e = colEnc(ColInfo("numeric", "numeric", -1));
	assert(e.kind == PgKind.F8 && e.nBytes == 8 && e.sSelCast == "::float8");
	e = colEnc(ColInfo("ARRAY", "_numeric", -1));
	assert(e.kind == PgKind.F8 && e.sSelCast == "::float8[]");
}

// Tokenize a per-packet shape into its das index slots: slot 0 is the in-packet
// flag (1 -> '*', 0 -> '-'); inner slots are extents (N -> N, 0 -> '-', -1 ->
// '*' ragged).  SINGLE SOURCE OF TRUTH for the index across the codebase: the
// stream wire string, the dataset index=, and the -L listing gutter all derive
// from these tokens, so the views cannot drift.  Empty shape == rank-1 scalar.
// See the shape doc on tset_ds_var_t in level2.sql.
string[] shapeTokens(const(int)[] pShape){
	if(pShape.length == 0) return ["*"];
	string[] t = [ (pShape[0] != 0) ? "*" : "-" ];
	foreach(ext; pShape[1 .. $])
		t ~= (ext > 0) ? to!string(ext) : (ext < 0 ? "*" : "-");
	return t;
}

// das3 wire index string (the `;`-joined tokens).
string dasIndex(const(int)[] pShape){ return shapeTokens(pShape).join(";"); }

// Combine per-var shapes into the dataset's overall shape, element-wise: slot 0
// '*' if any var rides the packet stream; an inner slot takes the fixed extent
// if any var fixes it, '*' if only ragged, '-' if all degenerate.  Shared by the
// stream's dataset index= and the -L listing's dataset gutter.
int[] combineShapes(const(int[])[] shapes){
	int[] a;
	foreach(s; shapes){
		if(s.length > a.length) a.length = s.length;
		foreach(i, ext; s){
			if(i == 0){ if(ext != 0) a[0] = 1; }
			else if(ext > 0)                   a[i] = ext > a[i] ? ext : a[i];
			else if(ext < 0 && a[i] == 0)      a[i] = -1;
		}
	}
	if(a.length == 0) a = [1];
	return a;
}


/* ************************************************************************* */
/* One variable (a single param+use): pure row -> bytes, knows nothing about
 + streams beyond its own header fragment.  Composition is NOT done here. */

struct VarEmitter {
	string   sUse;        // das VarRole: center, reference, offset, norm, std_dev, ...
	string   sSemantic;   // datetime | integer | real | ...
	string   sUnits;
	short    nComps = 1;  // 1 for a scalar; component count for a vector
	bool     bVector;
	int[]    pShape;      // per-packet shape, slot 0 = in-packet flag (see level2.sql)
	string   sSystem;     // pre-formatted: system="cartesian"   (vector only)
	string   sDirs;       // pre-formatted: sysorder="0;1;2"     (vector only)
	string   sOps;        // pre-formatted <ops .../> element, "" for none
	Property[] pDas2Frm;  // frame, origin, surface, fixed: das2 only, das3 says these on <ops>
	bool     bFrmInStrm;  // das2: the frame props went in the stream header instead
	bool     bAnglesOnly; // spherical/centric w/o the radius: das3 units="" (das2 keeps sUnits)
	string   sIndex = "*";// das3 per-variable index= string, built from pShape
	string   sDataSrc = "col"; // col -> <packet>; seq -> <sequence>; vals -> <values>
	string[] pVardata;    // seq: [minval, interval]; vals: [v0..vN-1] (col: see pSrcCols)
	size_t   nItems = 1;  // scalars per packet for a col var = product(inner extents)*nComps
	string   sNumItems = "1"; // numItems= attr; "*" when an inner axis is ragged
	bool     bHighRank;   // has a non-trivial inner shape axis -> bulk stored in wire order
	ColEnc   enc;
	string[] pSrcCols;    // source column name(s), in component order (transient:
	                      // resolved to enc + pColIdx once table types are known)
	int[]    pColIdx;     // positions in the SELECT row, in dirs/component order
	Property[] pProps;    // var-level properties (incl. synthesized compLabel)

	// Array-column vectors: one source column whose per-row array carries all
	// nComps components (vs the multi-column model where each component is its
	// own scalar column).  pElemOrder[outputPos] = array element index feeding
	// that component (inverse of dirs); identity for dirs {0,1,2}.
	bool     bArrayCol;
	int[]    pElemOrder;
	string   sWarnId;     // "dataset/param" tag for per-row length warnings
	string[] pCnames;     // component labels (das2 splits a vector into named planes)

	void writeHeader(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt){
		string sShape = format!" index=\"%s\""(sIndex);
		// Strings are byte runs in das3, not a scalar semantic, and a <bytes>
		// variable can only be fed from packets
		bool bBytes = (sSemantic == "string");
		if(bBytes){
			pkt.writef!"    <bytes use=\"%s\"%s>\n"(sUse, sShape);
		}
		else if(bVector)
			pkt.writef!(
				"    <composite intern=\"%d\" use=\"%s\" semantic=\"%s\"%s units=\"%s\">\n"
			)(nComps, sUse, sSemantic, sShape, bAnglesOnly ? "" : sUnits);
		else
			pkt.writef!"    <scalar use=\"%s\" semantic=\"%s\"%s units=\"%s\">\n"(
				sUse, sSemantic, sShape, sUnits
			);

		if(pProps.length){
			pkt.write("      <properties>\n        ".representation);
			pkt.write(pProps.map!(p => p.toXmlStr!SF()).join("\n        ").representation);
			pkt.write("\n      </properties>\n".representation);
		}

		if(sOps.length) pkt.writef!"      %s\n"(sOps);

		// The source element depends on where the values live.  'col' rides in the
		// packet (<packet>); 'seq'/'vals' are dataset constants carried once in the
		// header (<sequence>/<values>) and broadcast over every packet.
		switch(sDataSrc){
		case "seq":
			// vardata = [minval, interval]; the count is implied by the index axis.
			pkt.writef!"      <sequence minval=\"%s\" interval=\"%s\" />\n"(
				pVardata[0], pVardata[1]);
			break;
		case "vals":
			pkt.write("      <values>".representation);
			pkt.write(pVardata.join(" ").representation);
			pkt.write("</values>\n".representation);
			break;
		default: // "col"
			// nBytes < 0 is {N}-prefixed utf8 (see colEnc), and deliberately has no
			// valTerm: an absent valTerm on itemBytes="*" is what selects the
			// length-prefix form in das3 v3.0.
			pkt.writef!"      <packet numItems=\"%s\" itemBytes=\"%s\" encoding=\"%s\" fill=\"%s\"/>\n"(
				sNumItems, enc.nBytes < 0 ? "*" : to!string(enc.nBytes), enc.sEnc, enc.sFill
			);
		}

		pkt.write((bBytes ? "    </bytes>\n" : bVector ? "    </composite>\n" : "    </scalar>\n").representation);
	}

	// Write this variable's value(s) for one row, in component order.  SQL NULL
	// becomes the typed fill so the byte width always matches the header.
	void writePacket(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt, Row row, string sTimeTag){
		// seq/vals vars are header constants -- nothing rides in the packet.
		if(sDataSrc != "col") return;

		if(bHighRank){
			// One source column: the whole bulk rides in a single array stored in
			// das3 wire order (innermost das axis last == PG's contiguous subscript),
			// so it streams in place with no transpose.  Expected element count is
			// product(inner extents)*nComps.
			if(pColIdx.length == 1){
				auto v = row[pColIdx[0]];
				if(v.isNull){ foreach(_; 0 .. nItems) _writeFill(pkt); return; }
				auto arr = v.asArray;
				if(arr.length != nItems)
					warnf("%s array column '%s' has %d values, expected %d at time=%s (%s)",
					      sWarnId, pSrcCols[0], arr.length, nItems, sTimeTag,
					      arr.length < nItems ? "filling the rest" : "ignoring the extras");
				foreach(p; 0 .. nItems){
					if(p < arr.length && !arr[p].isNull) _writeValue(pkt, arr[p]);
					else _writeFill(pkt);
				}
				return;
			}

			// Multi-column high-rank: one array column PER vector component, each
			// carrying product(inner extents) values.  Emit component-innermost
			// (contiguous) so the bytes match the single-column wire order exactly:
			// for each inner position, hop across the component columns in dirs
			// order (pColIdx is already dirs-ordered).  nInner = nItems / nComps.
			immutable size_t nInner = nItems / nComps;
			// Warn once per component on a wrong-length array (the single-column
			// rule); a whole-NULL column is a silently-absent component (all fill).
			foreach(c; 0 .. nComps){
				auto v = row[pColIdx[c]];
				if(v.isNull) continue;
				auto len = v.asArray.length;
				if(len != nInner)
					warnf("%s component column '%s' has %d values, expected %d at time=%s (%s)",
					      sWarnId, pSrcCols[c], len, nInner, sTimeTag,
					      len < nInner ? "filling the rest" : "ignoring the extras");
			}
			foreach(p; 0 .. nInner)
				foreach(c; 0 .. nComps){
					auto v = row[pColIdx[c]];
					if(v.isNull){ _writeFill(pkt); continue; }
					auto arr = v.asArray;
					if(p < arr.length && !arr[p].isNull) _writeValue(pkt, arr[p]);
					else _writeFill(pkt);
				}
			return;
		}

		if(bArrayCol){
			// One source column whose per-row array carries all components.
			auto v = row[pColIdx[0]];
			if(v.isNull){
				// Whole array absent -> every component filled.  This is a missing
				// measurement (like a NULL scalar), NOT a malformed array, so it is
				// filled silently; only wrong-LENGTH arrays warn below.
				foreach(_; 0 .. nComps) _writeFill(pkt);
				return;
			}
			auto arr = v.asArray;
			if(arr.length != nComps)
				warnf("%s array column '%s' has %d values, expected %d at time=%s "~
				      "(%s)", sWarnId, pSrcCols[0], arr.length, nComps, sTimeTag,
				      arr.length < nComps ? "filling the rest"
				                          : "ignoring the extras");
			foreach(p; 0 .. nComps){
				int k = pElemOrder[p];
				if(k < arr.length && !arr[k].isNull) _writeValue(pkt, arr[k]);
				else _writeFill(pkt);
			}
			return;
		}

		// Scalar, or multi-column vector: one DB value per component column.
		foreach(idx; pColIdx){
			auto v = row[idx];
			if(v.isNull) _writeFill(pkt);
			else _writeValue(pkt, v);
		}
	}

	private void _writeValue(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt, in Value v){
		final switch(enc.kind){
		case PgKind.F4: pkt.write(v.as!float);  break;
		case PgKind.F8: pkt.write(v.as!double); break;
		case PgKind.I2: pkt.write(v.as!short);  break;
		case PgKind.I4: pkt.write(v.as!int);    break;
		case PgKind.I8: pkt.write(v.as!long);   break;
		case PgKind.BOOL: _writeBool(pkt, v.as!bool ? 1 : 0); break;
		case PgKind.TXT: _writeStr(pkt, v.as!string); break;
		case PgKind.UNKNOWN:
			throw new ProdException(StreamExc.Server,
				"column type is not supported by the L2 reader");
		}
	}

	private void _writeBool(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt, byte b){
		ubyte[1] buf = [cast(ubyte)b];
		pkt.write(buf[]);
	}

	// Write a string either {N}-prefixed (enc.nBytes < 0) or as a fixed
	// enc.nBytes-wide utf8 field, space-padded or truncated -- the das
	// fixed-width text/time field convention.  N counts bytes, not characters.
	private void _writeStr(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt, string s){
		if(enc.nBytes < 0){
			pkt.writef!"{%d}"(s.length);
			pkt.write(s.representation);
			return;
		}
		char[] buf;
		buf.length = enc.nBytes;
		buf[] = ' ';
		size_t n = s.length < cast(size_t)enc.nBytes ? s.length : cast(size_t)enc.nBytes;
		// Don't split a multi-byte UTF-8 character, back up to its lead byte
		if(n < s.length) while((n > 0) && ((s[n] & 0xC0) == 0x80)) --n;
		buf[0 .. n] = s[0 .. n];
		pkt.write(buf.representation);
	}

	private void _writeFill(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt){
		final switch(enc.kind){
		case PgKind.F4: pkt.write(float.nan);  break;
		case PgKind.F8: pkt.write(double.nan); break;
		case PgKind.I2: pkt.write(short.min);  break;
		case PgKind.I4: pkt.write(int.min);    break;
		case PgKind.I8: pkt.write(long.min);   break;
		case PgKind.BOOL: _writeBool(pkt, BOOL_FILL); break;
		case PgKind.TXT: _writeStr(pkt, "");   break;  // all spaces, or {0}
		case PgKind.UNKNOWN:
			throw new ProdException(StreamExc.Server,
				"column type is not supported by the L2 reader");
		}
	}

	/* --- das2 (v2.2): data vectors split into named <y> planes; all values
	 + are real4/real8 (das2 has no integer type); NULL -> NaN. --------------- */

	string das2Type() const {
		return enc.kind == PgKind.F4 ? "little_endian_real4" : "little_endian_real8";
	}

	void writeHeaderV22(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt, string sParam,
	                                  Property[] pDimProps){
		string sType = das2Type();
		string sBase = (sUse == "center") ? sParam : sParam ~ "_" ~ sUse;
		// compLabel is the das3 vector-component label set; das2 splits into named
		// planes instead, so drop it here and label each plane by its component.
		Property[] pVarProps = pProps.filter!(p => p.name != "compLabel").array;
		if(bFrmInStrm) pVarProps = pVarProps.filter!(p => p.name != "frameInfo").array;
		if(bVector){
			foreach(c; 0 .. nComps){
				string sCname = (c < pCnames.length) ? pCnames[c] : format!"%d"(c);
				// das2 has no <ops>, so the frame can only ride along as properties
				Property[] pOver = [Property("label", sCname)];
				if(!bFrmInStrm) pOver ~= pDas2Frm;
				Property[] pPlane = _mergeProps(_mergeProps(pDimProps, pVarProps), pOver);
				pkt.writef!"  <y name=\"%s_%s\" type=\"%s\" units=\"%s\" >\n"(
					sBase, sCname, sType, sUnits);
				pkt.write(_legacyPropsV22(pPlane, "y", "    ").representation);
				pkt.write("  </y>\n".representation);
			}
		}
		else{
			Property[] pPlane = _mergeProps(pDimProps, pVarProps);
			pkt.writef!"  <y name=\"%s\" type=\"%s\" units=\"%s\" >\n"(
				sBase, sType, sUnits);
			pkt.write(_legacyPropsV22(pPlane, "y", "    ").representation);
			pkt.write("  </y>\n".representation);
		}
	}

	void writePacketV22(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt, Row row){
		if(sDataSrc != "col") return;  // seq/vals never reach das2 (dataset hard-stops)
		if(bArrayCol){
			auto v = row[pColIdx[0]];
			if(v.isNull){ foreach(_; 0 .. nComps) _das2Fill(pkt); return; }
			auto arr = v.asArray;
			foreach(p; 0 .. nComps){
				int k = pElemOrder[p];
				if(k < arr.length && !arr[k].isNull) _das2Val(pkt, arr[k]);
				else _das2Fill(pkt);
			}
			return;
		}
		foreach(idx; pColIdx){
			auto v = row[idx];
			if(v.isNull) _das2Fill(pkt);
			else _das2Val(pkt, v);
		}
	}

	private void _das2Val(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt, in Value v){
		final switch(enc.kind){
		case PgKind.F4: pkt.write(v.as!float);             break;
		case PgKind.F8: pkt.write(v.as!double);            break;
		case PgKind.I2: pkt.write(cast(double)v.as!short); break;
		case PgKind.I4: pkt.write(cast(double)v.as!int);   break;
		case PgKind.I8: pkt.write(cast(double)v.as!long);  break;
		case PgKind.BOOL: pkt.write(v.as!bool ? 1.0 : 0.0); break;  // das2 has no bool
		case PgKind.TXT:
		case PgKind.UNKNOWN:
			throw new ProdException(StreamExc.Server,
				"das2 has no representation for this column type");
		}
	}

	private void _das2Fill(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt){
		if(enc.kind == PgKind.F4) pkt.write(float.nan);
		else pkt.write(double.nan);
	}
}


/* ************************************************************************* */
/* One physical dimension (pdim): a <coord> or <data> element holding its
 + variables.  coord/axis only decide rendering, never composition. */

struct DimEmitter {
	string   sParam;     // name=
	string   sPhysDim;   // physDim=
	bool     bCoord;
	string   sAxis;      // axis= (coords only)
	int      iSeq;       // tset_ds_dim_t.seq -- orders coords sharing an axis
	bool     bAnnotation;// secondary coord on its axis: emit annotation=, not axis=
	bool     bEmit = true;// -P output selection; a datetime coord may be loaded for
	                     // time-ordering yet not emitted (das3 can drop coords)
	Property[] pProps;   // dimension-level properties
	VarEmitter[] pVars;  // in emit order == packet byte order

	// True if this dim carries the datetime variable -- the stream's time/<x>
	// axis.  Used to pick the das2 <x> plane and to break equal-seq coord ties.
	bool hasDatetime() const {
		foreach(ref var; pVars) if(var.sSemantic == "datetime") return true;
		return false;
	}

	void writeHeader(StreamFmt SF)(ref PktBuf!(USE_HEAP, SF) pkt){
		if(bCoord){
			// One coordinate per plot axis carries axis=; further coordinates on
			// the same axis are annotations (extra tick labels), per the das3
			// schema (das-basic-stream-v3.0.xsd: annotation, type PlotDirection).
			string sAxAttr = bAnnotation ? "annotation" : "axis";
			pkt.writef!"  <coord %s=\"%s\" name=\"%s\" physDim=\"%s\">\n"(
				sAxAttr, sAxis, sParam, sPhysDim
			);
		}
		else
			pkt.writef!"  <data name=\"%s\" physDim=\"%s\">\n"(
				sParam, sPhysDim
			);

		if(pProps.length == 1)
			pkt.writef!"    <properties>%s</properties>\n"(pProps[0].toXmlStr!SF());
		else if(pProps.length > 1){
			pkt.write("    <properties>\n      ".representation);
			pkt.write(pProps.map!(p => p.toXmlStr!SF()).join("\n      ").representation);
			pkt.write("\n    </properties>\n".representation);
		}

		foreach(ref var; pVars)
			var.writeHeader!SF(pkt);

		pkt.write((bCoord ? "  </coord>\n" : "  </data>\n").representation);
	}
}


/* ************************************************************************* */
/* One dataset (one backing table / one stream packet id).  Builds its |Hx|
 + header once and assembles a |Pd| packet per row. */

struct DsEmitter {
	string   sName;       // <dataset name=>
	short    l2id;        // |Hx| / |Pd| packet id
	string   sTable;      // schema-qualified backing table
	string   sPlot;       // cartesian2d, ...
	int      nRank = 1;   // index slot count, computed from member-var shapes
	string   sIndex = "*";// <dataset index=>, element-wise combine of var shapes
	Property[] pProps;    // dataset-level properties
	DimEmitter[] pCoords; // coordinate dims, in plot-axis order
	DimEmitter[] pData;   // data dims, in seq order

	string   sTimeCol;    // column (or SQL value expr) for SELECT/ORDER/range
	string   sTimeUnits;  // das units of the time column (e.g. "TT2000")
	string   sTimePdim;   // physDim of the time coord (das2 <x> plane name)
	string[] pQueryCols;  // SELECT column list (name order)
	int      iTimeCol;    // index of sTimeCol within pQueryCols
	TimeStore eTimeStore; // comparison/value store, resolved from the column type
	bool     bTimeIsTt2k; // the exact-integer tt2k path
	TimeCoord timeCoord;  // bound formatting + cross-table comparison key

	// Properties for the das2 <x> plane: the datetime coordinate dim's props plus
	// its datetime variable's props (var overrides dim by name).  The offset var
	// (e.g. a composed time offset) is folded into x and contributes no props.
	private Property[] _xPlaneProps(){
		foreach(ref dim; pCoords)
			foreach(ref var; dim.pVars)
				if(var.sSemantic == "datetime")
					return _mergeProps(
						dim.pProps,
						var.pProps.filter!(p => p.name != "compLabel").array
					);
		return [];
	}

	// The one framed vector whose components are every das2 <y> plane, else
	// null.  das2 properties cascade, so its frame can go in the stream header.
	VarEmitter* das2SoleFrame(){
		VarEmitter*[] aY;
		foreach(ref dim; pCoords)
			if(!dim.hasDatetime && dim.bEmit) foreach(ref var; dim.pVars) aY ~= &var;
		foreach(ref dim; pData)
			if(dim.bEmit) foreach(ref var; dim.pVars) aY ~= &var;
		if((aY.length == 1) && aY[0].bVector && aY[0].pDas2Frm.length) return aY[0];
		return null;
	}

	ubyte[] buildHeader(StreamFmt SF)(){
		PktBuf!(USE_HEAP, SF) pkt;
		pkt.tag(TagType.Hx, l2id);

	static if(SF == StreamFmt.v30){
		pkt.writef!"\n<dataset name=\"%s\" plot=\"%s\" rank=\"%d\" index=\"%s\">\n"(
			sName, sPlot, nRank, sIndex
		);

		if(pProps.length){
			pkt.write("  <properties>\n".representation);
			foreach(ref prop; pProps)
				pkt.writef!"    %s\n"(prop.toXmlStr!SF());
			pkt.write("  </properties>\n".representation);
		}

		foreach(ref dim; pCoords) if(dim.bEmit) dim.writeHeader!SF(pkt);
		foreach(ref dim; pData)   if(dim.bEmit) dim.writeHeader!SF(pkt);

		pkt.write("</dataset>\n".representation);
	}
	else {  // das2.2: a flat <packet> of planes -- <x> (time, us2000) then <y>s.
		pkt.write("\n<packet>\n".representation);
		// <x>: the time coordinate, carrying the time dim + datetime-var props
		// pushed down to the x plane (axis-prefixed -> xLabel etc.).
		pkt.writef!"  <x name=\"%s\" type=\"little_endian_real8\" units=\"us2000\" >\n"(
			sTimePdim
		);
		pkt.write(_legacyPropsV22(_xPlaneProps(), "x", "    ").representation);
		pkt.write("  </x>\n".representation);
		// das2 has a single independent axis (the <x> above, the datetime coord).
		// Every other coordinate -- e.g. a position X -- has no das2 <x> slot, so
		// it demotes to <y> planes exactly like data (a vector splits into named
		// component planes).  Emit those secondary coords first, then the data;
		// the packet byte order below matches this exactly.
		foreach(ref dim; pCoords)
			if(!dim.hasDatetime && dim.bEmit)
				foreach(ref var; dim.pVars)
					var.writeHeaderV22!SF(pkt, dim.sParam, dim.pProps);
		foreach(ref dim; pData)
			if(dim.bEmit)
				foreach(ref var; dim.pVars)
					var.writeHeaderV22!SF(pkt, dim.sParam, dim.pProps);
		pkt.write("</packet>\n".representation);
	}
		return pkt.bytes().dup;
	}

	ubyte[] buildPacket(StreamFmt SF)(Row row){
		PktBuf!(USE_HEAP, SF) pkt;
		pkt.tag(TagType.Pd, l2id);
	static if(SF == StreamFmt.v30){
		// Row time, only for the per-row array-length warning message.  Formatted
		// via the time coord so it works for any time-column type (tt2k int8,
		// us2000/MJ1958 float8, UTC string), not just int8.
		string sTimeTag = row[iTimeCol].isNull ? "(null)" : timeCoord.boundOfRow(row);
		// Byte order MUST match header element order: emitted coords then data.
		foreach(ref dim; pCoords) if(dim.bEmit) foreach(ref var; dim.pVars) var.writePacket!SF(pkt, row, sTimeTag);
		foreach(ref dim; pData)   if(dim.bEmit) foreach(ref var; dim.pVars) var.writePacket!SF(pkt, row, sTimeTag);
	}
	else {  // das2.2: x (time as us2000 double) then the y-plane values.
		// If the column is already us2000 (a PG timestamp, converted in SQL, or a
		// us2000 float8), emit it raw -- no DasTime round-trip.  Otherwise convert.
		if(eTimeStore == TimeStore.f8epoch && sTimeUnits == "us2000")
			pkt.write(row[iTimeCol].as!double);
		else
			pkt.write(UNIT_US2000.convert(timeCoord.dtOf(row)));
		// Secondary coords demoted to <y> -- same order as the header above.
		foreach(ref dim; pCoords)
			if(!dim.hasDatetime && dim.bEmit)
				foreach(ref var; dim.pVars)
					var.writePacketV22!SF(pkt, row);
		foreach(ref dim; pData)
			if(dim.bEmit)
				foreach(ref var; dim.pVars)
					var.writePacketV22!SF(pkt, row);
	}
		return pkt.bytes().dup;
	}
}


/* ************************************************************************* */
/* A single backing table read as a paginated, bounded, half-open range of
 + rows.  This is the L2 analog of Lv0DbReader but typed-column and single
 + table -- the k-way merge that interleaves datasets lives in DbStreamer.
 +
 + Pagination: the first page is `time >= $beg AND time < $end ORDER BY time
 + LIMIT page`; continuation is `time > $lastSeen AND time < $end`.  The page
 + size is a CEILING; we emit whatever a query returns.  The strict ">"
 + continuation skips rows that share the exact time of a page's final row when
 + a tie straddles a page boundary; harmless for the per-table-unique time
 + columns in scope, noted for the future.
 +
 + All time handling (bound formatting, continuation, the cross-table key) is
 + delegated to TimeCoord, so this struct is unit-agnostic. */

struct TableReader {
	Connection _conn;
	size_t  iEmitter;     // which DsEmitter assembles this table's packets
	string  _sCols;       // SELECT column list
	string  _sTable;      // schema-qualified backing table
	string  _sTcol;       // time column name (ORDER BY / WHERE)
	TimeCoord _tc;        // time-column bound formatting + comparison key
	KeyVariant _keyVar;   // stream-wide comparison-key variant
	int     _nPage;       // page LIMIT; a short page means the table is drained

	string  _sBegBound;   // lower bound for the first page (inclusive)
	string  _sEndBound;   // upper bound (exclusive)
	string  _sLastBound;  // continuation lower bound (exclusive)
	bool    _bFirst = true;

	Rebindable!(immutable Answer) _ans;  // current page; keeps its Rows alive
	size_t  _nRows;
	size_t  _iRow;
	bool    _exhausted;   // table drained for this range

	this(Connection conn, size_t iEmit, string sCols, string sTable, string sTcol,
	     TimeCoord tc, KeyVariant keyVar, DasTime dtBeg, DasTime dtEnd, int nPage)
	{
		_conn = conn;
		iEmitter = iEmit;
		_sCols = sCols; _sTable = sTable; _sTcol = sTcol;
		_tc = tc; _keyVar = keyVar; _nPage = nPage;
		_sBegBound = tc.boundOf(dtBeg);
		_sEndBound = tc.boundOf(dtEnd);
		_exhausted = (dtEnd <= dtBeg);
	}

	private string _sql(string op) const {
		string cast_ = _tc.sqlCast();
		return format!(
			"select %s from %s where %s %s $1%s and %s < $2%s order by %s limit %d"
		)(_sCols, _sTable, _sTcol, op, cast_, _sTcol, cast_, _sTcol, _nPage);
	}

	private void _refill(){
		QueryParams p;
		p.query(_sql(_bFirst ? ">=" : ">"), _bFirst ? _sBegBound : _sLastBound,
		        _sEndBound);
		_ans = _conn.execParams(p);
		_bFirst = false;
		_nRows = _ans.length;
		_iRow = 0;
		// A short page means we reached the end of the table for this range, so
		// no further re-query is needed (avoids a trailing empty round-trip).
		if(_nRows < _nPage) _exhausted = true;
		if(_nRows == 0) return;
		_sLastBound = _tc.boundOfRow(_ans[_nRows - 1]);
	}

	// True if a head row is available, refilling across page boundaries.
	bool hasHead(){
		while(_iRow >= _nRows){
			if(_exhausted) return false;
			_refill();
			if(_nRows == 0) return false;
		}
		return true;
	}

	TimeKey headKey(){ return _tc.keyOf(_ans[_iRow], _keyVar); }
	Row  head(){ return _ans[_iRow]; }
	void popHead(){ ++_iRow; }

	/* --- live (-w) support ------------------------------------------------
	 + Real-time uses pollLive() instead of the hasHead()/_refill() path.  It
	 + re-queries rows past the high-water (>= beg until the first row is seen,
	 + then > last-seen) up to one page, and -- unlike _refill -- NEVER marks the
	 + table exhausted: a short or empty page just means "nothing more right
	 + now", and more rows may arrive on a later NOTIFY.  Iterate the returned
	 + page with hasCurrent()/head()/popHead(); pageFull() distinguishes a
	 + drained tail (short page) from a possible continuation (full page). */

	bool _bSeen;   // at least one row read -> _sLastBound (high-water) is valid

	bool pollLive(){
		QueryParams p;
		if(_bSeen) p.query(_sql(">"),  _sLastBound, _sEndBound);
		else       p.query(_sql(">="), _sBegBound,  _sEndBound);
		_ans = _conn.execParams(p);
		_nRows = _ans.length;
		_iRow = 0;
		if(_nRows == 0) return false;
		_bSeen = true;
		_sLastBound = _tc.boundOfRow(_ans[_nRows - 1]);
		return true;
	}

	bool hasCurrent() const { return _iRow < _nRows; }
	bool pageFull()   const { return _nRows == _nPage; }
}


/* ************************************************************************* */
/* The orchestrator + stream framer.  Output range yielding ubyte[]: the first
 + element is |Sx| plus every |Hx|; each subsequent element is one |Pd| packet,
 + emitted in global time order across all datasets (batch k-way merge). */

enum int DEFAULT_PAGE = 1000;

// One queued real-time packet plus the data time (UNIT_US2000) used to pace it
// out under -r.  us is 0 and unused unless -r is active.
private struct RtPkt { ubyte[] bytes; double us; }

struct DbStreamer(StreamFmt SF) {
private:
	Connection   _conn;
	Property[]   _strmProps;
	DsEmitter[]  _emitters;
	TableReader[] _readers;
	ubyte[]      _outBuf;
	bool         _headerSent;

	// Real-time state.  _bWait (-w) is live re-query; _bRealTime (-r) is
	// natural-cadence pacing -- orthogonal, mirroring the L1 reader.  _rtQueue
	// holds packets assembled but not yet handed out (live path); the socket/set
	// are cached so we dup the connection fd once, not per wait.
	bool         _bWait;
	bool         _bRealTime;
	bool         _caughtUp;
	RtPkt[]      _rtQueue;
	Socket       _rtSocket;
	SocketSet    _rtSet;

	// -r pacing: anchor wall-clock to the first emitted packet's data time, then
	// sleep each later packet out at its natural cadence (1x).  Mirrors L1's
	// Lv0DbReader; a faster-than-real --rate multiplier is future work for both
	// readers.
	bool         _hasT0;
	double       _usFirst;     // UNIT_US2000 of the first emitted packet's time
	MonoTime     _mtFirst;     // wall clock at the first emitted packet
	immutable Duration _durMinSleep = dur!"msecs"(100);

public:

	this(
		Connection conn, string sColl, string sInst, string[] pDs, string[] pParam,
		DasTime dtBeg, DasTime dtEnd, float rPad, bool bWait, bool bRealTime
	){
		_conn = conn;

		// -w (live re-query) and -r (natural-cadence pacing) are orthogonal,
		// mirroring the L1 reader: -r alone paces a finite batch replay and stops;
		// -w alone tails live as fast as data arrives; -r -w tails live, paced.
		_bWait     = bWait;
		_bRealTime = bRealTime;

		string sSchema = _readSchema(sColl);
		_strmProps = _readStreamProps(sColl);

		// (dataset, instance) -> backing table + l2id, in stream order.
		auto pDsInst = _readDsInstances(sColl, sInst, pDs);

		// Properties keyed for assembly into the emitters.
		auto mDsProps  = _readDsProps(sColl, pDs);
		auto mDimProps = _readDimProps(sColl, pDs);
		auto mVarProps = _readVarProps(sColl, pDs);

		// The big variable+dimension+frame query builds the dims and vars.
		_buildEmitters(sColl, sSchema, pDs, pParam, pDsInst,
		               mDsProps, mDimProps, mVarProps);

		// HARD STOP on structural errors (Dude, ground-processing policy): a
		// dataset the reader cannot emit is a metadata/configuration fault, and on
		// a ground system a silently-short stream is worse than a loud failure --
		// the missing data "just doesn't show up", whereas a thrown exception
		// becomes a client-visible |Ex| (a server error that gets attention).  So
		// anything wrong at STARTUP (no vars, no time coord, unsupported column
		// type, das2-incompatible dataset) throws here and aborts the whole pull;
		// use -D to scope to the datasets you want, or fix the tset_* metadata.
		// (Per-ROW data faults -- NULLs, wrong-length arrays -- still fill+warn and
		// keep streaming; see VarEmitter.writePacket.  Startup = structural = stop;
		// row-time = data = continue.)
		foreach(ref ds; _emitters){
			if(!_hasAnyVar(ds))
				throw new DBContentException(format!(
					"Dataset '%s' (l2id %d) has no variables registered in "~
					"tset_ds_var_t"
				)(ds.sName, ds.l2id));
			if(!_hasTimeCoord(ds))
				throw new DBContentException(format!(
					"Dataset '%s' (l2id %d) has no datetime coordinate; this reader "~
					"requires a time axis"
				)(ds.sName, ds.l2id));
		}

		// Resolve encodings from the backing-table column types, finalize each
		// dataset's SELECT/packing order, and build its time-coordinate
		// descriptor.  Any failure here (unsupported column type, etc.) is
		// structural -> it propagates out and aborts the pull.
		double dPad = rPad < 0 ? -rPad : rPad;
		DasTime dtB = dtBeg + (-dPad);   // pad the range so line data renders
		DasTime dtE = dtEnd + dPad;      // cleanly to the plot edges
		foreach(ref ds; _emitters){
			auto mColType = _readColTypes(ds.sTable);
			_resolveEncodings(ds, mColType);
			_finalizeQueryCols(ds);
			// Store/units/isTt2k were resolved on the emitter by _resolveTimeCol
			// (sTimeCol may now be a SQL expression, so don't re-look-it-up).
			ds.timeCoord = TimeCoord(
				Units(ds.sTimeUnits), ds.eTimeStore, ds.iTimeCol, ds.bTimeIsTt2k
			);
			static if(SF == StreamFmt.v22) _checkDas2Compat(ds);
			else                           _checkDas3Compat(ds);
		}

		// One comparison-key variant for the whole stream: raw native compare
		// when every table shares one integer/float epoch (the all-tt2k case,
		// exact and conversion-free), DasTime when units actually differ.
		TimeCoord[] pCoords;
		foreach(ref ds; _emitters) pCoords ~= ds.timeCoord;
		KeyVariant keyVar = chooseVariant(pCoords);

		// One TableReader per dataset (batch merge and live feed alike).
		foreach(i, ref ds; _emitters)
			_readers ~= TableReader(
				_conn, i, ds.pQueryCols.join(","), ds.sTable, ds.sTimeCol,
				ds.timeCoord, keyVar, dtB, dtE, DEFAULT_PAGE
			);

		// Real-time: LISTEN on every table BEFORE any data query (the catch-up
		// drain runs on the first popFront), so NOTIFYs fired during catch-up are
		// not lost.  The channel matches trig_notify: the schema-qualified,
		// quoted table name (ds.sTable is already "schema.table").
		if(_bWait)
			foreach(ref ds; _emitters)
				_conn.exec(format!`listen "%s";`(ds.sTable));

		// Prime the range: first element is the stream header + all dataset
		// headers, emitted up front before any data.
		_outBuf = _buildStreamHead();
		_headerSent = true;
	}

	/* --- range interface ------------------------------------------------- */

	@property ubyte[] front(){ return _outBuf[]; }

	@property bool empty(){ return _outBuf.length == 0; }

	void popFront(){
		if(_bWait){ _popFrontRealtime(); return; }

		// Batch strict k-way merge: emit the globally-earliest head row.  A
		// drained-but-not-exhausted reader refills inside hasHead() before its
		// key is considered, so the min is always correct.
		size_t  iMin = size_t.max;
		TimeKey kMin;  // unused until iMin is set
		foreach(i, ref rdr; _readers){
			if(!rdr.hasHead()) continue;
			TimeKey k = rdr.headKey();
			if(iMin == size_t.max || keyLess(k, kMin)){ kMin = k; iMin = i; }
		}

		if(iMin == size_t.max){ _outBuf = []; return; }  // all readers drained

		auto pEmit = &_emitters[_readers[iMin].iEmitter];
		Row row = _readers[iMin].head();
		if(_bRealTime) _paceUs(UNIT_US2000.convert(pEmit.timeCoord.dtOf(row)));
		_outBuf = pEmit.buildPacket!SF(row);
		_readers[iMin].popHead();
	}

private:

	/* --- real-time (-w) feed --------------------------------------------- */

	/* Arrival-order discipline (vs the batch strict merge): emit a table's new
	 + rows the instant its NOTIFY fires; cross-dataset out-of-order is fine
	 + (different plots).  Never block the fast table on the slow one.  Sequence:
	 +   1. (ctor) |Sx| + all |Hx| up front, then LISTEN on every table.
	 +   2. (first popFront) catch-up: drain each table to its current end.
	 +   3. (then) block on the connection socket; on a NOTIFY, re-query every
	 +      table past its high-water and emit.  NOTIFY is only a doorbell -- the
	 +      `> hw` re-query is the truth, so we are immune to per-statement firing
	 +      (one signal per multi-row insert) and to Postgres notify coalescing. */

	void _popFrontRealtime(){
		// Refill if nothing is ready: first the catch-up drain (history up to each
		// table's current end), then block for live rows -- each appends to the
		// queue.  Under -w the stream never ends on its own (END defaults to
		// 'forever'); it runs until the client/process stops.
		if(_rtQueue.length == 0 && !_caughtUp){ _drainCatchup(); _caughtUp = true; }
		while(_rtQueue.length == 0)
			_waitAndPoll();

		// Hand out one packet, paced to its natural cadence under -r.
		RtPkt pkt = _rtQueue[0];
		_rtQueue = _rtQueue[1 .. $];
		if(_bRealTime) _paceUs(pkt.us);
		_outBuf = pkt.bytes;
	}

	// Queue every page a reader returns until it yields a short page (== reached
	// the current end of the table).  Each packet carries its data time so -r
	// can pace it at hand-out (sleeping here would stall the drain instead).
	void _drainReader(ref TableReader rdr){
		auto pEmit = &_emitters[rdr.iEmitter];
		for(;;){
			bool got = rdr.pollLive();
			while(rdr.hasCurrent()){
				Row row = rdr.head();
				double us = _bRealTime ? UNIT_US2000.convert(pEmit.timeCoord.dtOf(row)) : 0;
				_rtQueue ~= RtPkt(pEmit.buildPacket!SF(row), us);
				rdr.popHead();
			}
			if(!got || !rdr.pageFull()) break;
		}
	}

	// Sleep so the current packet emits at its natural cadence relative to the
	// first one (-r).  1x only; a --rate multiplier is future work.  The 100ms
	// floor avoids churning on sub-cadence gaps (mirrors L1's _durMinSleep).
	void _paceUs(double us){
		if(!_hasT0){ _usFirst = us; _mtFirst = MonoTime.currTime(); _hasT0 = true; return; }
		Duration durExpect = dur!"usecs"(cast(long)(us - _usFirst));
		Duration durSleep  = durExpect - (MonoTime.currTime() - _mtFirst);
		if(durSleep > _durMinSleep) Thread.sleep(durSleep);
	}

	void _drainCatchup(){
		foreach(ref rdr; _readers) _drainReader(rdr);
	}

	// Block until a NOTIFY arrives, then re-poll all tables.  Polling every
	// reader (not just the signaled one) keeps us correct under coalesced or
	// missed notifies -- the re-query, not the signal, is the source of truth.
	void _waitAndPoll(){
		if(_rtSocket is null){ _rtSocket = _conn.socket(); _rtSet = new SocketSet; }

		for(;;){
			// getNextNotify() consumes input internally; drain all queued ones.
			bool rang = false;
			while(_conn.getNextNotify() !is null) rang = true;
			if(rang) break;
			// Nothing pending: wait for the socket to become readable.
			_rtSet.reset();
			_rtSet.add(_rtSocket);
			_rtSocket.select(_rtSet, null, null, dur!"seconds"(60));
		}

		foreach(ref rdr; _readers) _drainReader(rdr);
	}

	/* --- metadata reads -------------------------------------------------- */

	string _readSchema(string sColl){
		QueryParams p;
		p.query("select dbschema from tset_t where collection = $1", sColl);
		auto a = _conn.execParams(p);
		if(a.length == 0)
			throw new DBContentException(format!"Collection '%s' not found"(sColl));
		return _s(a[0][0]);
	}

	Property[] _readStreamProps(string sColl){
		QueryParams p;
		p.query(
			"select pname,ptype,pval,punits,psep from tset_prop_t where collection = $1"~
			" order by pname", sColl
		);
		return _conn.execParams(p).rangify().map!(r => _toProp(r)).array;
	}

	struct DsInst { string dataset; string instance; short l2id; string table; }

	DsInst[] _readDsInstances(string sColl, string sInst, string[] pDs){
		QueryParams p;
		string sSel = "select dataset,instance,l2id,datable from tset_ds_inst_t ";
		string sOrd = " order by dataset, instance";
		string sFilt = "where collection = $1";
		if(pDs.length) sFilt ~= format!" and dataset in ('%s')"(pDs.join("','"));
		if(sInst.length){
			sFilt ~= " and instance = $2";
			p.query(sSel ~ sFilt ~ sOrd, sColl, sInst);
		}
		else
			p.query(sSel ~ sFilt ~ sOrd, sColl);

		DsInst[] pRet;
		foreach(row; _conn.execParams(p).rangify())
			pRet ~= DsInst(_s(row[0]), _s(row["instance"]),
			               row["l2id"].as!short, _s(row["datable"]));
		if(pRet.length == 0)
			throw new DBContentException(format!(
				"No datasets found for collection '%s'"
			)(sColl));
		return pRet;
	}

	Property[][string] _readDsProps(string sColl, string[] pDs){
		QueryParams p;
		string sFilt = pDs.length ? format!" and dataset in ('%s')"(pDs.join("','")) : "";
		p.query(
			"select dataset,pname,ptype,pval,punits,psep from tset_ds_prop_t"~
			" where collection = $1"~ sFilt ~" order by dataset,pname", sColl
		);
		Property[][string] m;
		foreach(row; _conn.execParams(p).rangify())
			m[_s(row["dataset"])] ~= _toProp(row);
		return m;
	}

	// Keyed "dataset\x1fparam".
	Property[][string] _readDimProps(string sColl, string[] pDs){
		QueryParams p;
		string sFilt = pDs.length ? format!" and dataset in ('%s')"(pDs.join("','")) : "";
		p.query(
			"select dataset,param,pname,ptype,pval,punits,psep from tset_ds_dim_prop_t"~
			" where collection = $1"~ sFilt ~" order by dataset,param,pname", sColl
		);
		Property[][string] m;
		foreach(row; _conn.execParams(p).rangify())
			m[_s(row["dataset"])~"\x1f"~_s(row["param"])] ~= _toProp(row);
		return m;
	}

	// Keyed "dataset\x1fparam\x1fuse".
	Property[][string] _readVarProps(string sColl, string[] pDs){
		QueryParams p;
		string sFilt = pDs.length ? format!" and dataset in ('%s')"(pDs.join("','")) : "";
		p.query(
			"select dataset,param,use,pname,ptype,pval,punits,psep from tset_ds_var_prop_t"~
			" where collection = $1"~ sFilt ~" order by dataset,param,use,pname", sColl
		);
		Property[][string] m;
		foreach(row; _conn.execParams(p).rangify())
			m[_s(row["dataset"])~"\x1f"~_s(row["param"])~"\x1f"~_s(row["use"])] ~= _toProp(row);
		return m;
	}

	ColInfo[string] _readColTypes(string sQualTable){
		// sQualTable is "schema.table"; split for information_schema.
		auto parts = sQualTable.split(".");
		string sSchema = parts.length > 1 ? parts[0] : "public";
		string sTable  = parts.length > 1 ? parts[1] : parts[0];
		QueryParams p;
		p.query(
			"select column_name, data_type, udt_name, character_maximum_length"~
			" from information_schema.columns"~
			" where table_schema = $1 and table_name = $2", sSchema, sTable
		);
		ColInfo[string] m;
		foreach(row; _conn.execParams(p).rangify()){
			int nLen = row["character_maximum_length"].isNull
				? -1 : row["character_maximum_length"].as!int;   // binary int4
			m[_s(row["column_name"])] =
				ColInfo(_s(row["data_type"]), _s(row["udt_name"]), nLen);
		}
		return m;
	}

	/* --- emitter construction -------------------------------------------- */

	void _buildEmitters(
		string sColl, string sSchema, string[] pDs, string[] pParam,
		DsInst[] pDsInst,
		Property[][string] mDsProps, Property[][string] mDimProps,
		Property[][string] mVarProps
	){
		// One DsEmitter per (dataset, instance).  Milestone 1 supports a single
		// instance per dataset (multi-instance is blocked on the l2id-uniqueness
		// schema fix; see bug_l2id_stream_uniqueness.md).
		size_t[string] mEmitIdx;  // dataset -> emitter index (single instance)
		foreach(di; pDsInst){
			if(di.dataset in mEmitIdx)
				throw new ProdException(StreamExc.Server, format!(
					"Dataset '%s' has multiple instances; multi-instance streams "~
					"are not yet supported (l2id uniqueness, see bug doc)"
				)(di.dataset));
			DsEmitter ds;
			ds.sName  = di.dataset;
			ds.l2id   = di.l2id;
			ds.sTable = format!"%s.%s"(sSchema, di.table);
			ds.pProps = mDsProps.get(di.dataset, []);
			mEmitIdx[di.dataset] = _emitters.length;
			_emitters ~= ds;
		}

		// The big variable query: each row is one (dataset, param, use) variable
		// joined to its dimension and (if any) coordinate frame.
		QueryParams p;
		string sSel =
"select dataset, coord, pdim, param, axis, seq, use, datasrc, semantic,"~
" vardata, units, comps, shape, cnames::text[] as cnames, frame, compsys, dirs,"~
" spkfrm, refbody, bodyfixed, summary, origin, surface from tset_ds_var_t"~
" left join tset_ds_dim_t using (collection,dataset,param)"~
" left join cal_frame_t using (frame) where collection = $1";
		if(pDs.length)    sSel ~= format!" and dataset in ('%s')"(pDs.join("','"));
		// -P selects which params to OUTPUT, but the datetime coord is always loaded
		// -- this reader orders/queries on the time column, so it must be present
		// even when -P drops it from the output (bEmit below gates emission).
		if(pParam.length) sSel ~= format!(
			" and (param in ('%s') or semantic = 'datetime')"
		)(pParam.join("','"));
		sSel ~= " order by dataset, coord desc, seq, use";
		p.query(sSel, sColl);

		// Track the current dim per dataset so consecutive var rows accrete.
		foreach(row; _conn.execParams(p).rangify()){
			string sDs = _s(row["dataset"]);
			if(!(sDs in mEmitIdx)) continue;  // dataset has no instance row
			DsEmitter* pDsE = &_emitters[mEmitIdx[sDs]];

			string sParam = _s(row["param"]);
			bool   bCoord = !row["coord"].isNull && row["coord"].as!bool;

			// Find or create the dim within this dataset's coord/data bucket.
			DimEmitter* pDim = _findOrAddDim(pDsE, sParam, bCoord);
			if(pDim.sParam.length == 0){
				pDim.sParam   = sParam;
				pDim.sPhysDim = _s(row["pdim"]);
				pDim.bCoord   = bCoord;
				if(!row["axis"].isNull) pDim.sAxis = _s(row["axis"]);
				pDim.iSeq     = row["seq"].isNull ? 0 : row["seq"].as!int;
				// Emit iff no -P filter, or this param is in it.  A datetime coord
				// loaded only to satisfy time-ordering (not named in -P) gets
				// bEmit=false and is queried but not written to the stream.
				pDim.bEmit    = (pParam.length == 0) || pParam.canFind(sParam);
				pDim.pProps   = mDimProps.get(sDs~"\x1f"~sParam, []);
			}

			VarEmitter var;
			var.sUse      = _s(row["use"]);
			var.sSemantic = _s(row["semantic"]);
			var.sUnits    = row["units"].isNull ? "" : _s(row["units"]);
			var.pProps    = mVarProps.get(sDs~"\x1f"~sParam~"\x1f"~var.sUse, []);
			// All datetimes are affine (points), not just the time coordinate
			if(var.sSemantic == "datetime") var.sOps = `<ops kind="point"/>`;

			// Vector vs scalar.  A vector carries its components internally; it is
			// NOT an extra dataset index.  Component source columns are read in
			// `dirs` (sysorder) order.
			short nComps = row["comps"].isNull ? 1 : row["comps"].as!short;
			var.pShape   = row["shape"].isNull ? [] : row["shape"].as!(int[]);
			var.sDataSrc = row["datasrc"].isNull ? "col" : _s(row["datasrc"]);

			// das3 index= string (shared dasIndex, the single source of truth) +
			// per-packet item count.  bHighRank == an inner axis has a real extent
			// (fixed or ragged); a merely-degenerate inner axis (0 -> '-') stays a
			// scalar.  See the shape doc on tset_ds_var_t in level2.sql.
			var.sIndex = dasIndex(var.pShape);
			{
				size_t nItems = nComps;
				bool bRagged = false;
				if(var.pShape.length > 1)
					foreach(ext; var.pShape[1 .. $]){
						if(ext != 0) var.bHighRank = true;
						if(ext > 0)  nItems *= ext;
						else if(ext < 0) bRagged = true;
					}
				var.nItems    = nItems;
				var.sNumItems = bRagged ? "*" : to!string(nItems);
			}

			// seq/vals are header constants: vardata is the value payload (not column
			// names) and nothing rides in the packet.  Done -- skip column/vector wiring.
			if(var.sDataSrc != "col"){
				if(var.sSemantic == "string")
					throw new DBContentException(format!(
						"%s/%s/%s: das3 strings must come from a column, not header values"
					)(sDs, sParam, var.sUse));
				var.nComps   = nComps;
				var.pVardata = row["vardata"].isNull ? [] : row["vardata"].as!(string[]);
				pDim.pVars ~= var;
				continue;
			}

			string[] pCols = row["vardata"].as!(string[]);  // source column names
			if(nComps > 1){
				var.bVector = true;
				var.nComps  = nComps;
				string sCompSys = row["compsys"].isNull ? "cartesian" : _s(row["compsys"]);
				// Ellipsoidal systems are measured on a body, so only positions may use them
				if(((sCompSys == "detic") || (sCompSys == "graphic")) && row["origin"].isNull)
					throw new ProdException(StreamExc.Server, format!(
						"%s/%s/%s: component system '%s' is only valid for a position, but "~
						"frame entry '%s' has no origin"
					)(sDs, sParam, var.sUse, sCompSys, row["frame"].isNull ? "" : _s(row["frame"])));
				int[] pDirs = row["dirs"].isNull ? [] : row["dirs"].as!(int[]);
				if(pDirs.length == 0) foreach(k; 0 .. nComps) pDirs ~= cast(int)k;
				var.sSystem = format!"system=\"%s\""(sCompSys);
				var.sDirs   = format!"sysorder=\"%s\""(pDirs.map!(d => to!string(d)).join(";"));
				// das3 units= always describe the radius, angles are implicitly degrees.
				// An angles-only direction has an implied unit radius, so degree units
				// must not be read as the radius units.
				var.bAnglesOnly = ["spherical","centric"].canFind(sCompSys) && !pDirs.canFind(0)
					&& ["deg","degree","degrees","°"].canFind(var.sUnits);
				// Frames bind per variable on <ops kind="vector">.  das3 has no frame
				// registry, so what no kernel would say rides along in frameInfo.
				string sFrmAttr;
				if(!row["frame"].isNull && _s(row["frame"]).length){
					string sFrame = _s(row["spkfrm"]);
					sFrmAttr = format!` frame="%s"`(sFrame);
					var.pDas2Frm = [Property("frame", sFrame)];
					string[] aInfo;
					if(!row["summary"].isNull){
						// Summaries are written as phrases, but a sentence follows here
						string sSum = _s(row["summary"]);
						if(sSum.length && (sSum[$-1] != '.')) sSum ~= ".";
						aInfo ~= sSum;
					}
					// Unknown rotation is left unsaid rather than guessed
					if(!row["refbody"].isNull && !row["bodyfixed"].isNull)
						aInfo ~= row["bodyfixed"].as!bool ? format!(
							"%s is fixed in orientation to body %s."
						)(sFrame, _s(row["refbody"])) : format!(
							"%s is centered on body %s but does not rotate with it."
						)(sFrame, _s(row["refbody"]));
					if(aInfo.length)
						var.pProps ~= Property("frameInfo", aInfo.join("  "));
				}
				// A frame entry with an origin makes this a position (das3 <ops
				// kind="position">).  Rotation with the origin is only known when the
				// origin is the frame's own body, otherwise leave it unsaid.
				if(!row["origin"].isNull){
					string sOrigin = _s(row["origin"]);
					string sPosAttr;
					var.pDas2Frm ~= Property("origin", sOrigin);
					if(!row["surface"].isNull){
						sPosAttr = format!` surface="%s"`(_s(row["surface"]));
						var.pDas2Frm ~= Property("surface", _s(row["surface"]));
					}
					if(!row["refbody"].isNull && !row["bodyfixed"].isNull
						&& (_s(row["refbody"]) == sOrigin)
					){
						sPosAttr ~= format!` fixed="%s"`(row["bodyfixed"].as!bool);
						var.pDas2Frm ~= Property("fixed", row["bodyfixed"].as!bool);
					}
					var.sOps = format!`<ops kind="position" body="%s"%s%s %s %s/>`(
						sOrigin, sFrmAttr, sPosAttr, var.sSystem, var.sDirs
					);
				}
				else
					var.sOps = format!`<ops kind="vector"%s %s %s/>`(sFrmAttr, var.sSystem, var.sDirs);
				// compLabel from cnames, packed in dirs order.
				if(!row["cnames"].isNull){
					string[] pCnames = row["cnames"].as!(string[]);
					if(pCnames.length){
						var.pCnames = pCnames;  // das2 names split planes by component
						var.pProps = Property("compLabel", "sa", pCnames.join(" "), "")
						             ~ var.pProps;
					}
				}

				// Two legal source shapes for a multi-component vector (Dude's
				// rule, the inversion of L1 iUseMap broadcast):
				//   N columns == M components -> one scalar column per component
				//   1 column,   M components  -> one array column, M per row
				// Either way, source slot k feeds output direction dirs[k].
				if(pCols.length == nComps){
					string[] pOrdered;
					pOrdered.length = nComps;
					foreach(k, dir; pDirs)
						if(k < pCols.length && dir < nComps) pOrdered[dir] = pCols[k];
					pCols = pOrdered;
				}
				else if(pCols.length == 1){
					var.bArrayCol = true;
					var.sWarnId   = format!"%s/%s"(sDs, sParam);
					var.pElemOrder.length = nComps;
					foreach(k, dir; pDirs)
						if(k < nComps && dir < nComps) var.pElemOrder[dir] = cast(int)k;
				}
				else
					throw new ProdException(StreamExc.Server, format!(
						"Vector %s/%s has %d source columns for %d components; "~
						"expected one column per component or a single array column"
					)(sDs, sParam, pCols.length, nComps));
			}

			// High-rank bulk: either ONE array column carrying the whole bulk in
			// das3 wire order (all components interleaved), or -- for a vector --
			// one array column PER component (each holding product(inner) values,
			// emitted component-innermost to match the single-column wire order).
			if(var.bHighRank){
				if(pCols.length == 1)
					var.bArrayCol = true;        // one array carries the whole bulk
				else if(var.bVector && pCols.length == nComps){
					// multi-column high-rank: pCols is already in dirs order; the
					// >1 column count is what writePacket keys on.  NOT bArrayCol --
					// that means a single array holding every component.
				}
				else
					throw new ProdException(StreamExc.Server, format!(
						"High-rank variable %s/%s has %d source columns; expected one "~
						"wire-order array column, or one array column per component (%d)"
					)(sDs, sParam, pCols.length, nComps));
				if(var.sWarnId.length == 0) var.sWarnId = format!"%s/%s"(sDs, sParam);
			}

			// enc and pColIdx are resolved later, once the backing table's
			// column types are known.
			var.pSrcCols = pCols;
			pDim.pVars ~= var;
		}

		// Order each dataset's coordinate dims by plot-axis order and compute the
		// plot scheme.
		foreach(ref ds; _emitters){
			// Order coords by plot axis (x,y,z,...), then within one axis by seq.
			// The datetime coord wins an equal-seq tie, so a time series whose seq
			// data has not been disambiguated still puts time on the primary X
			// (this reader is time-based: the <x>/independent axis is always time).
			ds.pCoords.sort!((a, b){
				auto ia = aCoOrder.countUntil(a.sAxis);
				auto ib = aCoOrder.countUntil(b.sAxis);
				if(ia != ib)                       return ia < ib;
				if(a.iSeq != b.iSeq)               return a.iSeq < b.iSeq;
				if(a.hasDatetime != b.hasDatetime) return a.hasDatetime;
				return a.sParam < b.sParam;
			});
			// The first coord on each axis is primary (axis=); the rest become
			// annotations (annotation=).  Build the plot scheme from the primary
			// axes only, so a doubled axis letter (e.g. time AND a position both
			// on X) does not confuse it.
			string[] pAxes;
			bool[string] mAxisSeen;
			foreach(ref c; ds.pCoords){
				if(!c.sAxis.length) continue;
				if(c.sAxis in mAxisSeen) c.bAnnotation = true;
				else { mAxisSeen[c.sAxis] = true; pAxes ~= c.sAxis; }
			}
			ds.sPlot = _plotScheme(pAxes);

			// Dataset rank + index = element-wise combine of every member var's
			// per-packet shape (shared combineShapes; the -L listing builds its
			// dataset gutter the same way, so they can't disagree).
			int[][] aShapes;
			foreach(ref dim; ds.pCoords) foreach(ref var; dim.pVars) aShapes ~= var.pShape;
			foreach(ref dim; ds.pData)   foreach(ref var; dim.pVars) aShapes ~= var.pShape;
			int[] aShape = combineShapes(cast(const(int[])[])aShapes);
			ds.nRank  = cast(int)aShape.length;
			ds.sIndex = dasIndex(aShape);   // same renderer as the per-var index
		}
	}

	DimEmitter* _findOrAddDim(DsEmitter* pDsE, string sParam, bool bCoord){
		auto pBucket = bCoord ? &pDsE.pCoords : &pDsE.pData;
		foreach(ref dim; *pBucket)
			if(dim.sParam == sParam) return &dim;
		(*pBucket) ~= DimEmitter();
		return &(*pBucket)[$ - 1];
	}

	/* --- encoding / query column resolution ------------------------------ */

	void _resolveEncodings(ref DsEmitter ds, ColInfo[string] mColType){
		void doDim(ref DimEmitter dim){
			foreach(ref var; dim.pVars){
				// >3 components is not a geometric vector (item.d Minkowski cap).
				if(var.bVector && var.nComps > 3)
					throw new DBContentException(format!(
						"Variable %s/%s has %d components; vectors are capped at 3"
					)(dim.sParam, var.sUse, var.nComps));

				// seq/vals are header constants -- no backing column, no enc.  Their
				// payload is in vardata: a sequence is [minval, interval], a values
				// list is >=1 entry.  Validate and move on.
				if(var.sDataSrc != "col"){
					if(var.sDataSrc == "seq" && var.pVardata.length != 2)
						throw new DBContentException(format!(
							"Variable %s/%s is a <sequence> but vardata is not "~
							"[minval, interval]"
						)(dim.sParam, var.sUse));
					if(var.sDataSrc == "vals" && var.pVardata.length == 0)
						throw new DBContentException(format!(
							"Variable %s/%s is a <values> list but vardata is empty"
						)(dim.sParam, var.sUse));
					continue;
				}

				enforce(var.pSrcCols.length > 0, format!(
					"Variable %s/%s has no source columns"
				)(dim.sParam, var.sUse));

				// Ragged per-packet arrays (variable items/packet, das '*' inner
				// axis) are representable in the schema but not yet EMITTED -- the
				// bulk packet path assumes a fixed item count.  Reject cleanly; this
				// is the fast-follow after fixed rank-N (see 70_high_rank.md).
				if(var.pShape.length > 1)
					foreach(ext; var.pShape[1 .. $])
						if(ext < 0)
							throw new DBContentException(format!(
								"Variable %s/%s has a ragged inner axis (variable "~
								"items/packet); ragged 'col' output is not yet emitted"
							)(dim.sParam, var.sUse));

				// An array-sourced var must back array column(s), and vice versa.
				// One array carries all comps (bArrayCol) or the whole high-rank
				// bulk; multi-column high-rank backs one ARRAY per component; a plain
				// scalar/per-component var backs scalar columns.  Validate EVERY
				// source column, not just the first.
				bool bExpectArray = var.bArrayCol
				                 || (var.bHighRank && var.pSrcCols.length > 1);
				foreach(sCol; var.pSrcCols){
					auto pcii = sCol in mColType;
					if(pcii is null)
						throw new DBContentException(format!(
							"Column '%s' not found in table %s"
						)(sCol, ds.sTable));
					bool bArrayType = (pcii.dataType == "ARRAY");
					if(bArrayType != bExpectArray)
						throw new DBContentException(format!(
							"Variable %s/%s: column '%s' is %s but the metadata implies %s"
						)(dim.sParam, var.sUse, sCol,
						  bArrayType ? "an array" : "a scalar",
						  bExpectArray ? "an array (vector, high-rank bulk, or per-component)"
						               : "a scalar/per-component column"));
				}
				auto pci = var.pSrcCols[0] in mColType;
				// The datetime coordinate is resolved specially: it carries the
				// stream's time epoch and comparison store, and some storage types
				// (timestamp, UTC string) map to the wire differently than a plain
				// numeric data column.
				if(dim.bCoord && var.sSemantic == "datetime")
					_resolveTimeCol(ds, var, *pci);
				else{
					var.enc = colEnc(*pci, ds.sTable~"."~var.pSrcCols[0]);
					// das2C reads {N}-prefixed utf8 only into <bytes>; a <scalar>
					// with itemBytes="*" and no valTerm is a bad header.  Catch it
					// here so the dataset is skipped instead of the stream failing.
					if(var.enc.nBytes < 0 && var.sSemantic != "string")
						throw new DBContentException(format!(
							"%s/%s/%s: unbounded text column '%s' needs semantic "~
							"'string' (das3 <bytes>), not '%s'"
						)(ds.sName, dim.sParam, var.sUse, var.pSrcCols[0], var.sSemantic));
					// Multi-column high-rank: every component column must share one
					// element type, else we'd write one component's values under
					// another's byte width.  udtName is the concrete element type
					// (e.g. _int2 vs _int4).
					if(var.bHighRank && var.pSrcCols.length > 1)
						foreach(sCol; var.pSrcCols[1 .. $])
							if(mColType[sCol].udtName != pci.udtName)
								throw new DBContentException(format!(
									"Variable %s/%s: component column '%s' (%s) differs in "~
									"type from '%s' (%s); all components share one encoding"
								)(dim.sParam, var.sUse, sCol, mColType[sCol].udtName,
								  var.pSrcCols[0], pci.udtName));
				}
			}
		}
		foreach(ref dim; ds.pCoords) doDim(dim);
		foreach(ref dim; ds.pData)   doDim(dim);
	}

	// Resolve the datetime coordinate: wire encoding, cross-table comparison
	// store, and -- where storage and wire diverge -- a SQL value expression.
	//   int8       emit raw ns, store i8epoch (tt2k: the exact-integer path)
	//   float8     emit raw double (us2000, MJ1958, ...), store f8epoch
	//   timestamp  PG stores int64 us since 2000 == us2000; convert in SQL to a
	//              us2000 double and treat as float8 -- no D-side conversion,
	//              lossless for [1715,2285] (us fits a double's 2^53)
	//   varchar(N) emit the stored UTC string padded to N bytes, store utcText
	//   text       rejected: unbounded, no fixed field width (use varchar(N))
	void _resolveTimeCol(ref DsEmitter ds, ref VarEmitter var, ColInfo ci){
		switch(ci.udtName){
		case "int8":
			var.enc = ColEnc(PgKind.I8, "LEint", 8, to!string(long.min));
			ds.eTimeStore  = TimeStore.i8epoch;
			ds.bTimeIsTt2k = (var.sUnits == "TT2000");
			break;
		case "float8":
			var.enc = ColEnc(PgKind.F8, "LEreal", 8, "NaN");
			ds.eTimeStore = TimeStore.f8epoch;
			break;
		case "timestamp":
		case "timestamptz":
			var.enc = ColEnc(PgKind.F8, "LEreal", 8, "NaN");
			var.pSrcCols[0] = format!(
				"(extract(epoch from (%s - timestamp '2000-01-01'))*1e6)"
			)(var.pSrcCols[0]);
			var.sUnits    = "us2000";   // wire as us2000 regardless of nominal units
			ds.eTimeStore = TimeStore.f8epoch;
			break;
		case "varchar":
		case "bpchar":
			if(ci.charMaxLen <= 0)
				throw new DBContentException(
					"Time column has no declared length; use varchar(N) so the "~
					"stream's time field has a fixed byte width");
			var.enc = ColEnc(PgKind.TXT, "utf8", ci.charMaxLen, "");
			ds.eTimeStore = TimeStore.utcText;
			break;
		case "text":
			throw new DBContentException(
				"Time column is 'text' (unbounded width); use varchar(N) so the "~
				"stream's time field has a fixed byte width");
		default:
			throw new DBContentException(format!(
				"Time column type '%s' (udt %s) is not supported"
			)(ci.dataType, ci.udtName));
		}
	}

	// True if the dataset has any registered variable (coord or data).
	static bool _hasAnyVar(ref DsEmitter ds){
		foreach(ref dim; ds.pCoords) if(dim.pVars.length) return true;
		foreach(ref dim; ds.pData)   if(dim.pVars.length) return true;
		return false;
	}

	// True if the dataset has a datetime coordinate to time-order on.  This
	// reader's batch merge and real-time feed are both keyed on a time axis; a
	// truly general reader would order on whichever X coordinate the dataset
	// declares, with BEGIN/END expressed in that coordinate's type.
	static bool _hasTimeCoord(ref DsEmitter ds){
		foreach(ref dim; ds.pCoords)
			foreach(ref var; dim.pVars)
				if(var.sSemantic == "datetime" && var.pSrcCols.length) return true;
		return false;
	}

	// Reject datasets das2.2 cannot represent (caught -> dataset skipped, the
	// rest of the stream proceeds).  das2 has no vector coordinates, no strings,
	// and only the time x coordinate at rank 1; data vectors are fine (they
	// split into named <y> planes).  Waveforms/rank-2 are already rejected by
	// the shape safeguard in _resolveEncodings.
	// das3 allows dropping coords from output -- EXCEPT the schema requires at
	// least one: das-basic-stream-v3.0.xsd has <coord> minOccurs="1" (data is
	// minOccurs="0").  A coord-less dataset fails das_verify, so refuse to emit it.
	static void _checkDas3Compat(ref DsEmitter ds){
		bool bHasCoord = false;
		foreach(ref dim; ds.pCoords) if(dim.bEmit) bHasCoord = true;
		if(!bHasCoord)
			throw new DBContentException(format!(
				"Dataset '%s': a das3 dataset needs at least one coordinate "~
				"(schema requires coord minOccurs=1), but -P left none; keep at "~
				"least one coordinate such as time"
			)(ds.sName));
	}

	static void _checkDas2Compat(ref DsEmitter ds){
		// das2.2 has no rank>=2 representation: no high-rank arrays, and no
		// <sequence>/<values> inner axes (seq/vals).  The single-component <yscan>
		// waveform kludge is deferred.  Per the ground-data policy a shape das2
		// cannot express is a structural fault -> hard stop (|Ex| + non-zero exit),
		// NOT a silent short stream.  das3 is the path for these.
		foreach(ref dim; ds.pCoords) foreach(ref var; dim.pVars)
			if(var.bHighRank || var.sDataSrc != "col")
				throw new DBContentException(format!(
					"Coordinate %s/%s is rank>=2 (high-rank/sequence); das2.2 cannot "~
					"represent it -- use the das3 output"
				)(dim.sParam, var.sUse));
		foreach(ref dim; ds.pData) foreach(ref var; dim.pVars)
			if(var.bHighRank || var.sDataSrc != "col")
				throw new DBContentException(format!(
					"Variable %s/%s is rank>=2 (high-rank/sequence); das2.2 cannot "~
					"represent it -- use the das3 output"
				)(dim.sParam, var.sUse));

		// das2's <x> is mandatory.  das3 may drop the time coord from output (it is
		// just an annotation there), but das2 has no stream without its X axis.
		bool bTimeEmitted = false;
		foreach(ref dim; ds.pCoords)
			if(dim.hasDatetime && dim.bEmit) bTimeEmitted = true;
		if(!bTimeEmitted)
			throw new DBContentException(format!(
				"Dataset '%s': das2 needs the time coordinate as its <x> axis, but "~
				"-P excluded it; keep the time parameter or use the das3 output"
			)(ds.sName));

		// das2 has one independent axis: the datetime coord is <x>; every other
		// coord demotes to <y> data planes (a vector splits into component planes).
		// So only the <x> (datetime) coord is held to the coordinate rules; the
		// rest are checked as data.  Strings have no das2 plane at all.
		foreach(ref dim; ds.pCoords)
			foreach(ref var; dim.pVars){
				if(dim.hasDatetime){
					if(var.bVector)
						throw new DBContentException(format!(
							"Time coordinate %s is a vector; das2 needs a scalar X"
						)(dim.sParam));
				}
				else if(var.enc.kind == PgKind.TXT)
					throw new DBContentException(format!(
						"Coordinate %s/%s is a string; das2 has no string planes"
					)(dim.sParam, var.sUse));
			}
		foreach(ref dim; ds.pData)
			foreach(ref var; dim.pVars)
				if(var.enc.kind == PgKind.TXT)
					throw new DBContentException(format!(
						"Variable %s/%s is a string; das2 has no string planes"
					)(dim.sParam, var.sUse));
	}

	void _finalizeQueryCols(ref DsEmitter ds){
		// Time column = the datetime-semantic coordinate variable's column.
		foreach(ref dim; ds.pCoords)
			foreach(ref var; dim.pVars)
				if(var.sSemantic == "datetime" && var.pSrcCols.length){
					ds.sTimeCol   = var.pSrcCols[0];
					ds.sTimeUnits = var.sUnits;
					ds.sTimePdim  = dim.sPhysDim;
				}

		// Build the unique select column list (time column first), then resolve
		// each var's component columns to row indices.
		string[] pCols = [ds.sTimeCol];
		int[string] mIdx;
		mIdx[ds.sTimeCol] = 0;
		void addCols(ref DimEmitter dim){
			foreach(ref var; dim.pVars){
				int[] pIdx;
				foreach(sCol; var.pSrcCols){
					if(!(sCol in mIdx)){
						mIdx[sCol] = cast(int)pCols.length;
						// Row values are read by position, so a cast needs no alias.
						// The cast is a per-column fact (see colEnc numeric), so two
						// vars sharing a column agree on it.
						pCols ~= sCol ~ var.enc.sSelCast;
					}
					pIdx ~= mIdx[sCol];
				}
				var.pColIdx = pIdx;
			}
		}
		foreach(ref dim; ds.pCoords) addCols(dim);
		foreach(ref dim; ds.pData)   addCols(dim);

		ds.pQueryCols = pCols;
		ds.iTimeCol = 0;
	}

	/* --- header framing -------------------------------------------------- */

	ubyte[] _buildStreamHead(){
		Appender!(ubyte[]) buf;
	static if(SF == StreamFmt.v22){
		// das2 has no <dataset> container for properties, so a single dataset's
		// props ride in the stream header (dataset wins name collisions with the
		// collection).  Multi-dataset das2 streams have nowhere to put them -> drop.
		Property[] pStrm = (_emitters.length == 1)
			? _strmProps ~ _emitters[0].pProps : _strmProps;
		if(_emitters.length == 1){
			VarEmitter* pVar = _emitters[0].das2SoleFrame();
			if(pVar !is null){
				foreach(p; pVar.pDas2Frm ~ pVar.pProps.filter!(p => p.name == "frameInfo").array){
					p.name = "y" ~ p.name[0..1].toUpper ~ p.name[1..$];
					pStrm ~= p;
				}
				pVar.bFrmInStrm = true;
			}
		}
		writeStreamHeader!SF(buf, pStrm);
	}
	else
		writeStreamHeader!SF(buf, _strmProps);
		foreach(ref ds; _emitters)
			buf.put(ds.buildHeader!SF());
		return buf[];
	}
}
