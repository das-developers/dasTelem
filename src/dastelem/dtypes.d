/++ Converting various runtime data types to basic D types +/

module dastelem.dtypes;

import std.array:     array;
import std.algorithm: map;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.range:     ElementType;
import std.system:    Endian;
import std.json:      JSONValue, parseJSON;

alias JsonValue = JSONValue;  // Just a style thing, don't like screaming vars
alias parseJson = parseJSON;

alias ET = ElementType;

/* ************************************************************************* */
/* Runtime Json Values */

/++ Get arrays of ulong and other unsigned integer types +/
T jval(T)(JsonValue jv)
	if(is(ET!T == ulong) || is(ET!T == uint) || is(ET!T == ushort) || is(ET!T == ubyte))
{
	return jv.array.map!(je => to!T(je.uinteger)).array;
}

/++ Return a single unsigned type +/
T jval(T)(JsonValue jv)
	if(is(T == ulong) || is(T == uint) || is(T == ushort) || is(T == ubyte))
{
	return to!T(jv.uinteger);
}

/++ Get arrays of longs and other signed integer types +/
T jval(T)(JsonValue jv)  
	if(is(ET!T == long) || is(ET!T == uint) || is(ET!T == ushort) || is(ET!T == ubyte)) 
{
	return jv.array.map!(je => to!T(je.integer)).array;
}

/++ Return a single signed type +/
T jval(T)(JsonValue jv)  
	if(is(T == long) || is(T == int) || is(T == short) || is(T == byte)) 
{
	return to!T(jv.integer);
}

/++ Get arrays of double and other floating point types +/
T jval(T)(JsonValue jv)
	if(is(ET!T == double) || is(ET!T == float)) 
{
	return jv.array.map!(je => je.floating).array;
}

/++ Return a single floating type +/
T jval(T)(JsonValue jv)
	if(is(T == double) || is(T == float)) 
{
	return to!T(jv.floating);
}

/++ Get arrays of strings +/
T jval(T)(JsonValue jv)
	if(is(ET!T == string)) 
{
	return jv.array.map!(je => je.str).array;
}

/++ Get a single string +/
T jval(T)(JsonValue jv)
	if(is(T == string)) 
{
	return jv.str;
}

