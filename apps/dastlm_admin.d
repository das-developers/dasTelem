#!/usr/bin/env dub
/+ dub.sdl:
   name "dastlm_admin"
   dependency "dpq2" version="*" path="../deps/dpq2"
   dependency "das3d" version="*" path="../deps/das3d"
   dependency "dastelem" version="*" path="../"
   subConfiguration "dpq2" "static"
   subConfiguration "das3d" "dft"
   versions "embedded_httpd_threads"
   stringImportPaths "../static" "../js"
+/

// Copyright (C) 2026 Chris Piker <chris-piker@uiowa.edu>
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

/* dastlm_admin - Web view of a dasTelem mission database.
 *
 * A stand-alone HTTP daemon.  No Apache required, though one may be proxied
 * in front of it.  Serves instrument-first pages over the structural (rule)
 * tables and reports storage statistics for the bulk l0*_t tables.
 *
 * Trust model: anonymous requests use the read-only role in the conf file.
 * A login hands the visitor's PostgreSQL user name and password straight to
 * libpq; if the DB accepts them a per-session connection is kept open and the
 * password is discarded.  Authorization therefore lives entirely in PG grants.
 * The daemon listens on loopback by default; listening elsewhere without a
 * TLS proxy sends passwords in the clear, hence the startup warning.
 *
 * Threading: arsd's embedded_httpd_threads mode (not the forking default) so
 * that session connections in this process are visible to every request.
 *
 * Page model: a top bar picks a navigation axis (Mission, Level 0,
 * Level 1, Quicklook, Level 2, Table Index). The tables form a loop 
 * (instrument > dataset > variable > channel > packet > instrument), 
 * so the same detail renderers serve several axes.
 *
 * Author: Claude Fable 5.1
 * Director: Chris Piker <chris-piker@uiowa.edu>
 */

import core.sync.mutex: Mutex;
import core.time:       MonoTime, minutes;

import std.algorithm: canFind, filter, map, max, min, sort, startsWith;
import std.array:     appender, array, join, replace, split;
import std.conv:      to;
import std.datetime:  Clock, UTC;
import std.file:      exists, read, readText, thisExePath;
import std.format:    format;
import std.path:      buildPath, dirName;
import std.process:   environment;
import std.regex:     ctRegex, matchFirst;
import std.stdio:     stderr;
import std.string:    indexOf, strip, toLower, toUpper;
import std.uri:       encodeComponent;

import arsd.cgi;

import dpq2: Answer, Connection, OidType, QueryParams, Row, ValueFormat, as;

import das3.log:      loglevel, debugf, infof, warnf, errorf;
import das3.producer: getCmdOpts;

enum VERSION = "0.2.0";
enum COOKIE  = "dastlm_sid";

/* ************************************************************************ */
/* Configuration                                                            */

struct AdminConf {
	string dbConn = "postgresql://tlm_reader@localhost/dastelem";
	string listenHost = "127.0.0.1";
	ushort port = 8080;
	int    sessionMinutes = 30;
	string title;           // Mission display title; conf > mis_prop_t > DB name
	string lang = "en";     // ISO 639-1 code selecting ui_t rows
	bool   noLogin;         // Anonymous-only instance: no Log in, /login is 404
	string urlPrefix;       // Mount point under a reverse proxy, e.g. "/dastlm"
	string source;          // Where these values came from (footer + logs)
}

__gshared AdminConf g_conf;
__gshared string    g_schemaVer;   // version_t row for dasTelem itself

/* Normalize a url_prefix value to "" or "/name", the form u() can simply
 * prepend.  Liberal about what the file may hold: a whole URL gets its
 * scheme and host trimmed, and stray slashes are ironed out, because the
 * person editing the conf is quoting what their browser shows them. */
string normPrefix(string sVal, string sPath, int iLine)
{
	string s = sVal.strip();
	ptrdiff_t iScheme = s.indexOf("://");
	if(iScheme >= 0){
		ptrdiff_t iSlash = s.indexOf('/', iScheme + 3);
		warnf("%s:%d: url_prefix wants only the path part, ignoring '%s'",
		      sPath, iLine, s[0 .. (iSlash > 0 ? iSlash : $)]);
		s = (iSlash > 0) ? s[iSlash .. $] : "";
	}
	while(s.length && s[$-1] == '/') s = s[0 .. $-1];
	if(s.length == 0) return "";
	if(s[0] != '/') s = "/" ~ s;
	return s;
}

/* Parse a flat TOML subset: key = value, quoted strings, bare ints/bools,
 * '#' comments.  Kept deliberately small so no TOML dependency is needed;
 * a real TOML parser can replace this without changing the file format. */
void parseConf(ref AdminConf conf, string sPath)
{
	conf.source = sPath;
	int iLine = 0;
	foreach(sRaw; readText(sPath).split("\n")){
		++iLine;
		string sLine = sRaw.strip();
		ptrdiff_t iHash = sLine.indexOf('#');
		if(iHash == 0) continue;
		if(sLine.length == 0) continue;
		if(sLine[0] == '['){
			throw new Exception(format!"%s:%d: sections are not supported"(sPath, iLine));
		}
		ptrdiff_t iEq = sLine.indexOf('=');
		if(iEq < 1)
			throw new Exception(format!"%s:%d: expected key = value"(sPath, iLine));

		string sKey = sLine[0..iEq].strip();
		string sVal = sLine[iEq+1..$].strip();
		if(sVal.length > 1 && sVal[0] == '"'){
			ptrdiff_t iClose = sVal.indexOf('"', 1);
			if(iClose < 0)
				throw new Exception(format!"%s:%d: unterminated string"(sPath, iLine));
			sVal = sVal[1..iClose];
		}
		else{
			if(iHash > 0) sVal = sLine[iEq+1..iHash].strip();
		}

		switch(sKey){
		case "db":               conf.dbConn = sVal; break;
		case "listen_host":      conf.listenHost = sVal; break;
		case "port":             conf.port = sVal.to!ushort; break;
		case "session_minutes":  conf.sessionMinutes = sVal.to!int; break;
		case "title":            conf.title = sVal; break;
		case "lang":             conf.lang = sVal; break;
		case "no_login":         conf.noLogin = ["true","yes","on","1"].canFind(sVal.toLower()); break;
		case "url_prefix":       conf.urlPrefix = normPrefix(sVal, sPath, iLine); break;
		default:
			warnf("%s:%d: unknown key '%s' ignored", sPath, iLine, sKey);
		}
	}
}

/* Search order: explicit -c, then up-and-over ../etc/ from the binary's
 * directory (matches the $PREFIX/bin/ARCH + $PREFIX/etc install layout),
 * then adjacent to the binary. */
string findConf(string sGiven)
{
	if(sGiven.length > 0) return sGiven;
	string sBin = dirName(thisExePath());
	foreach(sTry; [
		buildPath(sBin, "..", "etc", "dastlm_admin.conf"),
		buildPath(sBin, "dastlm_admin.conf")
	]){
		if(exists(sTry)) return sTry;
	}
	return null;
}

/* Strip the password from a libpq URL for display and logging */
string safeConn(string sConn)
{
	ptrdiff_t iBeg = sConn.indexOf("//");
	ptrdiff_t iAt  = sConn.indexOf('@');
	if(iBeg < 0 || iAt < iBeg) return sConn;
	string sUser = sConn[iBeg+2..iAt];
	ptrdiff_t iColon = sUser.indexOf(':');
	if(iColon >= 0) sUser = sUser[0..iColon];
	return sConn[0..iBeg+2] ~ sUser ~ sConn[iAt..$];
}

/* Rebuild the conf connection string with a visitor's credentials.  URL
 * form gets the userspec replaced; keyword form gets user/password
 * appended (later keywords win in libpq).  GSS encryption is turned off
 * for these: a stale Kerberos ticket on the daemon's host would otherwise
 * turn a wrong password into a baffling GSSAPI message. */
string loginConn(string sConn, string sUser, string sPass)
{
	if(sConn.startsWith("postgresql://") || sConn.startsWith("postgres://")){
		ptrdiff_t iBeg = sConn.indexOf("//") + 2;
		ptrdiff_t iAt  = sConn.indexOf('@');
		string sRest = (iAt >= iBeg) ? sConn[iAt+1..$] : sConn[iBeg..$];
		sRest ~= (sRest.indexOf('?') >= 0) ? "&" : "?";
		return sConn[0..iBeg] ~ encodeComponent(sUser) ~ ":" ~
		       encodeComponent(sPass) ~ "@" ~ sRest ~ "gssencmode=disable";
	}
	string q(string s){ return "'" ~ s.replace("\\", "\\\\").replace("'", "\\'") ~ "'"; }
	return sConn ~ " user=" ~ q(sUser) ~ " password=" ~ q(sPass) ~ " gssencmode=disable";
}

/* ************************************************************************ */
/* Sessions                                                                 */

final class Session {
	string     sid;
	string     user;
	bool       canWrite;
	Connection conn;
	Mutex      mtx;
	MonoTime   lastUsed;

	this(string sid, string user, Connection conn){
		this.sid = sid; this.user = user; this.conn = conn;
		mtx = new Mutex();
		lastUsed = MonoTime.currTime;
	}
}

__gshared Session[string] g_sessions;
__gshared Mutex           g_sessMtx;

string newSid()
{
	ubyte[] a = cast(ubyte[]) read("/dev/urandom", 16);
	return format!"%(%02x%)"(a);
}

/* Look up the session for a request, dropping any that have idled out.
 * Returns null for anonymous visitors. */
Session findSession(Cgi cgi)
{
	auto p = COOKIE in cgi.cookies;
	if(p is null) return null;
	string sid = *p;

	g_sessMtx.lock();
	scope(exit) g_sessMtx.unlock();

	MonoTime now = MonoTime.currTime;
	string[] aDead;
	foreach(k, s; g_sessions)
		if(now - s.lastUsed > minutes(g_conf.sessionMinutes)) aDead ~= k;
	foreach(k; aDead){
		infof("Session for %s expired", g_sessions[k].user);
		destroy(g_sessions[k].conn);
		g_sessions.remove(k);
	}

	auto ps = sid in g_sessions;
	if(ps is null) return null;
	(*ps).lastUsed = now;
	return *ps;
}

void dropSession(string sid)
{
	g_sessMtx.lock();
	scope(exit) g_sessMtx.unlock();
	auto ps = sid in g_sessions;
	if(ps is null) return;
	destroy((*ps).conn);
	g_sessions.remove(sid);
}

/* ************************************************************************ */
/* Request context and query helpers                                        */

struct Ctx {
	Cgi        cgi;
	Session    sess;   // null when anonymous
	Connection conn;   // whichever connection serves this request
	string     user;   // display name of the DB role in use
	bool       canWrite;
}

/* Parameterized query, results in TEXT format so .as!string works on every
 * column regardless of PG type (the dpq2 binary-format footgun).  Params
 * go over typed as text, so integer comparisons need a cast in the SQL:
 * "l0id = $1::int". */
Answer q(ref Ctx ctx, string sSql, string[] aArgs = null)
{
	QueryParams p;
	p.sqlCommand = sSql;
	p.resultFormat = ValueFormat.TEXT;
	if(aArgs.length) p.argsFromArray(aArgs);
	debugf("%s %s", sSql, aArgs);
	return ctx.conn.execParams(p);
}

string val(immutable Row r, string sCol, string sDefault = "")
{
	return r[sCol].isNull ? sDefault : r[sCol].as!string;
}

/* PG array text form "{1,2,NULL}" -> ints, NULL elements dropped */
int[] pgInts(string s)
{
	int[] a;
	s = s.strip();
	if(s.length < 2) return a;
	foreach(t; s[1..$-1].split(",")){
		t = t.strip();
		if(t.length == 0 || t == "NULL") continue;
		a ~= t.replace("_", "").to!int;
	}
	return a;
}

/* ************************************************************************ */
/* PostgreSQL array text and what the arrays mean                           */

/* Parsed form of PG array text: "{a,b}" or "{{1,2},{3,4}}".  A leaf holds
 * one element; a branch holds items.  Quoted elements lose their quotes. */
struct PgNode {
	bool     leaf;
	string   val;
	PgNode[] items;
}

PgNode pgParse(string s)
{
	size_t i = 0;
	PgNode parseAt(){
		PgNode n;
		while(i < s.length && s[i] == ' ') ++i;
		if(i < s.length && s[i] == '{'){
			++i;
			while(i < s.length && s[i] != '}'){
				n.items ~= parseAt();
				while(i < s.length && (s[i] == ',' || s[i] == ' ')) ++i;
			}
			if(i < s.length) ++i;   // closing brace
			return n;
		}
		n.leaf = true;
		if(i < s.length && s[i] == '"'){
			++i;
			auto o = appender!string();
			while(i < s.length && s[i] != '"'){
				if(s[i] == '\\' && i + 1 < s.length) ++i;
				o ~= s[i]; ++i;
			}
			++i;
			n.val = o.data.strip();
		}
		else{
			size_t b = i;
			while(i < s.length && s[i] != ',' && s[i] != '}') ++i;
			n.val = s[b .. i].strip();
		}
		return n;
	}
	return parseAt();
}

/* Element strings of a one-level array (a leaf is its own single element) */
string[] pgLeaves(PgNode n)
{
	if(n.leaf) return [n.val];
	string[] a;
	foreach(it; n.items) a ~= it.leaf ? [it.val] : pgLeaves(it);
	return a;
}

bool looksArray(string s){ return s.length > 1 && s[0] == '{' && s[$-1] == '}'; }

/* Generic rendering with the braces gone: "a, b" or "[a, b]; [c, d]" */
string pgGeneric(PgNode n)
{
	if(n.leaf) return esc(n.val);
	bool bNested = false;
	foreach(it; n.items) if(!it.leaf) bNested = true;
	if(!bNested) return n.items.map!(it => esc(it.val)).join(", ");
	return n.items.map!(it => it.leaf ? esc(it.val) : "[" ~ pgGeneric(it) ~ "]").join("; ");
}

bool has(immutable Row r, string sCol)
{
	try{ r.columnNum(sCol); return true; } catch(Exception){ return false; }
}

/* das2C index letters, slowest (record) index first: array.c g_sIdxLower */
static immutable string IDX_LETTERS = "ijklmnpq";

/* Component names for a row: cnames when present, else c0, c1 ... */
string[] compNames(immutable Row r, size_t n)
{
	string[] a;
	if(r.has("cnames") && !r["cnames"].isNull) a = pgLeaves(pgParse(r["cnames"].as!string));
	while(a.length < n) a ~= format!"c%d"(a.length);
	return a;
}

/* Polynomial y = c0 + c1 x + c2 x^2 ... from its coefficient list */
string polyStr(string[] aCoef)
{
	auto o = appender!string();
	o ~= `<span class="poly">`;
	foreach(k, c; aCoef){
		if(k > 0) o ~= " + ";
		o ~= esc(c);
		if(k == 1) o ~= "&thinsp;x";
		else if(k > 1) o ~= format!"&thinsp;x<sup>%d</sup>"(k);
	}
	o ~= "</span>";
	return o.data;
}

/* Columns whose arrays have a known meaning get it spelled out; the rest
 * just lose their braces.  Meanings come from the decoder and calibrator
 * (decode.d, calib.d) and the schema comments. */
string fmtArray(immutable Row r, string sCol, string sVal)
{
	PgNode n = pgParse(sVal);
	string[] aLeaf = pgLeaves(n);

	switch(sCol){
	case "shape":
		// Extent per dataset index; 0 means the variable does not vary
		// along that index, -1 means variable extent
		if(aLeaf.length > IDX_LETTERS.length) break;
		string[] a;
		foreach(k, v; aLeaf) a ~= format!"%s=%s"(IDX_LETTERS[k], esc(v));
		return a.join(", ");

	case "start", "pad":
		// One entry per component
		if(aLeaf.length <= 1) return pgGeneric(n);
		string[] aName = compNames(r, aLeaf.length);
		string[] a;
		foreach(k, v; aLeaf) a ~= format!"%s&nbsp;%s"(esc(aName[k]), esc(v));
		return a.join(", ");

	case "caldata":
		string sType = r.has("caltype") ? val(r, "caltype") : "";
		if(sType == "poly"){
			// Nested: one coefficient row per component
			PgNode[] aRows = n.items.length && !n.items[0].leaf ? n.items : [n];
			if(aRows.length == 1) return polyStr(pgLeaves(aRows[0]));
			string[] aName = compNames(r, aRows.length);
			string[] a;
			foreach(k, row; aRows) a ~= format!"<b>%s</b>: %s"(esc(aName[k]), polyStr(pgLeaves(row)));
			return a.join("<br>");
		}
		if(sType == "map"){
			PgNode[] aRows = n.items.length && !n.items[0].leaf ? n.items : [n];
			string[] aName = compNames(r, aRows.length);
			string[] a;
			foreach(k, row; aRows){
				string[] v = pgLeaves(row);
				string sHead = v.length > 6 ? v[0 .. 3].join(", ") ~ " &hellip; " ~ v[$-2 .. $].join(", ") : v.join(", ");
				a ~= format!`%s<span class="clip" title="%s">%d values: %s</span>`(
					aRows.length > 1 ? "<b>" ~ esc(aName[k]) ~ "</b>: " : "", esc(v.join(", ")), v.length, esc(sHead));
			}
			return a.join("<br>");
		}
		if(sType == "linerp_t" || sType == "map_t"){
			return "table " ~ href("/storage/" ~ aLeaf[0], aLeaf[0]);
		}
		if(sType == "polyset_t" && aLeaf.length >= 4){
			return format!"table %s, set chosen by %s %s %s"(href("/storage/" ~ aLeaf[0], aLeaf[0]),
				esc(aLeaf[1]), esc(aLeaf[2]), esc(aLeaf[3]));
		}
		break;

	case "vardata":
		string sSrc = r.has("datasrc") ? val(r, "datasrc") : "";
		if(sSrc == "seq" && aLeaf.length == 2) return format!"begin %s, step %s"(esc(aLeaf[0]), esc(aLeaf[1]));
		if(sSrc == "col") return aLeaf.map!(v => "column " ~ esc(v)).join(", ");
		break;

	case "seqdata":
		if(aLeaf.length == 2) return format!"offset %s, step %s"(esc(aLeaf[0]), esc(aLeaf[1]));
		break;

	case "dcmp_extra":
		return aLeaf.map!(v => esc(v)).join("; ");

	default: break;
	}
	return pgGeneric(n);
}

/* Every cell passes through here: coded values get their label, arrays get
 * their meaning, booleans read as words, long text gets clipped. */
/* Aggregated columns holding a comma list of codes from another column */
static immutable string[string] LIST_OF = ["cal_types": "caltype"];

string fmtCell(immutable Row r, string sCol, string sVal, OidType t = OidType.Undefined)
{
	if(t == OidType.Bool) return sVal == "t" ? "yes" : `<span class="mute">no</span>`;
	auto p = (sCol ~ ":" ~ sVal) in g_text;
	if(p) return format!`<span title="%s">%s</span>`(esc(sVal), esc(p.label));
	if(auto pCls = sCol in LIST_OF){
		string[] a;
		foreach(v; sVal.split(", ")){
			auto q = (*pCls ~ ":" ~ v) in g_text;
			a ~= q ? format!`<span title="%s">%s</span>`(esc(v), esc(q.label)) : esc(v);
		}
		return a.join(", ");
	}
	if(looksArray(sVal)) return fmtArray(r, sCol, sVal);
	return clip(sVal);
}

/* ************************************************************************ */
/* Interface text: ui_t, loaded once at startup                             */

struct IfaceText { string label; string title; string tip; }

/* Keyed "class:key", e.g. "column:l1id".  Empty when the table is missing
 * (older deployment, sql/ui_LANG.sql not loaded); every lookup then falls
 * back to the raw name so nothing breaks, it just reads like SQL. */
__gshared IfaceText[string] g_text;

void loadIfaceText(Connection conn, string sLang)
{
	QueryParams p;
	p.sqlCommand = "select class, item, label, title, tip from ui_t where lang = $1";
	p.resultFormat = ValueFormat.TEXT;
	p.argsFromArray([sLang]);
	try{
		auto a = conn.execParams(p);
		foreach(i; 0 .. a.length){
			immutable Row r = a[i];
			g_text[val(r, "class") ~ ":" ~ val(r, "item")] = IfaceText(val(r, "label"), val(r, "title"), val(r, "tip"));
		}
		infof("Loaded %d interface text entries for lang '%s'", a.length, sLang);
	}
	catch(Exception ex){
		warnf("No interface text: %s.  Load sql/ui_%s.sql to get readable labels.", ex.msg.strip().split("\n")[0], sLang);
	}
}

/* Column header: label from the table, else the raw column name */
string colLabel(string sCol)
{
	auto p = ("column:" ~ sCol) in g_text;
	return p ? p.label : sCol;
}

/* Longer form for record views; falls back to label, then the raw name */
string colTitle(string sCol)
{
	auto p = ("column:" ~ sCol) in g_text;
	return p ? (p.title.length ? p.title : p.label) : sCol;
}

string colTip(string sCol)
{
	auto p = ("column:" ~ sCol) in g_text;
	return p ? p.tip : "";
}

string tableLabel(string sTbl)
{
	auto p = ("table:" ~ sTbl) in g_text;
	return p ? p.label : sTbl;
}

/* Interface strings (headings, hints): class 'ui', item is a dotted key.
 * The default is the English text so the site works without the row. */
string ui(string sKey, string sDefault)
{
	auto p = ("ui:" ~ sKey) in g_text;
	return esc(p ? p.label : sDefault);
}

/* <th> with the label and a hover tip when one exists */
string th(string sCol, string sExtraClass = "", bool bLong = false)
{
	string sTip = colTip(sCol);
	return format!`<th%s%s>%s</th>`(
		sExtraClass.length ? ` class="` ~ sExtraClass ~ `"` : "",
		sTip.length ? ` title="` ~ esc(sTip) ~ `"` : "",
		esc(bLong ? colTitle(sCol) : colLabel(sCol)));
}

/* ************************************************************************ */
/* HTML helpers                                                             */

string esc(string s)
{
	return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
	        .replace("\"", "&quot;");
}

/* Apply the deployment's mount point to an internal path.  Every path this
 * program handles is prefix-free; the prefix goes on only where a path is
 * handed to the browser, so route(), safeNext() and the ?next= round trip
 * all keep working on plain paths.  Anything not starting with '/' (an
 * external URL, a bare anchor) is left alone. */
string u(string sPath)
{
	if(g_conf.urlPrefix.length == 0 || sPath.length == 0 || sPath[0] != '/') return sPath;
	return g_conf.urlPrefix ~ sPath;
}

/* Redirects need the prefix too: ProxyPassReverse only rewrites absolute
 * URLs, so a bare "/hw" Location would escape the mount point. */
void redirectTo(Cgi cgi, string sPath){ cgi.redirectTo(u(sPath)); }

string href(string sUrl, string sText, string sClass = null)
{
	return format!`<a href="%s"%s>%s</a>`(u(sUrl), sClass ? ` class="` ~ sClass ~ `"` : "", esc(sText));
}

bool isNumType(OidType t)
{
	switch(t){
	case OidType.Int2, OidType.Int4, OidType.Int8, OidType.Float4,
	     OidType.Float8, OidType.Numeric: return true;
	default: return false;
	}
}

/* Long values (calibration arrays, file paths, notes) get clipped in grid
 * cells with the whole text a hover away; record views show everything. */
string clip(string sVal, size_t nMax = 72)
{
	if(sVal.length <= nMax) return esc(sVal);
	return format!`<span class="clip" title="%s">%s&hellip;</span>`(esc(sVal), esc(sVal[0 .. nMax]));
}

/* Per-cell hook: receives the row, column name and the escaped default
 * html; returns the html to use.  Lets pages turn keys into links. */
alias CellFmt = string delegate(immutable Row r, string sCol, string sHtml);

/* Per-row hook: extra class for the <tr>, e.g. "cur" for the selected row */
alias RowCls = string delegate(immutable Row r);

/* Render any Answer as a table.  Hidden columns are still available to the
 * cell formatter (handy for building links from key columns). */
string tableOf(Answer a, CellFmt fmt = null, string[] aHide = null, RowCls rowCls = null, size_t[] aRows = null)
{
	if(a.length == 0) return `<p class="null">(no rows)</p>`;
	if(aRows is null){ aRows = new size_t[a.length]; foreach(i; 0 .. a.length) aRows[i] = i; }
	auto o = appender!string();
	o ~= `<table class="grid"><thead><tr>`;
	size_t[] aCols;
	foreach(i; 0 .. a.columnCount){
		string sCol = a.columnName(i);
		if(aHide.canFind(sCol)) continue;
		aCols ~= i;
		o ~= th(sCol, isNumType(a.OID(i)) ? "num" : "");
	}
	o ~= "</tr></thead><tbody>\n";
	foreach(iRow; aRows){
		immutable Row r = a[iRow];
		string sCls = rowCls ? rowCls(r) : null;
		o ~= sCls.length ? format!`<tr class="%s">`(sCls) : "<tr>";
		foreach(i; aCols){
			string sHtml = r[i].isNull ? `<span class="null">null</span>` : fmtCell(r, a.columnName(i), r[i].as!string, a.OID(i));
			if(fmt !is null) sHtml = fmt(r, a.columnName(i), sHtml);
			o ~= format!`<td%s>%s</td>`(isNumType(a.OID(i)) ? ` class="num"` : "", sHtml);
		}
		o ~= "</tr>\n";
	}
	o ~= "</tbody></table>\n";
	return o.data;
}

enum Fold { closed, open, auto_ }

/* The landing-page idiom: one folding group per value of sGroupCol, each
 * holding the rows of that group as an ordinary table.  Categories give
 * people a mental tree without leaving table land (each group is still a
 * plain table, still exportable).  mSummary supplies extra html for a
 * group's summary line, e.g. its notes.  Fold.auto_ opens the groups only
 * when the whole thing is short (a young mission with three instruments
 * should not get a page of empty summary lines). */
string groupedTable(Answer a, string sGroupCol, CellFmt fmt, string[] aHide, Fold fold = Fold.auto_,
                    string[string] mSummary = null, string delegate(string) groupHref = null)
{
	if(a.length == 0) return `<p class="null">(no rows)</p>`;
	size_t iCol = a.columnNum(sGroupCol);
	string[] aOrder;
	size_t[][string] mRows;
	foreach(i; 0 .. a.length){
		string g = a[i][iCol].isNull ? "" : a[i][iCol].as!string;
		if(g !in mRows) aOrder ~= g;
		mRows[g] ~= i;
	}
	bool bOpen = fold == Fold.open || (fold == Fold.auto_ && (aOrder.length <= 3 || a.length <= 12));
	auto o = appender!string();
	foreach(g; aOrder){
		auto p = g in mSummary;
		o ~= format!`<details class="grp" id="%s"%s><summary><b>%s</b> <span class="count">%d</span>%s</summary>`(
			esc(g), bOpen ? " open" : "", groupHref ? href(groupHref(g), g) : esc(g), mRows[g].length,
			p ? ` <span class="mute">` ~ *p ~ `</span>` : "");
		o ~= tableOf(a, fmt, aHide ~ sGroupCol, null, mRows[g]);
		o ~= "</details>\n";
	}
	return o.data;
}

/* Notes per instrument, for group summary lines */
string[string] instNotes(ref Ctx ctx)
{
	string[string] m;
	Answer a = ctx.q("select instrument, _comment from inst_t");
	foreach(i; 0 .. a.length) m[val(a[i], "instrument")] = esc(val(a[i], "_comment"));
	return m;
}

/* One row rendered vertically as name/value pairs */
string recordOf(Answer a, size_t iRow = 0, string[] aHide = null)
{
	if(a.length <= iRow) return `<p class="null">(no such row)</p>`;
	auto o = appender!string();
	o ~= `<table class="grid record">`;
	immutable Row r = a[iRow];
	foreach(i; 0 .. a.columnCount){
		string sCol = a.columnName(i);
		if(aHide.canFind(sCol)) continue;
		string sHtml = r[i].isNull ? `<span class="null">null</span>` : fmtCell(r, sCol, r[i].as!string, a.OID(i));
		o ~= format!"<tr>%s<td>%s</td></tr>\n"(th(sCol, "", true), sHtml);
	}
	o ~= "</table>\n";
	return o.data;
}

/* Property tables ride along with the object they describe: collapsed by
 * default, one click to open.  All share (pname, ptype, pval, psep, punits)
 * plus key columns, which are hidden since the page already names them. */
string propsOf(ref Ctx ctx, string sTable, string sWhere, string[] aArgs, string[] aHide, bool bOpen = false)
{
	Answer a = ctx.q("select * from " ~ sTable ~ " where " ~ sWhere ~ " order by pname", aArgs);
	auto o = appender!string();
	o ~= format!`<details class="props"%s><summary>Properties <span class="count">%d</span></summary>`(
		bOpen ? " open" : "", a.length);
	o ~= a.length ? tableOf(a, null, aHide) : `<p class="null">(none)</p>`;
	o ~= "</details>\n";
	return o.data;
}

/* Everything the layout needs to draw one page */
struct Page {
	string     title;
	string     axis;      // which top-bar tab is lit
	string[][] crumbs;    // [label, url] pairs after the axis; url may be empty
	string     sibs;      // sibling strip html (see siblings())
	string     list;      // left pane of a split; null means detail spans the width
	string     detail;    // right / main pane
	string[]   scripts;   // embedded JS files to include, by name
}

/* Sibling strip: the other items at this level, current one lit.  This is
 * what the old sidebar was really for on detail pages. */
string siblings(string[][] aItems, string sCur)
{
	if(aItems.length < 2) return null;
	auto o = appender!string();
	o ~= `<nav class="sibs">`;
	foreach(it; aItems)
		o ~= it[0] == sCur ? format!`<span class="cur">%s</span>`(esc(it[0])) : href(it[1], it[0]);
	o ~= "</nav>";
	return o.data;
}

/* Landing anchor for a group: the grouped table's <details id> */
string groupAnchor(string sAxisUrl, string sGroup){ return sAxisUrl ~ "#" ~ encodeComponent(sGroup); }

struct Axis { string key; string label; string url; }
/* Left to right this reads as the data flow: hardware makes packets, packets
 * unpack into datasets, datasets calibrate to quicklook, finished level 2
 * data sit in tables.  URLs keep their short internal names. */
static immutable Axis[] AXES = [
	Axis("hw",   "Hardware",  "/hw"),
	Axis("lv0",  "Level 0",   "/lv0"),
	Axis("lv1",  "Level 1",   "/lv1"),
	Axis("ql",   "Quicklook", "/ql"),
	Axis("lv2",  "Level 2",   "/lv2"),
	Axis("idx",  "Index",     "/idx"),
];

string layout(ref Ctx ctx, ref Page pg)
{
	string sMission = g_conf.title;
	auto o = appender!string();
	o ~= "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">\n";
	o ~= format!"<title>%s - %s</title>\n"(esc(pg.title), esc(sMission));
	o ~= `<meta name="viewport" content="width=device-width, initial-scale=1">` ~ "\n";
	o ~= format!`<link rel="stylesheet" href="%s">`(u("/static/dastlm_admin.css")) ~ "\n";
	o ~= format!`<link rel="icon" href="%s" type="image/png">`(u("/static/logo.png")) ~ "\n";
	o ~= "</head><body>\n";

	o ~= `<header class="top">`;
	// The mission name is the home link; no tab is lit on the home page,
	// which is the usual signal that you are at the top
	o ~= format!`<a class="mission" href="%s"><span class="name">%s</span><span class="sub">telemetry definitions</span></a>`(u("/"), esc(sMission));
	o ~= `<nav class="axes">`;
	foreach(ax; AXES)
		o ~= format!`<a href="%s"%s>%s</a>`(u(ax.url), ax.key == pg.axis ? ` class="cur"` : "", ui("axis." ~ ax.key, ax.label));
	o ~= `</nav>`;
	o ~= `<div class="who">`;
	if(ctx.sess is null){
		o ~= format!`<span class="badge ro">read-only as %s</span> `(esc(ctx.user));
		if(! g_conf.noLogin)
			o ~= format!`<a class="btn" href="%s">Log in</a>`(u("/login?next=" ~ encodeComponent(ctx.cgi.requestUri)));
	}
	else{
		o ~= format!`<span class="badge %s">%s as %s</span> `(
			ctx.canWrite ? "rw" : "ro", ctx.canWrite ? "can edit" : "read-only", esc(ctx.user));
		o ~= format!`<form method="post" action="%s" class="inline"><button class="btn">Log out</button></form>`(u("/logout"));
	}
	o ~= "</div></header>\n";

	// Breadcrumbs: axis, then whatever the page put after it
	if(pg.crumbs.length || pg.sibs.length){
		o ~= `<nav class="crumbs">`;
		foreach(ax; AXES) if(ax.key == pg.axis) o ~= href(ax.url, ui("axis." ~ ax.key, ax.label));
		foreach(c; pg.crumbs) o ~= " &rsaquo; " ~ (c[1].length ? href(c[1], c[0]) : esc(c[0]));
		o ~= "</nav>\n";
		if(pg.sibs.length) o ~= pg.sibs ~ "\n";
	}

	o ~= `<div class="panes">`;
	if(pg.list.length){
		o ~= `<section class="pane list">` ~ pg.list ~ "</section>\n";
		o ~= `<section class="pane detail">` ~ pg.detail ~ "</section>\n";
	}
	else{
		o ~= `<section class="pane main">` ~ pg.detail ~ "</section>\n";
	}
	o ~= "</div>\n";

	o ~= format!`<footer><a class="logo" href="https://github.com/das-developers/dasTelem" title="dasTelem"><img src="%s" alt="dasTelem"></a>`(u("/static/logo.png"));
	o ~= format!`<div class="ver">dastlm_admin %s%s</div>`(VERSION, g_schemaVer.length ? " &middot; schema " ~ esc(g_schemaVer) : "");
	/* Host, port, role and conf path are printed to the log at startup, where
	 * the operator reads them.  A public page has no use for them and they
	 * make a tidy reconnaissance gift, so the footer keeps only the time. */
	o ~= format!`<div class="src">%s UTC</div></footer>`(
		Clock.currTime(UTC()).toISOExtString()[0..19]
	);
	o ~= format!`<script src="%s"></script>`(u("/static/site.js"));
	foreach(s; pg.scripts) o ~= format!`<script src="%s"></script>`(u("/static/" ~ s));
	o ~= "\n</body></html>\n";
	return o.data;
}

/* ************************************************************************ */
/* URLs                                                                     */

/* Packet IDs are mission-unique, so a packet page needs no instrument in
 * its URL; the parameter stays for call-site symmetry. */
string instUrl(string sInst){ return "/hw/" ~ encodeComponent(sInst); }
string hexId(string sL0id){ return format!"%03x"(sL0id.to!int); }
string pktUrl(string sInst, string sL0id){ return "/lv0/" ~ hexId(sL0id); }
string dsUrl(string sInst, string sDs){ return "/lv1/" ~ encodeComponent(sInst) ~ "/" ~ encodeComponent(sDs); }
string modelUrl(string sInst, string sModel){ return instUrl(sInst) ~ "/model/" ~ encodeComponent(sModel); }
string asmUrl(string sAsm){ return "/hw/asm/" ~ encodeComponent(sAsm); }
string calUrl(string sInst, string sDs){ return "/ql/" ~ encodeComponent(sInst) ~ "/" ~ encodeComponent(sDs); }
string frameUrl(string sFrame){ return "/ql/frame/" ~ encodeComponent(sFrame); }
string compsysUrl(string sCs){ return "/ql/compsys/" ~ encodeComponent(sCs); }
string idxUrl(string sTbl){ return "/idx/" ~ sTbl; }

/* ************************************************************************ */
/* Shared queries                                                           */

/* Bulk table inventory from pg_catalog only: instant, no table scans.
 * reltuples is the planner's estimate; -1 or 0 means never analyzed. */
enum SQL_BULK = `
with bulk as (
select c.relname as tbl, upper(m[1]) as instrument, m[2] as model,
       ('x' || lpad(m[3], 8, '0'))::bit(32)::int as l0id,
       greatest(c.reltuples, 0)::bigint as est_rows,
       pg_size_pretty(pg_total_relation_size(c.oid)) as size,
       pg_total_relation_size(c.oid) as bytes
  from pg_class c
  cross join lateral regexp_match(c.relname, '^l0([a-z0-9]+)_([a-z0-9]+)_x([0-9a-f]+)_t$') m
 where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and m is not null
)`;

enum SQL_PKTS = `
select p.instrument, p.l0id, to_hex(p.l0id::int) as hex, p.label, p.convention, p.max_bytes, p.segments, p.compressed,
       (select count(*) from ds_var_chan_t c where c.l0id = p.l0id) as channels,
       (select count(*) from pkt_subcom_t s where s.l0id = p.l0id) as subcoms
  from pkt_type_t p`;

enum SQL_DSETS = `
select d.instrument, d.dataset, d.l1id as das_id,
       (select count(*) from ds_dim_t x where x.instrument = d.instrument and x.dataset = d.dataset) as dims,
       (select count(*) from ds_var_t v where v.instrument = d.instrument and v.dataset = d.dataset) as vars,
       (select count(*) from ds_var_chan_t c where c.instrument = d.instrument and c.dataset = d.dataset) as channels,
       (select count(*) from cal_var_t k where k.instrument = d.instrument and k.dataset = d.dataset) as cal_vars
  from ds_t d`;

CellFmt linkPkt(string sInstCol = "instrument")
{
	return (immutable Row r, string sCol, string sHtml){
		if(sCol == "hex") return href(pktUrl(val(r, sInstCol), val(r, "l0id")), "0x" ~ val(r, "hex"));
		if(sCol == "instrument") return href(instUrl(val(r, "instrument")), val(r, "instrument"));
		return sHtml;
	};
}

CellFmt linkDs()
{
	return (immutable Row r, string sCol, string sHtml){
		if(sCol == "dataset") return href(dsUrl(val(r, "instrument"), val(r, "dataset")), val(r, "dataset"));
		if(sCol == "instrument") return href(instUrl(val(r, "instrument")), val(r, "instrument"));
		return sHtml;
	};
}

CellFmt linkBulk()
{
	return (immutable Row r, string sCol, string sHtml){
		if(sCol == "instrument") return href(instUrl(val(r, "instrument")), val(r, "instrument"));
		if(sCol == "model") return href(modelUrl(val(r, "instrument"), val(r, "model")), val(r, "model"));
		if(sCol == "l0id")  return href(pktUrl(val(r, "instrument"), val(r, "l0id")), "0x" ~ hexId(val(r, "l0id")));
		if(sCol == "tbl")   return href("/storage/" ~ val(r, "tbl"), val(r, "tbl"));
		return sHtml;
	};
}

/* Links for whatever key columns a row happens to carry: the generic
 * formatter for Index pages, where any metadata table may show up. */
CellFmt linkAny()
{
	return (immutable Row r, string sCol, string sHtml){
		bool bInst = r.has("instrument") && !r["instrument"].isNull;
		switch(sCol){
		case "instrument": return href(instUrl(val(r, "instrument")), val(r, "instrument"));
		case "dataset":
			if(bInst && r.has("l1id")) return href(dsUrl(val(r, "instrument"), val(r, "dataset")), val(r, "dataset"));
			if(bInst) return href(dsUrl(val(r, "instrument"), val(r, "dataset")), val(r, "dataset"));
			return sHtml;
		case "model":
			return bInst && !r["model"].isNull ? href(modelUrl(val(r, "instrument"), val(r, "model")), val(r, "model")) : sHtml;
		case "assembly": return href(asmUrl(val(r, "assembly")), val(r, "assembly"));
		case "l0id":
			return r["l0id"].isNull ? sHtml : href(pktUrl("", val(r, "l0id")), "0x" ~ hexId(val(r, "l0id")));
		default: return sHtml;
		}
	};
}

RowCls curRow(string sCol, string sCur)
{
	return (immutable Row r){ return val(r, sCol) == sCur ? "cur" : null; };
}

/* ************************************************************************ */
/* Mission (home)                                                           */

string pageHome(ref Ctx ctx)
{
	auto o = appender!string();
	Answer aDb = ctx.q("select current_database() as db, version() as server");
	o ~= format!"<h1>%s</h1>"(esc(g_conf.title));
	o ~= propsOf(ctx, "mis_prop_t", "true", null, null);

	o ~= "<h2>Instruments</h2>\n";
	Answer aInst = ctx.q(`
		select i.instrument, i._comment as notes,
		       (select count(*) from inst_model_t m where m.instrument = i.instrument) as models,
		       (select count(*) from pkt_type_t p where p.instrument = i.instrument) as packet_types,
		       (select count(*) from ds_t d where d.instrument = i.instrument) as datasets,
		       (select count(*) from cal_var_t c where c.instrument = i.instrument) as cal_vars
		  from inst_t i order by i.instrument`);
	o ~= tableOf(aInst, linkBulk());

	o ~= `<div class="cols"><div>`;
	o ~= "<h2>Assemblies</h2>\n";
	Answer aAsm = ctx.q(`
		select a.assembly, a.l0id as asm_id, a.notes,
		       (select count(*) from asm_member_t m where m.assembly = a.assembly) as members
		  from asm_t a order by a.assembly`);
	o ~= tableOf(aAsm, (immutable Row r, string sCol, string sHtml){
		return sCol == "assembly" ? href(asmUrl(val(r, "assembly")), val(r, "assembly")) : sHtml;
	});
	o ~= `</div><div>`;
	o ~= "<h2>Bulk packet storage</h2>\n";
	Answer aBulk = ctx.q(SQL_BULK ~ `
		select instrument, count(*) as tables, sum(est_rows) as est_rows, pg_size_pretty(sum(bytes)) as size
		  from bulk group by instrument order by instrument`);
	o ~= tableOf(aBulk, linkBulk());
	o ~= "</div></div>\n";

	o ~= "<h2>Versions</h2>\n";
	o ~= tableOf(ctx.q("select item, applies, version, revdate from version_t order by item, applies"));

	o ~= "<h2>Recent merges</h2>\n";
	try{
		o ~= tableOf(ctx.q(`select run_id, src_db, mode, started_at, completed_at, status
		                    from merge_t order by run_id desc limit 5`));
	}
	catch(Exception ex){
		o ~= `<p class="null">(no merge_t table in this database)</p>`;
	}
	o ~= format!`<p class="mute">Database <code>%s</code> on %s</p>`(
		esc(val(aDb[0], "db")), esc(val(aDb[0], "server").split(",")[0]));
	return o.data;
}

/* ************************************************************************ */
/* Instruments                                                              */

string listInsts(ref Ctx ctx)
{
	auto o = appender!string();
	o ~= format!"<h1>%s</h1>\n"(ui("hw.title", "Hardware"));
	o ~= `<p class="mute">Everything that produces packets: science instruments, spacecraft bus sensors, the guidance computer.
	Each has hardware models (flight, engineering, emulated), and models are bolted into assemblies for a span of time.</p>` ~ "\n";
	o ~= "<h2>Instruments</h2>\n";
	Answer aInst = ctx.q(`
		select i.instrument, i._comment as notes,
		       (select count(*) from inst_model_t m where m.instrument = i.instrument) as models,
		       (select count(*) from pkt_type_t p where p.instrument = i.instrument) as packet_types,
		       (select count(*) from ds_t d where d.instrument = i.instrument) as datasets
		  from inst_t i order by i.instrument`);
	o ~= tableOf(aInst, linkBulk());
	o ~= "<h2>Assemblies</h2>\n";
	o ~= tableOf(ctx.q(`
		select a.assembly, a.l0id as asm_id, a.notes,
		       (select count(*) from asm_member_t m where m.assembly = a.assembly) as members
		  from asm_t a order by a.assembly`), (immutable Row r, string sCol, string sHtml){
		return sCol == "assembly" ? href(asmUrl(val(r, "assembly")), val(r, "assembly")) : sHtml;
	});
	return o.data;
}

string pageInst(ref Ctx ctx, string sInst)
{
	Answer aI = ctx.q("select instrument, _comment from inst_t where instrument = $1", [sInst]);
	if(aI.length == 0) return null;
	auto o = appender!string();
	o ~= format!"<h1>%s</h1>"(esc(sInst));
	if(!aI[0]["_comment"].isNull) o ~= format!"<p>%s</p>"(esc(val(aI[0], "_comment")));
	o ~= propsOf(ctx, "inst_prop_t", "instrument = $1", [sInst], ["instrument"]);

	o ~= "<h2>Hardware models</h2>\n";
	o ~= tableOf(listModelsQ(ctx, sInst), (immutable Row r, string sCol, string sHtml){
		return sCol == "model" ? href(modelUrl(sInst, val(r, "model")), val(r, "model")) : sHtml;
	});

	o ~= "<h2>Datasets</h2>\n";
	o ~= tableOf(ctx.q(SQL_DSETS ~ " where d.instrument = $1 order by d.seq", [sInst]), linkDs(), ["instrument"]);
	o ~= "<h2>Packet types</h2>\n";
	o ~= tableOf(ctx.q(SQL_PKTS ~ " where p.instrument = $1 order by p.l0id", [sInst]), linkPkt(), ["instrument", "l0id"]);


	o ~= "<h2>Bulk packet storage</h2>\n";
	o ~= tableOf(ctx.q(SQL_BULK ~ "select * from bulk where instrument = upper($1) order by model, l0id", [sInst]),
	             linkBulk(), ["bytes", "instrument"]);
	return o.data;
}

Answer listModelsQ(ref Ctx ctx, string sInst)
{
	return ctx.q(`
		select m.model, m.mid, m._comment as notes,
		       (select count(*) from inst_model_prop_t p where p.instrument = m.instrument and p.model = m.model) as props,
		       (select count(*) from asm_member_t a where a.instrument = m.instrument and a.model = m.model) as assemblies
		  from inst_model_t m where m.instrument = $1 order by m.mid`, [sInst]);
}

string pageModel(ref Ctx ctx, string sInst, string sModel)
{
	Answer aM = ctx.q("select * from inst_model_t where instrument = $1 and model = $2", [sInst, sModel]);
	if(aM.length == 0) return null;
	auto o = appender!string();
	o ~= format!"<h1>%s model %s</h1>"(esc(sInst), esc(sModel));
	o ~= recordOf(aM, 0, ["instrument", "model"]);
	o ~= propsOf(ctx, "inst_model_prop_t", "instrument = $1 and model = $2", [sInst, sModel], ["instrument", "model"]);

	o ~= "<h2>Assembly membership</h2>\n";
	o ~= tableOf(ctx.q(`select assembly, from_tt2k(ttbeg)::timestamp(0) as begin, from_tt2k(ttend)::timestamp(0) as "end"
	                    from asm_member_t where instrument = $1 and model = $2 order by ttbeg`, [sInst, sModel]),
		(immutable Row r, string sCol, string sHtml){
			return sCol == "assembly" ? href(asmUrl(val(r, "assembly")), val(r, "assembly")) : sHtml;
		});

	o ~= "<h2>Bulk packet storage</h2>\n";
	Answer aB = ctx.q(SQL_BULK ~ "select * from bulk where instrument = upper($1) and model = lower($2) order by l0id", [sInst, sModel]);
	if(aB.length == 0){
		o ~= `<p class="null">(no L0 tables for this model)</p>`;
	}
	else{
		// Time coverage per table.  min/max on the tt2k primary key are
		// index-only lookups, so this stays fast even on 30M-row tables.
		o ~= `<table class="grid"><thead><tr><th>packet</th><th>table</th><th class="num">est. rows</th>` ~
		     `<th class="num">size</th><th>first (UTC)</th><th>last (UTC)</th></tr></thead><tbody>`;
		foreach(iRow; 0 .. aB.length){
			immutable Row r = aB[iRow];
			string sTbl = val(r, "tbl");
			Answer aT = ctx.q(format!`select from_tt2k((select min(tt2k) from "%s"))::timestamp(0) as beg,
			                                 from_tt2k((select max(tt2k) from "%s"))::timestamp(0) as fin`(sTbl, sTbl));
			string sBeg = aT[0][0].isNull ? `<span class="null">empty</span>` : esc(aT[0][0].as!string);
			string sFin = aT[0][1].isNull ? `<span class="null">empty</span>` : esc(aT[0][1].as!string);
			o ~= format!`<tr><td>%s</td><td>%s</td><td class="num">%s</td><td class="num">%s</td><td>%s</td><td>%s</td></tr>`(
				href(pktUrl(sInst, val(r, "l0id")), "0x" ~ hexId(val(r, "l0id"))),
				href("/storage/" ~ sTbl, sTbl), val(r, "est_rows"), val(r, "size"), sBeg, sFin);
		}
		o ~= "</tbody></table>\n";
	}
	return o.data;
}

/* ************************************************************************ */
/* Assemblies                                                               */

string listAsms(ref Ctx ctx)
{
	auto o = appender!string();
	o ~= "<h1>Assemblies</h1>\n";
	o ~= `<p class="mute">Instrument models bolted together for a span of time: spacecraft, emulators, test benches.</p>`;
	Answer aAsm = ctx.q(`
		select a.assembly, a.l0id as asm_id, a.notes,
		       (select count(*) from asm_member_t m where m.assembly = a.assembly) as members
		  from asm_t a order by a.assembly`);
	o ~= tableOf(aAsm, (immutable Row r, string sCol, string sHtml){
		return sCol == "assembly" ? href(asmUrl(val(r, "assembly")), val(r, "assembly")) : sHtml;
	});
	return o.data;
}

string pageAsm(ref Ctx ctx, string sAsm)
{
	Answer a = ctx.q("select assembly, l0id as asm_id, notes from asm_t where assembly = $1", [sAsm]);
	if(a.length == 0) return null;
	auto o = appender!string();
	o ~= format!"<h1>Assembly %s</h1>"(esc(sAsm));
	if(!a[0]["notes"].isNull) o ~= format!"<p>%s</p>"(esc(val(a[0], "notes")));
	o ~= recordOf(a, 0, ["assembly", "notes"]);
	o ~= propsOf(ctx, "asm_prop_t", "assembly = $1", [sAsm], ["assembly"]);
	o ~= "<h2>Members</h2>\n";
	o ~= tableOf(ctx.q(`select instrument, model, from_tt2k(ttbeg)::timestamp(0) as begin, from_tt2k(ttend)::timestamp(0) as "end"
	                    from asm_member_t where assembly = $1 order by instrument, ttbeg`, [sAsm]), linkBulk());
	return o.data;
}

/* ************************************************************************ */
/* Packets and the byte map                                                 */

string listPkts(ref Ctx ctx, string sInst, string sCurHex)
{
	auto o = appender!string();
	string sWhere = sInst.length ? " where p.instrument = $1" : "";
	o ~= sInst.length ? format!"<h1>%s packets</h1>\n"(esc(sInst)) : format!"<h1>%s</h1>\n"(ui("lv0.title", "Level 0 Packets"));
	if(sInst.length == 0)
		o ~= `<p class="mute">Level 0 is the telemetry as received: binary packets, one type per packet ID.  Each type
		is defined once here and stored once per hardware model.</p>` ~ "\n";
	o ~= "<h2>Packet types <small>by instrument</small></h2>\n";
	o ~= groupedTable(ctx.q(SQL_PKTS ~ sWhere ~ " order by p.instrument, p.l0id", sInst.length ? [sInst] : null),
	                  "instrument", linkPkt(), ["l0id"], Fold.closed, instNotes(ctx), (string g) => instUrl(g));
	if(sInst.length == 0){
		o ~= "<h2>Stored packets</h2>\n";
		o ~= tableOf(ctx.q(SQL_BULK ~ `
			select instrument, count(*) as tables, sum(est_rows) as est_rows, pg_size_pretty(sum(bytes)) as size
			  from bulk group by instrument order by instrument`), linkBulk());
		o ~= `<details><summary>Every level 0 table</summary>`;
		o ~= tableOf(ctx.q(SQL_BULK ~ "select * from bulk order by instrument, model, l0id"), linkStorage(), ["bytes"]);
		o ~= "</details>\n";
	}
	return o.data;
}

/* One drawn region of the packet: a header field, a subcom ID slot, or a
 * run of values from one channel.  Bit positions, half-open. */
struct Span { int beg; int end; int iReg; }

struct Region {
	string kind;     // "hdr", "subid", "chan", "base"
	string label;    // short text for the legend
	string detail;   // html for the right pane when clicked
	string color;
	int    nSpans;   // before merging, for the legend
}

/* Golden-angle hue walk: neighbours in the legend get well separated hues */
string regionColor(size_t i, string kind)
{
	if(kind == "base")  return "#c7d3e3";
	if(kind == "hdr")   return "#8aa4c8";
	if(kind == "subid") return "#3d3d3d";
	double h = (i * 137.508) % 360.0;
	return format!"hsl(%.0f, 62%%, 58%%)"(h);
}

/* Walk a channel's extraction rule and emit one span per value.  The
 * decoder's rule: values are `bits` wide starting at each `start[k]`,
 * with `pad[k]` bits skipped after every `padevery[k]` values.  Spans are
 * merged when adjacent so a run of 21 contiguous 12-bit values is one
 * rectangle.  `items` is taken per start entry.  A guard stops runaway
 * metadata (start beyond the packet, zero-width fields). */
void chanSpans(ref Span[] aOut, int iReg, int[] aStart, int nBits, int[] aPad, int[] aEvery, int nItems, int nPktBits)
{
	if(nBits <= 0 || nItems <= 0) return;
	foreach(k, nStart; aStart){
		int nPad   = aPad.length   ? aPad[min(k, aPad.length - 1)]     : 0;
		int nEvery = aEvery.length ? aEvery[min(k, aEvery.length - 1)] : 1;
		if(nEvery <= 0) nEvery = 1;
		int pos = nStart;
		int runBeg = pos;
		foreach(i; 0 .. nItems){
			if(pos >= nPktBits) break;
			int next = pos + nBits;
			bool bGap = (nPad > 0) && ((i + 1) % nEvery == 0);
			if(bGap || i + 1 == nItems){
				aOut ~= Span(runBeg, min(next, nPktBits), iReg);
				runBeg = next + (bGap ? nPad : 0);
			}
			pos = next + (bGap ? nPad : 0);
		}
	}
}

/* The map itself: an SVG of bytesPerRow bytes per row, one <rect> per
 * merged span (or per alternative when sub-commutated channels share a
 * span), plus a legend and one hidden <template> per region holding the
 * detail html that the JS swaps into the right pane on click. */
string pktMap(ref Ctx ctx, string sInst, int nL0id, immutable Row rPkt)
{
	int nBytes = val(rPkt, "max_bytes", "0").to!int;
	int nPktBits = nBytes * 8;
	Region[] aReg;
	Span[] aSpan;

	// Base convention header (CCSDS primary header is 6 bytes)
	Answer aBase = ctx.q("select base, info from pkt_base_t where convention = $1", [val(rPkt, "convention")]);
	if(aBase.length && val(aBase[0], "base").toLower() == "ccsds"){
		aReg ~= Region("base", "CCSDS primary header",
			`<h2>CCSDS primary header</h2><p>Bits 0 to 47: version, type, APID, sequence flags and count, length.</p>` ~
			format!`<p class="mute">%s</p>`(esc(val(aBase[0], "info"))), regionColor(0, "base"), 1);
		aSpan ~= Span(0, 48, 0);
	}

	// Convention header fields
	Answer aH = ctx.q("select field, start, bits, enc, units, info from pkt_hdr_t where convention = $1 and start is not null order by start",
	                  [val(rPkt, "convention")]);
	foreach(i; 0 .. aH.length){
		immutable Row r = aH[i];
		int iReg = cast(int) aReg.length;
		aReg ~= Region("hdr", val(r, "field"),
			format!`<h2>Header field %s</h2>`(esc(val(r, "field"))) ~ recordOf(aH, i), regionColor(iReg, "hdr"), 1);
		int b = val(r, "start", "0").to!int;
		aSpan ~= Span(b, b + val(r, "bits", "0").to!int, iReg);
	}

	// Sub-commutation ID slots: numids of them, idbits wide, idpad apart
	Answer aS = ctx.q("select subcom, idstart, idbits, numids, idpad, idenc from pkt_subcom_t where l0id = $1::int order by idstart",
	                  [nL0id.to!string]);
	foreach(i; 0 .. aS.length){
		immutable Row r = aS[i];
		int iReg = cast(int) aReg.length;
		int nIds = val(r, "numids", "1").to!int, nIdBits = val(r, "idbits", "0").to!int;
		aReg ~= Region("subid", "subcom ID " ~ val(r, "subcom"),
			format!`<h2>Sub-commutation ID <code>%s</code></h2><p>Which of several alternative values occupies the gated region is decided at run time by reading this field.</p>`(esc(val(r, "subcom"))) ~
			recordOf(aS, i), regionColor(iReg, "subid"), nIds);
		int pos = val(r, "idstart", "0").to!int;
		foreach(k; 0 .. nIds){
			if(pos >= nPktBits) break;
			aSpan ~= Span(pos, pos + nIdBits, iReg);
			pos += nIdBits + val(r, "idpad", "0").to!int;
		}
	}

	// Channels: which dataset variables read which bits
	Answer aC = ctx.q(`
		select c.dataset, c.param, c.use, c.subcom, c.subid, c.items, c.bytes, c.enc, c.isseq,
		       c.start, c.bits, c.pad, c.padevery, c.seqref, c.seqdata, v.units, v.semantic, v.shape, v.cnames
		  from ds_var_chan_t c left join ds_var_t v using (instrument, dataset, param, use)
		 where c.l0id = $1::int order by c.dataset, c.start[1], c.param, c.use`, [nL0id.to!string]);
	string[] aDerived;
	foreach(i; 0 .. aC.length){
		immutable Row r = aC[i];
		string sName = val(r, "dataset") ~ " " ~ val(r, "param") ~ (val(r, "use") == "center" ? "" : " " ~ val(r, "use"));
		string sSub = r["subcom"].isNull ? "" : format!" when %s = %s"(val(r, "subcom"), val(r, "subid").replace("{", "").replace("}", ""));
		if(r["start"].isNull){
			aDerived ~= format!"<li>%s <span class=\"mute\">%s %s</span></li>"(esc(sName), esc(val(r, "seqref")), esc(val(r, "seqdata")));
			continue;
		}
		int iReg = cast(int) aReg.length;
		size_t nBefore = aSpan.length;
		chanSpans(aSpan, iReg, pgInts(val(r, "start")), val(r, "bits", "0").to!int, pgInts(val(r, "pad")),
		          pgInts(val(r, "padevery")), val(r, "items", "1").to!int, nPktBits);
		string sDetail = format!`<h2>%s%s</h2>`(esc(sName), esc(sSub)) ~
			format!`<p>%s &rsaquo; %s</p>`(href(dsUrl(sInst, val(r, "dataset")), "dataset " ~ val(r, "dataset")),
			                               href(dsUrl(sInst, val(r, "dataset")) ~ "#" ~ val(r, "param"), "variable " ~ val(r, "param"))) ~
			recordOf(aC, i, ["dataset", "param"]);
		aReg ~= Region("chan", sName ~ sSub, sDetail, regionColor(iReg, "chan"), cast(int)(aSpan.length - nBefore));
	}

	// Group spans that cover exactly the same bits: sub-commutated
	// alternatives.  They share the cell as horizontal slices.
	aSpan.sort!((a, b) => a.beg != b.beg ? a.beg < b.beg : (a.end != b.end ? a.end < b.end : a.iReg < b.iReg));

	enum BPR = 32;                 // bytes per row
	enum BITW = 2.5;               // px per bit
	enum ROWH = 18, GAP = 3, GUTTER = 44;
	int nRows = (nBytes + BPR - 1) / BPR;
	double w = GUTTER + BPR * 8 * BITW + 4;
	double h = nRows * (ROWH + GAP) + 16;

	auto o = appender!string();
	o ~= format!`<div class="bytemap-wrap"><svg id="bytemap" class="bytemap" viewBox="0 0 %.0f %.0f" width="%.0f" height="%.0f">`(w, h, w, h);
	// Byte ruler across the top and row offsets down the side
	foreach(b; 0 .. BPR){
		if(b % 4 == 0)
			o ~= format!`<text class="ruler" x="%.1f" y="10">%d</text>`(GUTTER + b * 8 * BITW + 1, b);
	}
	foreach(iRow; 0 .. nRows){
		double y = 14 + iRow * (ROWH + GAP);
		o ~= format!`<text class="ruler" x="%d" y="%.1f">%d</text>`(GUTTER - 6, y + ROWH - 5, iRow * BPR);
		o ~= format!`<rect class="row" x="%d" y="%.1f" width="%.1f" height="%d"/>`(GUTTER, y, BPR * 8 * BITW, ROWH);
	}

	size_t i = 0;
	while(i < aSpan.length){
		size_t j = i + 1;
		while(j < aSpan.length && aSpan[j].beg == aSpan[i].beg && aSpan[j].end == aSpan[i].end) ++j;
		size_t nAlt = j - i;
		foreach(k; i .. j){
			Span s = aSpan[k];
			double sliceH = cast(double) ROWH / nAlt;
			double yOff = (k - i) * sliceH;
			// A span may wrap across rows: draw one rect per row piece
			int b = s.beg;
			while(b < s.end){
				int rowEnd = (b / (BPR * 8) + 1) * BPR * 8;
				int e = min(s.end, rowEnd);
				int iRow = b / (BPR * 8);
				double x = GUTTER + (b % (BPR * 8)) * BITW;
				double y = 14 + iRow * (ROWH + GAP) + yOff;
				Region* reg = &aReg[s.iReg];
				o ~= format!`<rect class="r %s" data-r="%d" x="%.1f" y="%.1f" width="%.1f" height="%.1f" fill="%s"><title>%s: bits %d-%d</title></rect>`(
					reg.kind, s.iReg, x, y, (e - b) * BITW, sliceH, reg.color, esc(reg.label), b, e - 1);
				b = e;
			}
		}
		i = j;
	}
	o ~= "</svg></div>\n";

	// Legend: one chip per region, same data-r hooks as the rects
	o ~= `<ul class="legend">`;
	foreach(iReg, reg; aReg){
		o ~= format!`<li data-r="%d"><span class="swatch" style="background:%s"></span>%s`(iReg, reg.color, esc(reg.label));
		if(reg.kind == "chan" && reg.nSpans > 1) o ~= format!` <span class="count">%d</span>`(reg.nSpans);
		o ~= "</li>";
	}
	o ~= "</ul>\n";
	if(aDerived.length){
		o ~= `<h3>Derived, not read from bytes</h3><ul class="derived">` ~ aDerived.join("") ~ "</ul>\n";
	}
	foreach(iReg, reg; aReg)
		o ~= format!`<template id="r-%d">%s</template>`(iReg, reg.detail);
	return o.data;
}

/* Right pane for a packet: click target first, then the packet's own facts */
string pktInfo(ref Ctx ctx, string sInst, int nL0id, Answer aP)
{
	auto o = appender!string();
	o ~= `<div id="region"><p class="hint">Click an area of the map, or a legend entry, to see what reads those bits.</p></div>`;
	o ~= "<h2>Packet</h2>\n";
	o ~= recordOf(aP, 0, ["instrument", "l0id", "label"]);
	o ~= propsOf(ctx, "pkt_type_prop_t", "l0id = $1::int", [nL0id.to!string], ["l0id"]);
	o ~= format!"<h2>Header fields <small>convention %s</small></h2>\n"(esc(val(aP[0], "convention")));
	o ~= tableOf(ctx.q("select field, start, bits, enc, units, info from pkt_hdr_t where convention = $1 order by start",
	                   [val(aP[0], "convention")]));
	o ~= "<h2>Stored packets</h2>\n";
	o ~= tableOf(ctx.q(SQL_BULK ~ "select * from bulk where instrument = upper($1) and l0id = $2::int order by model", [sInst, nL0id.to!string]),
	             linkBulk(), ["bytes", "instrument", "l0id"]);
	return o.data;
}

/* Fills pg.list (map) and pg.detail (info); returns false if no such packet */
bool pagePkt(ref Ctx ctx, ref Page pg, string sInst, string sHex)
{
	int nL0id;
	try{ nL0id = sHex.to!int(16); } catch(Exception){ return false; }
	Answer aP = sInst.length
		? ctx.q("select * from pkt_type_t where instrument = $1 and l0id = $2::int", [sInst, nL0id.to!string])
		: ctx.q("select * from pkt_type_t where l0id = $1::int", [nL0id.to!string]);
	if(aP.length == 0) return false;
	if(sInst.length == 0) sInst = val(aP[0], "instrument");

	string sLabel = val(aP[0], "label");
	pg.title = format!"%s 0x%03x"(sInst, nL0id);
	pg.list = format!"<h1>%s packet 0x%03x <small>%s</small></h1>\n"(esc(sInst), nL0id, esc(sLabel)) ~
		format!`<p class="mute">%s bytes, %s per row.  Colors show which dataset variable reads each bit; stacked slices are sub-commutated alternatives.</p>`(
			val(aP[0], "max_bytes"), "32") ~
		pktMap(ctx, sInst, nL0id, aP[0]);
	pg.detail = pktInfo(ctx, sInst, nL0id, aP);
	pg.scripts ~= "bytemap.js";
	return true;
}

/* ************************************************************************ */
/* Datasets                                                                 */

string listDsets(ref Ctx ctx, string sInst, string sCur)
{
	auto o = appender!string();
	string sWhere = sInst.length ? " where d.instrument = $1" : "";
	o ~= sInst.length ? format!"<h1>%s datasets</h1>\n"(esc(sInst)) : format!"<h1>%s</h1>\n"(ui("lv1.title", "Level 1 Datasets"));
	if(sInst.length == 0)
		o ~= `<p class="mute">Level 1 is the packet content unpacked into das datasets: named sets of variables sharing one
		coordinate space, still as raw integers.  Channels say which packet bits feed each variable.</p>` ~ "\n";
	o ~= "<h2>Datasets <small>by instrument</small></h2>\n";
	o ~= groupedTable(ctx.q(SQL_DSETS ~ sWhere ~ " order by d.instrument, d.seq", sInst.length ? [sInst] : null),
	                  "instrument", linkDs(), null, Fold.auto_, instNotes(ctx), (string g) => instUrl(g));
	return o.data;
}

/* Dataset page: the dim > var > channel tree.  Nested <details> gives a
 * collapsible tree with no JavaScript. */
string pageDs(ref Ctx ctx, string sInst, string sDs)
{
	Answer aD = ctx.q("select instrument, dataset, seq, l1id as das_id from ds_t where instrument = $1 and dataset = $2", [sInst, sDs]);
	if(aD.length == 0) return null;
	string[] aKey = [sInst, sDs];
	auto o = appender!string();
	o ~= format!"<h1>%s dataset %s</h1>"(esc(sInst), esc(sDs));
	o ~= recordOf(aD, 0, ["instrument", "dataset"]);
	o ~= propsOf(ctx, "ds_prop_t", "instrument = $1 and dataset = $2", aKey, ["instrument", "dataset"]);

	o ~= "<h2>Structure <small>dimension &rsaquo; variable &rsaquo; channel</small></h2>\n";
	Answer aDim = ctx.q(`select seq, param, axis, pdim, coord, defout from ds_dim_t
	                     where instrument = $1 and dataset = $2 order by seq`, aKey);
	foreach(iDim; 0 .. aDim.length){
		immutable Row d = aDim[iDim];
		string sDim = val(d, "param");
		string sAxis = val(d, "axis");
		o ~= format!`<details class="tree" id="%s"><summary><span class="kind">dim</span> <b>%s</b> `(esc(sDim), esc(sDim));
		o ~= format!`<span class="mute">%s%s %s</span></summary>`(
			val(d, "coord") == "t" ? "coordinate" : "data",
			sAxis.length ? " axis " ~ esc(sAxis) : "",
			val(d, "pdim").length ? "(" ~ esc(val(d, "pdim")) ~ ")" : "");
		o ~= propsOf(ctx, "ds_dim_prop_t", "instrument = $1 and dataset = $2 and param = $3", aKey ~ sDim,
		             ["instrument", "dataset", "param"]);

		Answer aVar = ctx.q(`select use, comps, cnames, datasrc, semantic, units, shape, vardata from ds_var_t
		                     where instrument = $1 and dataset = $2 and param = $3 order by use`, aKey ~ sDim);
		foreach(iVar; 0 .. aVar.length){
			immutable Row v = aVar[iVar];
			string sUse = val(v, "use");
			o ~= format!`<details class="tree"><summary><span class="kind">var</span> <b>%s</b> `(esc(sUse));
			o ~= format!`<span class="mute">%s, %s comp, shape %s%s</span></summary>`(
				esc(val(v, "semantic")), val(v, "comps"), esc(val(v, "shape")),
				val(v, "units").length ? ", " ~ esc(val(v, "units")) : "");
			o ~= recordOf(aVar, iVar, ["use"]);
			o ~= propsOf(ctx, "ds_var_prop_t", "instrument = $1 and dataset = $2 and param = $3 and use = $4",
			             aKey ~ [sDim, sUse], ["instrument", "dataset", "param", "use"]);

			Answer aCh = ctx.q(`select c.l0id, to_hex(c.l0id::int) as hex, c.subcom, c.subid, c.items, c.bytes, c.enc, c.isseq,
			                           c.start, c.bits, c.pad, c.padevery, c.seqref, c.seqdata, v.cnames
			                      from ds_var_chan_t c left join ds_var_t v using (instrument, dataset, param, use)
			                     where c.instrument = $1 and c.dataset = $2 and c.param = $3 and c.use = $4 order by c.l0id`,
			                   aKey ~ [sDim, sUse]);
			if(aCh.length){
				o ~= `<details class="tree" open><summary><span class="kind">chan</span> read from packets</summary>`;
				o ~= tableOf(aCh, (immutable Row r, string sCol, string sHtml){
					if(sCol == "hex") return href(pktUrl(sInst, val(r, "l0id")), "0x" ~ val(r, "hex"));
					return sHtml;
				}, ["l0id", "cnames"]);
				o ~= "</details>";
			}
			o ~= "</details>\n";
		}
		o ~= "</details>\n";
	}

	o ~= format!"<h2>Calibration <small>%s</small></h2>\n"(href(calUrl(sInst, sDs), "quicklook rules"));
	Answer aCal = ctx.q(`select k.model, k.param, k.use, k.physdim, k.frame, k.compsys, k.dirs, k.caltype, k.caldata,
	                            k.units, k.semantic, k.extsrc, k.extdate, v.cnames
	                       from cal_var_t k left join ds_var_t v using (instrument, dataset, param, use)
	                      where k.instrument = $1 and k.dataset = $2 order by k.param, k.use, k.model`, aKey);
	o ~= tableOf(aCal, linkCal(sInst), ["cnames"]);
	return o.data;
}

/* ************************************************************************ */
/* Calibration: how level 1 raw integers become quicklook physical values   */

CellFmt linkCal(string sInst)
{
	return (immutable Row r, string sCol, string sHtml){
		string sI = sInst.length ? sInst : (r.has("instrument") ? val(r, "instrument") : "");
		if(sCol == "model" && r["model"].isNull) return `<span class="mute" title="rule applies to every model">all</span>`;
		if(sCol == "model" && sI.length) return href(modelUrl(sI, val(r, "model")), val(r, "model"));
		if(sCol == "frame" && !r["frame"].isNull) return href(frameUrl(val(r, "frame")), val(r, "frame"));
		if(sCol == "compsys" && !r["compsys"].isNull) return href(compsysUrl(val(r, "compsys")), val(r, "compsys"));
		if(sCol == "instrument") return href(instUrl(val(r, "instrument")), val(r, "instrument"));
		if(sCol == "dataset" && sI.length) return href(calUrl(sI, val(r, "dataset")), val(r, "dataset"));
		return sHtml;
	};
}

string listCal(ref Ctx ctx)
{
	auto o = appender!string();
	o ~= format!"<h1>%s</h1>\n"(ui("ql.title", "Quicklook Datasets"));
	o ~= `<p>dasTelem handles four data levels.  <b>L0</b> packets are the bytes as received.
	<b>L1</b> is the same content as raw integers, unpacked by the channel rules.  <b>QL</b>, quicklook,
	applies the simple calibrations below to reach physical units.  <b>L2</b> is fully calibrated data
	held in tables.  L3 and above are derived products, usually from several instruments, and are
	outside dasTelem.</p>` ~ "\n";
	o ~= `<p class="mute">Each rule turns one L1 variable into its QL form: a polynomial, a lookup table, or a
	map, sometimes per hardware model.  Vector rules also name the coordinate frame and component system.</p>` ~ "\n";

	o ~= format!"<h2>%s <small>by instrument</small></h2>\n"(ui("cal.datasets", "Datasets with calibration rules"));
	o ~= groupedTable(ctx.q(`
		select k.instrument, k.dataset, max(d.qlid) as das_id,
		       count(*) as rules,
		       count(distinct k.param) as variables,
		       string_agg(distinct coalesce(k.model, 'all'), ', ' order by coalesce(k.model, 'all')) as models,
		       string_agg(distinct k.caltype, ', ') as cal_types,
		       string_agg(distinct k.frame, ', ') as frames
		  from cal_var_t k left join ds_t d using (instrument, dataset)
		 group by k.instrument, k.dataset order by k.instrument, k.dataset`),
		"instrument", linkCal(""), null, Fold.auto_, instNotes(ctx), (string g) => instUrl(g));

	o ~= format!`<h2 id="frames">%s</h2>`(ui("cal.frames", "Coordinate frames")) ~ "\n";
	o ~= tableOf(ctx.q(`
		select f.frame, f.spkfrm, f.refbody, f.bodyfixed, f.origin, f.surface, f.summary,
		       (select count(*) from cal_var_t k where k.frame = f.frame) as ql_uses,
		       (select count(*) from tset_ds_var_t v where v.frame = f.frame) as l2_uses
		  from cal_frame_t f order by f.frame`), linkCal(""));

	o ~= format!`<h2 id="compsys">%s</h2>`(ui("cal.compsys", "Component systems")) ~ "\n";
	o ~= tableOf(ctx.q(`
		select c.compsys, c.dirs, c.needref, c.summary,
		       (select count(*) from cal_var_t k where k.compsys = c.compsys) as ql_uses
		  from cal_compsys_t c order by c.compsys`), linkCal(""));
	return o.data;
}

/* One dataset's rules, variable by variable, with the property overrides
 * that ride along for calibrated output. */
string pageCalDs(ref Ctx ctx, string sInst, string sDs)
{
	string[] aKey = [sInst, sDs];
	Answer aV = ctx.q(`select distinct param, use from cal_var_t where instrument = $1 and dataset = $2 order by param, use`, aKey);
	if(aV.length == 0) return null;
	auto o = appender!string();
	o ~= format!"<h1>%s %s <small>quicklook calibration</small></h1>\n"(esc(sInst), esc(sDs));
	Answer aQ = ctx.q("select qlid as das_id from ds_t where instrument = $1 and dataset = $2", aKey);
	if(aQ.length) o ~= recordOf(aQ);
	o ~= format!`<p class="mute">Raw definition: %s.</p>`(href(dsUrl(sInst, sDs), "dataset " ~ sDs));

	foreach(iV; 0 .. aV.length){
		string sParam = val(aV[iV], "param"), sUse = val(aV[iV], "use");
		o ~= format!`<h2>%s <small>%s</small></h2>`(esc(sParam), esc(sUse));
		Answer aR = ctx.q(`select k.model, k.physdim, k.frame, k.compsys, k.dirs, k.caltype, k.caldata, k.units, k.semantic,
		                          k.extsrc, k.extdate, v.cnames
		                     from cal_var_t k left join ds_var_t v using (instrument, dataset, param, use)
		                    where k.instrument = $1 and k.dataset = $2 and k.param = $3 and k.use = $4
		                    order by k.model nulls last`, aKey ~ [sParam, sUse]);
		o ~= tableOf(aR, linkCal(sInst), ["cnames"]);
		o ~= propsOf(ctx, "cal_var_prop_t", "instrument = $1 and dataset = $2 and param = $3 and use = $4",
		             aKey ~ [sParam, sUse], ["instrument", "dataset", "param", "use"]);
	}

	Answer aDP = ctx.q(`select * from cal_dim_prop_t where instrument = $1 and dataset = $2 order by param, model nulls first, pname`, aKey);
	if(aDP.length){
		o ~= "<h2>Property overrides <small>for calibrated output</small></h2>\n";
		o ~= tableOf(aDP, linkCal(sInst), ["instrument", "dataset"]);
	}
	return o.data;
}

string pageCalFrame(ref Ctx ctx, string sFrame)
{
	Answer a = ctx.q("select * from cal_frame_t where frame = $1", [sFrame]);
	if(a.length == 0) return null;
	auto o = appender!string();
	o ~= format!"<h1>Frame %s</h1>\n"(esc(sFrame));
	o ~= format!"<p>%s</p>"(esc(val(a[0], "summary")));
	o ~= recordOf(a, 0, ["frame", "summary"]);
	o ~= propsOf(ctx, "cal_frame_prop_t", "frame = $1", [sFrame], ["frame"]);
	o ~= "<h2>Used by quicklook rules</h2>\n";
	o ~= tableOf(ctx.q(`select instrument, dataset, param, use, model, compsys, physdim from cal_var_t
	                     where frame = $1 order by instrument, dataset, param, use, model`, [sFrame]), linkCal(""));
	o ~= "<h2>Used by level 2 datasets</h2>\n";
	o ~= tableOf(ctx.q(`select collection, dataset, param, use, compsys from tset_ds_var_t
	                     where frame = $1 order by collection, dataset, param, use`, [sFrame]), linkCal(""));
	return o.data;
}

string pageCalCompsys(ref Ctx ctx, string sCs)
{
	Answer a = ctx.q("select * from cal_compsys_t where compsys = $1", [sCs]);
	if(a.length == 0) return null;
	auto o = appender!string();
	o ~= format!"<h1>Component system %s</h1>\n"(esc(sCs));
	o ~= format!"<p>%s</p>"(esc(val(a[0], "summary")));
	o ~= recordOf(a, 0, ["compsys", "summary"]);
	o ~= "<h2>Used by quicklook rules</h2>\n";
	o ~= tableOf(ctx.q(`select instrument, dataset, param, use, model, frame, dirs from cal_var_t
	                     where compsys = $1 order by instrument, dataset, param, use, model`, [sCs]), linkCal(""));
	o ~= "<h2>Used by level 2 datasets</h2>\n";
	o ~= tableOf(ctx.q(`select collection, dataset, param, use, frame from tset_ds_var_t
	                     where compsys = $1 order by collection, dataset, param, use`, [sCs]), linkCal(""));
	return o.data;
}

/* ************************************************************************ */
/* Level 2: finished datasets living in tables, grouped in collections       */

string l2Url(string sColl, string sDs = ""){ return "/lv2/" ~ encodeComponent(sColl) ~ (sDs.length ? "/" ~ encodeComponent(sDs) : ""); }

CellFmt linkL2()
{
	return (immutable Row r, string sCol, string sHtml){
		if(sCol == "collection") return href(l2Url(val(r, "collection")), val(r, "collection"));
		if(sCol == "dataset" && r.has("collection")) return href(l2Url(val(r, "collection"), val(r, "dataset")), val(r, "dataset"));
		if(sCol == "tbl" && r.has("schema")) return href(storageUrl(val(r, "schema"), val(r, "tbl")), val(r, "tbl"));
		if(sCol == "frame" && !r["frame"].isNull) return href(frameUrl(val(r, "frame")), val(r, "frame"));
		if(sCol == "compsys" && !r["compsys"].isNull) return href(compsysUrl(val(r, "compsys")), val(r, "compsys"));
		return sHtml;
	};
}

string listL2(ref Ctx ctx)
{
	auto o = appender!string();
	o ~= format!"<h1>%s</h1>\n"(ui("lv2.title", "Level 2 Datasets"));
	o ~= `<p class="mute">Level 2 data are already calibrated and live in ordinary tables, one schema per collection.
	A collection groups related datasets the way an instrument groups its level 1 datasets, and an instance
	is one realization of the collection, typically one spacecraft.</p>` ~ "\n";
	o ~= "<h2>Datasets <small>by collection</small></h2>\n";
	string[string] mNotes;
	Answer aC = ctx.q("select collection, _comment from tset_t");
	foreach(i; 0 .. aC.length) mNotes[val(aC[i], "collection")] = esc(val(aC[i], "_comment"));
	o ~= groupedTable(ctx.q(`
		select d.collection, d.dataset, d._comment,
		       (select count(*) from tset_ds_dim_t x where x.collection = d.collection and x.dataset = d.dataset) as dims,
		       (select count(*) from tset_ds_var_t v where v.collection = d.collection and v.dataset = d.dataset) as vars,
		       (select count(*) from tset_ds_inst_t i where i.collection = d.collection and i.dataset = d.dataset) as tables
		  from tset_ds_t d order by d.collection, d.dataset`), "collection", linkL2(), null, Fold.auto_, mNotes, (string g) => l2Url(g));
	o ~= "<h2>Collections</h2>\n";
	o ~= tableOf(ctx.q(`
		select t.collection, t.dbschema as schema, t._comment,
		       (select count(*) from tset_ds_t d where d.collection = t.collection) as datasets,
		       (select count(*) from tset_inst_t i where i.collection = t.collection) as instances,
		       (select count(*) from tset_ds_inst_t x where x.collection = t.collection) as tables
		  from tset_t t order by t.collection`), linkL2());
	o ~= "<h2>Stored tables</h2>\n";
	o ~= tableOf(ctx.q(SQL_L2 ~ " order by t.collection, i.dataset, i.instance"), linkL2(), ["kind"]);
	return o.data;
}

string pageL2Coll(ref Ctx ctx, string sColl)
{
	Answer a = ctx.q("select * from tset_t where collection = $1", [sColl]);
	if(a.length == 0) return null;
	auto o = appender!string();
	o ~= format!"<h1>%s <small>level 2 collection</small></h1>\n"(esc(sColl));
	if(!a[0]["_comment"].isNull) o ~= format!"<p>%s</p>"(esc(val(a[0], "_comment")));
	o ~= format!`<p class="mute">Tables live in schema <code>%s</code>.</p>`(esc(val(a[0], "dbschema")));
	o ~= propsOf(ctx, "tset_prop_t", "collection = $1", [sColl], ["collection"]);

	o ~= "<h2>Datasets</h2>\n";
	o ~= tableOf(ctx.q(`
		select d.collection, d.dataset, d._comment,
		       (select count(*) from tset_ds_dim_t x where x.collection = d.collection and x.dataset = d.dataset) as dims,
		       (select count(*) from tset_ds_var_t v where v.collection = d.collection and v.dataset = d.dataset) as vars,
		       (select count(*) from tset_ds_inst_t i where i.collection = d.collection and i.dataset = d.dataset) as tables
		  from tset_ds_t d where d.collection = $1 order by d.dataset`, [sColl]), linkL2(), ["collection"]);

	o ~= "<h2>Instances</h2>\n";
	Answer aI = ctx.q(`select i.instance, i._comment,
	                          (select count(*) from tset_inst_prop_t p where p.collection = i.collection and p.instance = i.instance) as props
	                     from tset_inst_t i where i.collection = $1 order by i.instance`, [sColl]);
	o ~= tableOf(aI);
	foreach(i; 0 .. aI.length){
		string sInst = val(aI[i], "instance");
		o ~= format!`<h3>Instance %s</h3>`(esc(sInst));
		o ~= propsOf(ctx, "tset_inst_prop_t", "collection = $1 and instance = $2", [sColl, sInst], ["collection", "instance"]);
	}
	return o.data;
}

/* Level 2 dataset: same dimension > variable tree as level 1, then the
 * tables that hold each instance of it. */
string pageL2Ds(ref Ctx ctx, string sColl, string sDs)
{
	Answer aD = ctx.q("select * from tset_ds_t where collection = $1 and dataset = $2", [sColl, sDs]);
	if(aD.length == 0) return null;
	string[] aKey = [sColl, sDs];
	auto o = appender!string();
	o ~= format!"<h1>%s %s <small>level 2 dataset</small></h1>\n"(esc(sColl), esc(sDs));
	if(!aD[0]["_comment"].isNull) o ~= format!"<p>%s</p>"(esc(val(aD[0], "_comment")));
	o ~= propsOf(ctx, "tset_ds_prop_t", "collection = $1 and dataset = $2", aKey, ["collection", "dataset"]);

	o ~= "<h2>Tables</h2>\n";
	o ~= tableOf(ctx.q(SQL_L2 ~ " where t.collection = $1 and i.dataset = $2 order by i.instance", aKey), linkL2(),
	             ["collection", "dataset", "kind"]);

	o ~= "<h2>Structure <small>dimension &rsaquo; variable</small></h2>\n";
	Answer aDim = ctx.q(`select seq, param, axis, pdim, coord, defout from tset_ds_dim_t
	                     where collection = $1 and dataset = $2 order by seq`, aKey);
	foreach(iDim; 0 .. aDim.length){
		immutable Row d = aDim[iDim];
		string sDim = val(d, "param");
		string sAxis = val(d, "axis");
		o ~= format!`<details class="tree"><summary><span class="kind">dim</span> <b>%s</b> `(esc(sDim));
		o ~= format!`<span class="mute">%s%s %s</span></summary>`(
			val(d, "coord") == "t" ? "coordinate" : "data",
			sAxis.length ? " axis " ~ esc(sAxis) : "",
			val(d, "pdim").length ? "(" ~ esc(val(d, "pdim")) ~ ")" : "");
		o ~= propsOf(ctx, "tset_ds_dim_prop_t", "collection = $1 and dataset = $2 and param = $3", aKey ~ sDim,
		             ["collection", "dataset", "param"]);
		Answer aVar = ctx.q(`select use, comps, cnames, datasrc, semantic, units, shape, vardata, frame, compsys, dirs
		                     from tset_ds_var_t where collection = $1 and dataset = $2 and param = $3 order by use`, aKey ~ sDim);
		foreach(iVar; 0 .. aVar.length){
			immutable Row v = aVar[iVar];
			string sUse = val(v, "use");
			o ~= format!`<details class="tree"><summary><span class="kind">var</span> <b>%s</b> `(esc(sUse));
			o ~= format!`<span class="mute">%s, %s comp, shape %s%s</span></summary>`(
				esc(val(v, "semantic")), val(v, "comps"), esc(val(v, "shape")),
				val(v, "units").length ? ", " ~ esc(val(v, "units")) : "");
			o ~= recordOf(aVar, iVar, ["use"]);
			o ~= propsOf(ctx, "tset_ds_var_prop_t", "collection = $1 and dataset = $2 and param = $3 and use = $4",
			             aKey ~ [sDim, sUse], ["collection", "dataset", "param", "use"]);
			o ~= "</details>\n";
		}
		o ~= "</details>\n";
	}
	return o.data;
}

/* ************************************************************************ */
/* Index: the standardized metadata tables, shown as what they hold          */

struct TblGroup { string label; string[] tables; }

/* The bounded list of dasTelem metadata tables, in schema-file order.
 * Anything in the database that is not here and not bulk storage shows
 * up under Storage as "other". */
static immutable TblGroup[] INDEX_GROUPS = [
	TblGroup("Mission",     ["version_t", "mis_prop_t", "tt2k_seg_t", "ui_t", "merge_t", "merge_tbl_t"]),
	TblGroup("Hardware",    ["inst_t", "inst_prop_t", "inst_model_t", "inst_model_prop_t", "asm_t", "asm_prop_t", "asm_member_t"]),
	TblGroup("Packets",     ["pkt_base_t", "pkt_hdr_t", "pkt_type_t", "pkt_type_prop_t", "pkt_subcom_t"]),
	TblGroup("Datasets",    ["ds_t", "ds_prop_t", "ds_dim_t", "ds_dim_prop_t", "ds_var_t", "ds_var_prop_t", "ds_var_chan_t"]),
	TblGroup("Calibration", ["cal_frame_t", "cal_frame_prop_t", "cal_compsys_t", "cal_var_t", "cal_var_prop_t", "cal_dim_prop_t"]),
	TblGroup("Level 2",     ["tset_t", "tset_prop_t", "tset_inst_t", "tset_inst_prop_t", "tset_ds_t", "tset_ds_inst_t",
	                         "tset_ds_prop_t", "tset_ds_dim_t", "tset_ds_dim_prop_t", "tset_ds_var_t", "tset_ds_var_prop_t"]),
];

bool isKnownTable(string sTbl)
{
	foreach(g; INDEX_GROUPS) if(g.tables.canFind(sTbl)) return true;
	return false;
}

string knownTablesSqlArray()
{
	string[] a;
	foreach(g; INDEX_GROUPS) a ~= g.tables;
	return "{" ~ a.join(",") ~ "}";
}

/* Which known tables exist here, with exact row counts.  Metadata tables
 * are small, and the planner's estimate reads 0 for tables never analyzed,
 * which is exactly the kind of thing a visitor would misread. */
long[string] indexTablesPresent(ref Ctx ctx)
{
	long[string] m;
	Answer a = ctx.q(`select relname from pg_class
	                   where relnamespace = 'public'::regnamespace and relkind = 'r' and relname = any($1::text[])`,
	                 [knownTablesSqlArray()]);
	if(a.length == 0) return m;
	string[] aSel;
	foreach(i; 0 .. a.length) aSel ~= format!`select '%s' as t, count(*) as n from "%s"`(val(a[i], "relname"), val(a[i], "relname"));
	Answer c = ctx.q(aSel.join(" union all "));
	foreach(i; 0 .. c.length) m[val(c[i], "t")] = val(c[i], "n").to!long;
	return m;
}

string listIndex(ref Ctx ctx)
{
	auto mPresent = indexTablesPresent(ctx);
	auto o = appender!string();
	o ~= "<h1>Index</h1>\n";
	o ~= `<p class="mute">Every definition in the mission, by kind.  These are the standardized dasTelem metadata tables; the instrument pages show the same facts arranged by hardware.</p>`;
	foreach(g; INDEX_GROUPS){
		o ~= format!`<details class="grp" id="%s" open><summary><b>%s</b></summary>`(esc(g.label), esc(g.label));
		o ~= `<table class="grid"><thead><tr><th>Kind</th><th class="num">Entries</th><th>What it holds</th></tr></thead><tbody>`;
		foreach(t; g.tables){
			if(t !in mPresent) continue;
			auto p = ("table:" ~ t) in g_text;
			o ~= format!`<tr><td>%s</td><td class="num">%d</td><td class="mute">%s</td></tr>`(
				href(idxUrl(t), tableLabel(t)), mPresent[t], p && p.tip.length ? esc(p.tip) : "");
		}
		o ~= "</tbody></table></details>\n";
	}
	o ~= `<details class="grp" id="other"><summary><b>Other tables</b> <span class="mute">not metadata, not registered as data: calibration lookups, helper views, scratch copies</span></summary>`;
	o ~= tableOf(ctx.q(SQL_OTHER, [knownTablesSqlArray()]), linkStorage());
	o ~= "</details>\n";
	return o.data;
}

/* All rows of one metadata table, ordered by its primary key (or unique
 * constraint) so the listing is stable.  No columns/constraints noise:
 * these tables are standardized, the Index is about their content. */
string pageIndex(ref Ctx ctx, string sTbl)
{
	if(!isKnownTable(sTbl)) return null;
	Answer aC = ctx.q(`select obj_description(c.oid, 'pg_class') as descr, greatest(c.reltuples, 0)::bigint as est_rows
	                     from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and c.relname = $1`, [sTbl]);
	if(aC.length == 0) return null;
	enum MAXROWS = 2000;

	Answer aK = ctx.q(`select string_agg(quote_ident(a.attname), ', ' order by k.ord) as cols
	                     from pg_constraint c
	                     cross join lateral unnest(c.conkey) with ordinality as k(attnum, ord)
	                     join pg_attribute a on a.attrelid = c.conrelid and a.attnum = k.attnum
	                    where c.conrelid = $1::regclass and c.contype in ('p', 'u')
	                    group by c.contype order by c.contype limit 1`, [sTbl]);
	string sOrder = aK.length && !aK[0]["cols"].isNull ? " order by " ~ val(aK[0], "cols") : "";

	auto o = appender!string();
	auto p = ("table:" ~ sTbl) in g_text;
	o ~= format!"<h1>%s</h1>\n"(esc(p && p.title.length ? p.title : tableLabel(sTbl)));
	if(p && p.tip.length) o ~= format!"<p>%s</p>\n"(esc(p.tip));
	else if(!aC[0]["descr"].isNull) o ~= format!"<pre class=\"descr\">%s</pre>\n"(esc(val(aC[0], "descr")));

	string sFrom = format!`"%s"`(sTbl);
	if(sTbl == "ds_var_chan_t" || sTbl == "cal_var_t")
		sFrom = format!`(select t.*, v.cnames from "%s" t left join ds_var_t v using (instrument, dataset, param, use)) as "%s"`(sTbl, sTbl);
	Answer aR = ctx.q(format!`select * from %s%s limit %d`(sFrom, sOrder, MAXROWS + 1));
	string sNote = aR.length > MAXROWS ? format!` <small>first %d shown</small>`(MAXROWS) : format!` <small>%d</small>`(aR.length);
	o ~= format!"<h2>Entries%s</h2>\n"(sNote);
	o ~= tableOf(aR, linkAny());
	o ~= format!`<p class="mute">Stored as <code>%s</code>.</p>`(esc(sTbl));
	return o.data;
}

/* ************************************************************************ */
/* Storage: bulk packet tables, level 2 data tables, and anything else       */

/* Level 2 data tables as registered in tset_ds_inst_t, with their sizes */
enum SQL_L2 = `
select t.collection, i.dataset, i.instance, i.l2id as das_id, t.dbschema as schema, i.datable as tbl,
       greatest(c.reltuples, 0)::bigint as est_rows,
       pg_size_pretty(pg_total_relation_size(c.oid)) as size, c.relkind as kind
  from tset_ds_inst_t i
  join tset_t t using (collection)
  left join pg_namespace n on n.nspname = t.dbschema
  left join pg_class c on c.relnamespace = n.oid and c.relname = i.datable`;

/* Tables that are neither metadata nor registered: helper tables such as
 * calibration lookups, scratch copies, views in the level 2 schemas. */
enum SQL_OTHER = `
select n.nspname as schema, c.relname as tbl, c.relkind as kind,
       greatest(c.reltuples, 0)::bigint as est_rows,
       pg_size_pretty(pg_total_relation_size(c.oid)) as size,
       split_part(obj_description(c.oid, 'pg_class'), E'\n', 1) as description
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
 where c.relkind in ('r', 'v', 'm')
   and ((n.nspname = 'public' and c.relname not like 'l0%' and c.relname <> all($1::text[]))
        or (n.nspname in (select dbschema from tset_t)
            and (n.nspname, c.relname) not in (select t.dbschema, i.datable from tset_ds_inst_t i join tset_t t using (collection))))
 order by n.nspname, c.relname`;

string storageUrl(string sSchema, string sTbl)
{
	return "/storage/" ~ (sSchema == "public" ? sTbl : sSchema ~ "." ~ sTbl);
}

CellFmt linkStorage()
{
	return (immutable Row r, string sCol, string sHtml){
		if(sCol == "tbl"){
			string sSchema = r.has("schema") ? val(r, "schema", "public") : "public";
			return href(storageUrl(sSchema, val(r, "tbl")), val(r, "tbl"));
		}
		if(sCol == "instrument") return href(instUrl(val(r, "instrument")), val(r, "instrument"));
		if(sCol == "model") return href(modelUrl(val(r, "instrument"), val(r, "model")), val(r, "model"));
		if(sCol == "l0id")  return href(pktUrl(val(r, "instrument"), val(r, "l0id")), "0x" ~ hexId(val(r, "l0id")));
		return sHtml;
	};
}

/* Generic view of one storage table: what it is, its columns, a sample */
string pageStorage(ref Ctx ctx, string sName)
{
	if(sName.matchFirst(ctRegex!`^([a-z_][a-z0-9_]*\.)?[a-z_][a-z0-9_]*$`).empty) return null;
	string sSchema = "public", sTbl = sName;
	ptrdiff_t iDot = sName.indexOf('.');
	if(iDot > 0){ sSchema = sName[0 .. iDot]; sTbl = sName[iDot + 1 .. $]; }
	if(sSchema == "public" && isKnownTable(sTbl)) return null;   // that's an Index page

	Answer aC = ctx.q(`select c.oid, c.relkind, obj_description(c.oid, 'pg_class') as descr,
	                          greatest(c.reltuples, 0)::bigint as est_rows, pg_size_pretty(pg_total_relation_size(c.oid)) as size
	                     from pg_class c join pg_namespace n on n.oid = c.relnamespace
	                    where n.nspname = $1 and c.relname = $2 and c.relkind in ('r', 'v', 'm')`, [sSchema, sTbl]);
	if(aC.length == 0) return null;
	string sQual = format!`"%s"."%s"`(sSchema, sTbl);
	bool bBulk = sSchema == "public" && sTbl.startsWith("l0");
	bool bView = val(aC[0], "relkind") == "v";

	auto o = appender!string();
	o ~= format!"<h1><code>%s</code></h1>\n"(esc(sName));

	if(bBulk){
		Answer aB = ctx.q(SQL_BULK ~ "select * from bulk where tbl = $1", [sTbl]);
		if(aB.length){
			o ~= format!"<p>Level 0 packets %s from %s model %s.</p>"(
				href(pktUrl(val(aB[0], "instrument"), val(aB[0], "l0id")), "0x" ~ hexId(val(aB[0], "l0id"))),
				href(instUrl(val(aB[0], "instrument")), val(aB[0], "instrument")),
				href(modelUrl(val(aB[0], "instrument"), val(aB[0], "model")), val(aB[0], "model")));
		}
	}
	if(!aC[0]["descr"].isNull) o ~= format!"<pre class=\"descr\">%s</pre>\n"(esc(val(aC[0], "descr")));
	o ~= format!`<p class="mute">%s%s estimated rows &middot; %s on disk</p>`(
		bView ? "view &middot; " : "", val(aC[0], "est_rows"), val(aC[0], "size"));

	if(bBulk){
		Answer aT = ctx.q(format!`select from_tt2k((select min(tt2k) from %s))::timestamp(0) as first,
		                                 from_tt2k((select max(tt2k) from %s))::timestamp(0) as last`(sQual, sQual));
		o ~= "<h2>Time coverage <small>UTC</small></h2>\n";
		o ~= tableOf(aT);
	}

	o ~= "<h2>Columns</h2>\n";
	o ~= tableOf(ctx.q(`
		select a.attname as "column", format_type(a.atttypid, a.atttypmod) as type,
		       case when a.attnotnull then 'not null' else '' end as nullable,
		       pg_get_expr(d.adbin, d.adrelid) as "default",
		       col_description(a.attrelid, a.attnum) as description
		  from pg_attribute a left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
		 where a.attrelid = $1::regclass and a.attnum > 0 and not a.attisdropped order by a.attnum`, [sQual]));

	Answer aK = ctx.q(`select conname as name, contype as type, pg_get_constraintdef(oid) as definition
	                    from pg_constraint where conrelid = $1::regclass order by contype, conname`, [sQual]);
	if(aK.length){ o ~= "<h2>Constraints</h2>\n"; o ~= tableOf(aK); }

	if(bBulk){
		o ~= `<p class="mute">Bulk packet table: rows are not listed here.</p>`;
	}
	else{
		o ~= "<h2>Rows <small>first 50</small></h2>\n";
		o ~= tableOf(ctx.q(format!`select * from %s limit 50`(sQual)));
	}
	return o.data;
}

string pageLogin(ref Ctx ctx, string sNext, string sErr)
{
	auto o = appender!string();
	o ~= "<h1>Log in</h1>\n";
	o ~= `<p>Use your PostgreSQL account for this database.  What you may change is decided by the database, not by this page.</p>`;
	if(sErr.length) o ~= format!`<p class="warn err">%s</p>`(esc(sErr));
	o ~= format!`<form method="post" action="%s" class="login">`(u("/login"));
	o ~= format!`<input type="hidden" name="next" value="%s">`(esc(sNext));
	o ~= `<label>User <input name="user" autofocus required></label>`;
	o ~= `<label>Password <input name="password" type="password" required></label>`;
	o ~= `<button class="btn primary">Log in</button></form>`;
	return o.data;
}

/* ************************************************************************ */
/* Routing                                                                  */

bool safeNext(string s){ return s.length > 0 && s[0] == '/' && !s.startsWith("//"); }

void serveStatic(Cgi cgi, string sName)
{
	static immutable string CSS  = import("dastlm_admin.css");
	static immutable string JS   = import("bytemap.js");
	static immutable string SITE = import("site.js");
	static immutable string LOGO = import("logo.png");
	void send(string sType, string sData, int nSecs){
		cgi.setResponseContentType(sType); cgi.setResponseExpiresRelative(nSecs); cgi.write(sData, true);
	}
	switch(sName){
	case "dastlm_admin.css": send("text/css; charset=utf-8", CSS, 600); break;
	case "bytemap.js":       send("text/javascript; charset=utf-8", JS, 600); break;
	case "site.js":          send("text/javascript; charset=utf-8", SITE, 600); break;
	case "logo.png":         send("image/png", LOGO, 86400); break;
	default: cgi.setResponseStatus(404); cgi.write("not found", true);
	}
}

void route(Cgi cgi)
{
	/* Proxies vary: some strip the mount point before forwarding, some pass
	 * it through, and a ProxyPass whose slashes disagree with its target
	 * doubles one.  Take the path apart in a way that survives all three
	 * instead of 404ing on punctuation. */
	string sReq = cgi.pathInfo;
	if(g_conf.urlPrefix.length && sReq.startsWith(g_conf.urlPrefix)
	   && (sReq.length == g_conf.urlPrefix.length || sReq[g_conf.urlPrefix.length] == '/'))
		sReq = sReq[g_conf.urlPrefix.length .. $];
	string[] aPath = sReq.split("/").filter!(seg => seg.length > 0).array;

	if(aPath.length == 2 && aPath[0] == "static"){ serveStatic(cgi, aPath[1]); return; }

	Ctx ctx;
	ctx.cgi = cgi;
	Page pg;

	// Logout needs no DB connection at all
	if(aPath.length == 1 && aPath[0] == "logout" && cgi.requestMethod == Cgi.RequestMethod.POST){
		if(auto p = COOKIE in cgi.cookies) dropSession(*p);
		cgi.clearCookie(COOKIE, "/");
		cgi.redirectTo("/");
		return;
	}

	// Login: try the visitor's credentials against the database itself.  On a
	// no-login instance the post falls through to the 404 in the switch below,
	// so a hand-built form gets no further than the hidden button does.
	if(aPath.length == 1 && aPath[0] == "login" && ! g_conf.noLogin
	   && cgi.requestMethod == Cgi.RequestMethod.POST){
		string sUser = cgi.post.get("user", "").strip();
		string sPass = cgi.post.get("password", "");
		string sNext = cgi.post.get("next", "/");
		if(!safeNext(sNext)) sNext = "/";
		Connection conn;
		string sErr;
		try{
			conn = new Connection(loginConn(g_conf.dbConn, sUser, sPass));
		}
		catch(Exception ex){
			sErr = ex.msg.strip();
			warnf("Login failed for '%s' from %s: %s", sUser, cgi.remoteAddress, sErr);
		}
		if(conn is null){
			ctx.user = "(none)";
			cgi.setResponseStatus(401);
			/* sErr is in the log already; showing it here would name the
			 * database server and port to anyone with a guess at a user. */
			pg.title = "Log in"; pg.detail = pageLogin(ctx, sNext, "Login failed.  Check the user name and password.");
			cgi.write(layout(ctx, pg), true);
			return;
		}
		auto s = new Session(newSid(), sUser, conn);
		g_sessMtx.lock();
		g_sessions[s.sid] = s;
		g_sessMtx.unlock();
		infof("Login by '%s' from %s", sUser, cgi.remoteAddress);
		cgi.setCookie(COOKIE, s.sid, 0, "/", null, true, false, Cgi.SameSitePolicy.Strict);
		cgi.redirectTo(sNext);
		return;
	}

	// Everything else reads the database: session connection if logged in,
	// otherwise a fresh anonymous one that lives for this request only.
	ctx.sess = g_conf.noLogin ? null : findSession(cgi);
	if(ctx.sess !is null){
		ctx.sess.mtx.lock();
		ctx.conn = ctx.sess.conn;
	}
	else{
		ctx.conn = new Connection(g_conf.dbConn);
	}
	scope(exit){
		if(ctx.sess !is null) ctx.sess.mtx.unlock();
		else destroy(ctx.conn);
	}

	Answer aWho = ctx.q("select current_user as u, pg_has_role(current_user, 'tlm_write', 'member') as w");
	ctx.user = val(aWho[0], "u");
	ctx.canWrite = val(aWho[0], "w") == "t";
	if(ctx.sess !is null) ctx.sess.canWrite = ctx.canWrite;

	bool bFound = true;
	string sAxis = aPath.length ? aPath[0] : "home";
	pg.axis = sAxis;

	/* Sibling lists: cheap queries, run only on detail pages */
	string[][] instSibs(){
		string[][] a; Answer q = ctx.q("select instrument from inst_t order by instrument");
		foreach(i; 0 .. q.length) a ~= [val(q[i], "instrument"), instUrl(val(q[i], "instrument"))];
		return a;
	}
	string[][] modelSibs(string sInst){
		string[][] a; Answer q = ctx.q("select model from inst_model_t where instrument = $1 order by mid", [sInst]);
		foreach(i; 0 .. q.length) a ~= [val(q[i], "model"), modelUrl(sInst, val(q[i], "model"))];
		return a;
	}
	string[][] pktSibs(string sInst){
		string[][] a; Answer q = ctx.q("select l0id, to_hex(l0id::int) as hex from pkt_type_t where instrument = $1 order by l0id", [sInst]);
		foreach(i; 0 .. q.length) a ~= ["0x" ~ val(q[i], "hex"), pktUrl(sInst, val(q[i], "l0id"))];
		return a;
	}
	string[][] dsSibs(string sInst, string delegate(string, string) url, string sTable = "ds_t", string sOrder = "seq"){
		string[][] a; Answer q = ctx.q("select distinct dataset, " ~ sOrder ~ " from " ~ sTable ~ " where instrument = $1 order by " ~ sOrder, [sInst]);
		foreach(i; 0 .. q.length) a ~= [val(q[i], "dataset"), url(sInst, val(q[i], "dataset"))];
		return a;
	}
	string[][] nameSibs(string sSql, string delegate(string) url){
		string[][] a; Answer q = ctx.q(sSql);
		foreach(i; 0 .. q.length) a ~= [q[i][0].as!string, url(q[i][0].as!string)];
		return a;
	}

	switch(sAxis){
	case "home":
		pg.title = "Mission"; pg.detail = pageHome(ctx);
		break;

	case "login":
		if(g_conf.noLogin){ bFound = false; break; }
		pg.axis = ""; pg.title = "Log in";
		string sNext = cgi.get.get("next", "/");
		pg.detail = pageLogin(ctx, safeNext(sNext) ? sNext : "/", null);
		break;

	case "hw":
		if(aPath.length > 1 && aPath[1] == "asm"){
			string sAsm = aPath.length > 2 ? aPath[2] : "";
			pg.crumbs = [["Assemblies", "/hw/asm"]];
			if(aPath.length == 2){ pg.title = "Assemblies"; pg.detail = listAsms(ctx); }
			else if(aPath.length == 3){
				pg.title = sAsm; pg.crumbs ~= [sAsm, ""];
				pg.sibs = siblings(nameSibs("select assembly from asm_t order by assembly", (x) => asmUrl(x)), sAsm);
				pg.detail = pageAsm(ctx, sAsm); bFound = pg.detail !is null;
			}
			else bFound = false;
			break;
		}
		string sInst = aPath.length > 1 ? aPath[1] : "";
		string sModel = aPath.length == 4 && aPath[2] == "model" ? aPath[3] : "";
		if(aPath.length == 1){ pg.title = "Hardware"; pg.detail = listInsts(ctx); }
		else if(aPath.length == 2){
			pg.title = sInst; pg.crumbs = [[sInst, ""]]; pg.sibs = siblings(instSibs(), sInst);
			pg.detail = pageInst(ctx, sInst); bFound = pg.detail !is null;
		}
		else if(sModel.length){
			pg.title = sInst ~ " " ~ sModel; pg.crumbs = [[sInst, instUrl(sInst)], [sModel, ""]];
			pg.sibs = siblings(modelSibs(sInst), sModel);
			pg.detail = pageModel(ctx, sInst, sModel); bFound = pg.detail !is null;
		}
		else bFound = false;
		break;

	case "lv0":
		string sHex = aPath.length > 1 ? aPath[1] : "";
		if(aPath.length == 1){ pg.title = "Level 0"; pg.detail = listPkts(ctx, "", ""); }
		else if(aPath.length == 2){
			bFound = pagePkt(ctx, pg, "", sHex);
			if(bFound){
				string sInst = pg.title.split(" ")[0];
				pg.crumbs = [[sInst, groupAnchor("/lv0", sInst)], ["0x" ~ sHex, ""]];
				pg.sibs = siblings(pktSibs(sInst), "0x" ~ sHex);
			}
		}
		else bFound = false;
		break;

	case "lv1":
		string sInst = aPath.length > 1 ? aPath[1] : "";
		string sDs   = aPath.length > 2 ? aPath[2] : "";
		if(aPath.length == 1){ pg.title = "Level 1"; pg.detail = listDsets(ctx, "", ""); }
		else if(aPath.length == 2){ cgi.redirectTo(groupAnchor("/lv1", sInst)); return; }
		else if(aPath.length == 3){
			pg.title = sInst ~ " " ~ sDs; pg.crumbs = [[sInst, groupAnchor("/lv1", sInst)], [sDs, ""]];
			pg.sibs = siblings(dsSibs(sInst, (i, d) => dsUrl(i, d)), sDs);
			pg.detail = pageDs(ctx, sInst, sDs); bFound = pg.detail !is null;
		}
		else bFound = false;
		break;

	case "ql":
		string sA = aPath.length > 1 ? aPath[1] : "";
		string sB = aPath.length > 2 ? aPath[2] : "";
		if(aPath.length == 1){ pg.title = "Quicklook"; pg.detail = listCal(ctx); }
		else if(aPath.length == 3 && sA == "frame"){
			pg.title = "Frame " ~ sB; pg.crumbs = [["Frames", "/ql#frames"], [sB, ""]];
			pg.sibs = siblings(nameSibs("select frame from cal_frame_t order by frame", (f) => frameUrl(f)), sB);
			pg.detail = pageCalFrame(ctx, sB); bFound = pg.detail !is null;
		}
		else if(aPath.length == 3 && sA == "compsys"){
			pg.title = sB; pg.crumbs = [["Component systems", "/ql#compsys"], [sB, ""]];
			pg.sibs = siblings(nameSibs("select compsys from cal_compsys_t order by compsys", (c) => compsysUrl(c)), sB);
			pg.detail = pageCalCompsys(ctx, sB); bFound = pg.detail !is null;
		}
		else if(aPath.length == 3){
			pg.title = sA ~ " " ~ sB ~ " quicklook"; pg.crumbs = [[sA, groupAnchor("/ql", sA)], [sB, ""]];
			pg.sibs = siblings(dsSibs(sA, (i, d) => calUrl(i, d), "cal_var_t", "dataset"), sB);
			pg.detail = pageCalDs(ctx, sA, sB); bFound = pg.detail !is null;
		}
		else bFound = false;
		break;

	case "lv2":
		string sColl = aPath.length > 1 ? aPath[1] : "";
		string sDs   = aPath.length > 2 ? aPath[2] : "";
		if(aPath.length == 1){ pg.title = "Level 2"; pg.detail = listL2(ctx); }
		else if(aPath.length == 2){
			pg.title = sColl; pg.crumbs = [[sColl, ""]];
			pg.sibs = siblings(nameSibs("select collection from tset_t order by collection", (c) => l2Url(c)), sColl);
			pg.detail = pageL2Coll(ctx, sColl); bFound = pg.detail !is null;
		}
		else if(aPath.length == 3){
			pg.title = sColl ~ " " ~ sDs; pg.crumbs = [[sColl, l2Url(sColl)], [sDs, ""]];
			string[][] a; Answer q = ctx.q("select dataset from tset_ds_t where collection = $1 order by dataset", [sColl]);
			foreach(i; 0 .. q.length) a ~= [val(q[i], "dataset"), l2Url(sColl, val(q[i], "dataset"))];
			pg.sibs = siblings(a, sDs);
			pg.detail = pageL2Ds(ctx, sColl, sDs); bFound = pg.detail !is null;
		}
		else bFound = false;
		break;

	// Older URL forms keep working: they were pasted into emails and notes
	case "inst":
		string sTo = "/hw";
		if(aPath.length >= 2) sTo ~= "/" ~ aPath[1];
		if(aPath.length == 4 && aPath[2] == "model") sTo ~= "/model/" ~ aPath[3];
		else if(aPath.length == 4 && aPath[2] == "pkt") sTo = "/lv0/" ~ aPath[3];
		else if(aPath.length == 4 && aPath[2] == "ds") sTo = "/lv1/" ~ aPath[1] ~ "/" ~ aPath[3];
		cgi.redirectTo(sTo); return;
	case "asm":   cgi.redirectTo("/hw/asm" ~ (aPath.length > 1 ? "/" ~ aPath[1] : "")); return;
	case "pkt":   cgi.redirectTo("/lv0" ~ (aPath.length > 1 ? "/" ~ aPath[1] : "")); return;
	case "ds":    cgi.redirectTo("/lv1" ~ (aPath.length > 1 ? "/" ~ aPath[1..$].join("/") : "")); return;
	case "cal":   cgi.redirectTo("/ql" ~ (aPath.length > 1 ? "/" ~ aPath[1..$].join("/") : "")); return;
	case "l2":    cgi.redirectTo("/lv2" ~ (aPath.length > 1 ? "/" ~ aPath[1..$].join("/") : "")); return;
	case "index": cgi.redirectTo("/idx" ~ (aPath.length > 1 ? "/" ~ aPath[1] : "")); return;

	case "idx":
		string sTbl = aPath.length > 1 ? aPath[1] : "";
		if(aPath.length == 1){ pg.title = "Index"; pg.detail = listIndex(ctx); }
		else if(aPath.length == 2){
			pg.title = tableLabel(sTbl);
			foreach(g; INDEX_GROUPS) if(g.tables.canFind(sTbl)){
				pg.crumbs = [[g.label, groupAnchor("/idx", g.label)], [tableLabel(sTbl), ""]];
				string[][] a; foreach(t; g.tables) a ~= [tableLabel(t), idxUrl(t)];
				pg.sibs = siblings(a, tableLabel(sTbl));
			}
			pg.detail = pageIndex(ctx, sTbl); bFound = pg.detail !is null;
		}
		else bFound = false;
		break;

	case "storage":
		string sName = aPath.length > 1 ? aPath[1] : "";
		if(aPath.length == 1){ cgi.redirectTo("/idx"); return; }
		pg.axis = "idx";
		pg.crumbs = [["Other tables", "/idx#other"], [sName, ""]];
		if(aPath.length == 2){ pg.title = sName; pg.detail = pageStorage(ctx, sName); bFound = pg.detail !is null; }
		else bFound = false;
		break;

	case "table":
		cgi.redirectTo(aPath.length > 1 && isKnownTable(aPath[1]) ? "/idx/" ~ aPath[1] : "/storage" ~ (aPath.length > 1 ? "/" ~ aPath[1] : ""));
		return;

	default:
		bFound = false;
	}

	if(!bFound){
		cgi.setResponseStatus(404);
		pg.title = "Not found"; pg.list = null;
		pg.detail = format!`<h1>Not found</h1><p class="mute">No page at <code>%s</code>.</p>`(esc(cgi.pathInfo));
	}
	cgi.setResponseContentType("text/html; charset=utf-8");
	cgi.write(layout(ctx, pg), true);
}

/* Entry point for every request.  Page code throws freely; the visitor sees
 * the message instead of a dropped connection, and the log gets it too. */
void handle(Cgi cgi)
{
	try{
		route(cgi);
	}
	catch(Exception ex){
		string sWhen = Clock.currTime(UTC()).toISOExtString()[0..19];
		errorf("%s %s at %sZ: %s", cgi.requestMethod, cgi.pathInfo, sWhen, ex.msg.strip());
		Ctx ctx; ctx.cgi = cgi; ctx.user = "(none)";
		Page pg; pg.title = "Error";
		/* The message itself stays in the log: database errors name tables and
		 * columns, and a connection error names the server and its address.
		 * The timestamp is the visitor's handle on it when reporting. */
		pg.detail = `<h1>Error</h1><p class="warn err">The request could not be completed.</p>`
		            ~ format!`<p class="mute">Reported at %s UTC.</p>`(esc(sWhen));
		cgi.setResponseStatus(500);
		cgi.setResponseContentType("text/html; charset=utf-8");
		cgi.write(layout(ctx, pg), true);
	}
}

/* ************************************************************************ */

int main(string[] aArgs)
{
	string sLevel = "info";
	string sConf;
	string sHost;
	int    nPort = 0;
	bool   bNoLogin = false;

	if(! getCmdOpts(aArgs,
		"dastlm_admin",
		"Web view of a dasTelem mission database.",
		"dastlm_admin [-c CONF] [-H HOST] [-p PORT] [-n] [-l LEVEL]",

		"Serves instrument-first pages over the telemetry definition tables of
		one mission database, plus storage statistics for the bulk packet
		tables.  Point a browser at http://127.0.0.1:8080/ once it starts.\v
		\v
		Anonymous visitors read as the role in the configuration file.  Logging
		in passes the visitor's PostgreSQL user name and password through to
		the database, so what a person may see or change is decided by their
		database grants, not by this program.\v
		\v
		With -n every visitor stays anonymous: the Log in control is hidden and
		the /login URL answers 404.  Useful for a demonstration or a public
		instance, where the conf role's grants then fix what the whole site can
		do.  The role still decides; -n only removes the way to change roles.\v
		\v
		CONFIGURATION\v
		A flat TOML file with these keys:\v
		\v
		  db = \"postgresql://tlm_reader@localhost/mission\"\v
		  listen_host = \"127.0.0.1\"\v
		  port = 8080\v
		  session_minutes = 30\v
		  title = \"Mission Name\"\v
		  lang = \"en\"\v
		  no_login = false\v
		  url_prefix = \"\"\v
		\v
		If -c is not given the file dastlm_admin.conf is searched for in
		../etc/ relative to the binary's directory, then next to the binary.
		With no file at all, the DASTELEM environment variable supplies the
		database and the other keys take their defaults.  An absent title is
		taken from mis_prop_t (title, label, Mission_group or Project), else
		the database name.",

		"BEHIND A PROXY\v
		Set url_prefix to the path the outside world sees when this daemon is
		mounted under part of another site, e.g. url_prefix = \"/dastlm\" for
		https://example.edu/dastlm.  Every link, redirect and style sheet
		reference is written with that prefix, and requests arriving with or
		without it are both understood, so either ProxyPass form works.\v
		\v
		SECURITY\v
		The daemon speaks plain HTTP.  Listening on anything but loopback
		sends login passwords in the clear unless a TLS proxy (Apache, nginx)
		sits in front of it.\v
		\v
		MAINTAINER\v
		Chris Piker <chris-piker@uiowa.edu>",

		"conf|c",  "Configuration file, see CONFIGURATION above.", &sConf,
		"host|H",  "Override listen_host from the configuration.", &sHost,
		"port|p",  "Override port from the configuration.", &nPort,
		"no-login|n", "Anonymous only: hide the Log in control and answer 404 at
		/login.  Same as no_login = true in the configuration file.", &bNoLogin,
		"level|l", "Console logging level: debug, info, warning, error.  Defaults to info.", &sLevel
	)) return 13;

	loglevel(sLevel);

	string sPath = findConf(sConf);
	if(sPath is null){
		if("DASTELEM" in environment) g_conf.dbConn = environment["DASTELEM"];
		warnf("No configuration file found, using %s", safeConn(g_conf.dbConn));
	}
	else{
		try{ parseConf(g_conf, sPath); }
		catch(Exception ex){ errorf("%s", ex.msg); return 3; }
		infof("Configuration from %s", sPath);
	}
	if(sHost.length) g_conf.listenHost = sHost;
	if(nPort > 0) g_conf.port = cast(ushort) nPort;
	if(bNoLogin) g_conf.noLogin = true;   // flag can only tighten, never loosen

	// Fail fast on a bad anonymous connection rather than on the first hit,
	// and pick up the mission's own name while we're there.
	try{
		auto conn = new Connection(g_conf.dbConn);
		scope(exit) destroy(conn);
		auto a = conn.exec("select current_database(), current_user");
		infof("Connected to %s as %s", a[0][0].as!string, a[0][1].as!string);
		if(g_conf.title.length == 0){
			auto m = conn.exec(`select pval from mis_prop_t where pname in ('title','label','Mission_group','Project')
			                    order by array_position(array['title','label','Mission_group','Project'], pname::text) limit 1`);
			g_conf.title = m.length ? m[0][0].as!string : a[0][0].as!string;
		}
		loadIfaceText(conn, g_conf.lang);
		try{
			auto v = conn.exec("select version from version_t where item = 'dasTelem' and applies is null");
			if(v.length) g_schemaVer = v[0][0].as!string;
		}
		catch(Exception ex){ debugf("No version_t: %s", ex.msg); }
	}
	catch(Exception ex){
		errorf("Can't connect to %s: %s", safeConn(g_conf.dbConn), ex.msg.strip());
		return 4;
	}

	if(!["127.0.0.1", "localhost", "::1"].canFind(g_conf.listenHost) && !g_conf.listenHost.startsWith("unix:")){
		warnf("Listening on %s: logins cross the network in the CLEAR unless a TLS proxy fronts this daemon",
		      g_conf.listenHost);
	}

	g_sessMtx = new Mutex();

	if(g_conf.noLogin) infof("Logins disabled, every visitor reads as the conf role");
	if(g_conf.urlPrefix.length) infof("Mounted at %s, links written with that prefix", g_conf.urlPrefix);

	infof("dastlm_admin %s serving http://%s:%d/", VERSION, g_conf.listenHost, g_conf.port);
	RequestServer server = RequestServer(g_conf.listenHost, g_conf.port);
	server.useFork = false;
	server.serve!handle();
	return 0;
}
