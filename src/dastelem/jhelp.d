
/++ Minor helpers for JSONValue +/
module dastelem.jhelp;

import std.conv:  to;
import std.range: ElementType;
import std.json:  JSONValue, parseJSON;

alias JsonValue = JSONValue;  // Just a style thing, don't like screaming vars
alias parseJson = parseJSON; 

/++ Get arrays of ulong and other unsigned integer types +/
T jval(T)(JsonValue jv)
	if(is(ElementType!T == ulong) || 
	   is(ElementType!T == uint)  || 
	   is(ElementType!T == ushort)||
	   is(ElementType!T == ubyte)
	){

	return jv.array.map!(je => to!T(je.uinteger)).array;
}

/++ Return a single unsigned type +/
T jval(T)(JsonValue jv)
	if(is(T == ulong) || is(T == uint) || is(T == ushort) || is(T == ubyte)
	){
	return to!T(jv.uinteger);
}

/++ Get arrays of longs and other signed integer types +/
T jval(T)(JsonValue jv)  
	if(is(ElementType!T : long)) 
{
	return jv.array.map!(je => to!T(je.integer)).array;
}

/++ Return a single signed type +/
T jval(T)(JsonValue jv)  
	if(is(T : long)) 
{
	return to!T(jv.integer);
}

/++ Get arrays of double and other floating point types +/
T jval(T)(JsonValue jv)
	if(is(ElementType!T : double)) 
{
	return jv.array.map!(je => je.floating).array;
}

/++ Return a single floating type +/
T jval(T)(JsonValue jv)
	if(is(T : double)) 
{
	return to!T(jv.floating);
}

/++ Get arrays of strings +/
T jval(T)(JsonValue jv)
	if(is(ElementType!T == string)) 
{
	return jv.array.map!(je => je.str).array;
}

/++ Get a single string +/
T jval(T)(JsonValue jv)
	if(is(T == string)) 
{
	return jv.str;
}

