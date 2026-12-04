// Copyright (C) 2023-2025 Chris Piker <chris-piker@uiowa.edu>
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

/++ Container for any type of das3 value, both scalars and vectors +/


/* Debugging Note ************************************************************* 

 NOTE: This code makes heavy use of SumType.

 SumType code is sometimes hard to debug because match handlers are checked
 using compile time reflection via:

     __traits(compiles)

 As of dmd frontend 2.109 there is in general no nice way to get the 
 compiler error when __traits(compiles) fails.  One way to work around the
 problem is build with -v:

    dub build --single --vverbose

 then copy-n-paste the compiler invocation that failed adding extra args:

    dmd [bunch of stuff] -verrors=spec  > temp.txt 2>&1

 then grep for this module, i.e.:

    grep 'dastelem/item.d' verrors.txt

 *************************************************************************** */
module dastelem.item;

import core.exception: RangeError;

import std.algorithm: map;
import std.array:     array;
import std.bitmanip:  bitWrite = write;
import std.conv:      to;
import std.exception: enforce;
import std.format:    format;
import std.json:      JSONType, JSONValue, parseJSON;
import std.range:     ElementType;
import std.sumtype:   SumType, MatchException, match, tryMatch;
import std.system:    Endian, endian;
import std.traits:    isArray;
import std.utf:       codeLength, toUTF8;

import dastelem.dtypes: EncodingType, toString;

alias JsonValue = JSONValue;  // Prefer less vocal type names 
alias parseJson = parseJSON;
alias JsonType  = JSONType;

enum VAR_ITEM_LEN = -1;

alias ItemVal = SumType!(
	void*, // No item defined

	// Integer value types
	byte[3],  ubyte[3], short[3], ushort[3], int[3], uint[3], long[3], ulong[3], 

	float[3], double[3],   // Floating types
	string[3], ubyte[][3]  // string-of-data types
);

private string g_sTooManyComp = "Minkowski space not supported, max number of vector components is 3";


/++ Represents one item (aka scalar or vector) that is read or emitted 
 +
 + The underlying storage is a union of most of the basic D types that map to
 + the das3 stream types as follows:
 + 
 +   Das3                D-Type
 +   ---------------     -------
 +   byte                byte
 +   ubyte               ubyte
 +   BEint:2, LEint:2    short
 +   BEint:4, LEint:4    int
 +   BEint:8, LEint:8    long
 +   BEuint:2, LEuint:2  short
 +   BEuint:4, LEuint:4  int
 +   BEuint:8, LEuint:8  long
 +   utf8                char[]   (null terminated strings)
 +   none                ubyte[]  (blobs)
 +
 + However, be careful with this when reading blobs or strings!  
 +   If the item is a vector and the data are blobs or strings it will
 +   allocate a buffer and all strings will be run together!  For blobs
 +   it's even worse, all N blob components are run together and lose
 +   thier identity!
 +/
struct Item {

	ItemVal values;
	size_t comps;   // 0 to 3 always

	this(T)(T thing){
		static if(is(T == Item)){
			values = thing.values;
			comps  = thing.comps;
		}
		else{
			Item temp;
			temp = thing; // Uses opAssign below.
			values = temp.values;
			comps  = temp.comps;
		}
	}

	/++ Redirect value assigment to internal storage 
	 +
	 + The other item can be a single value, which is automatically put in 
	 + component 0.  This is useful for containing <scalar> values.  Otherwise
	 + whole vector sets can be added.  In order to specifically set one item
	 + use index assignemnts, for example: 
	 +   item[i] = other 
	 + style assignements.  
	 +/
	Item opAssign(T)(T thing) if(!is(T : Item)){

		// Slice of json values
		static if( is(T == JsonValue[]) ){
			if(thing.length > 3)  throw new RangeError(g_sTooManyComp);
			comps = thing.length;

			// Assumes all elements are the same type
			JsonType et = thing[0].type;
			switch(et){
			case JsonType.string:
				string[3] aS; 
				aS[0..comps] = thing.map!(jv => jv.str).array;
				values = aS;
				break;

			case JsonType.integer:
				long[3] aI;
				aI[0..comps] = thing.map!(jv => jv.integer).array;
				values = aI;
				break;

			case JsonType.uinteger: 
				ulong[3] aU;
				aU[0..comps] = thing.map!(jv => jv.uinteger).array;
				values = aU; 
				break;

			case JsonType.float_:   
				double[3] aD;
				aD[0..comps] = thing.map!(jv => jv.floating).array;
				values = aD;
				break;

			case JsonType.true_: .. 
			case JsonType.false_:   
				ubyte[3] aB;
				aB[0..comps] = thing.map!(jv => jv.boolean ? ubyte(1) : ubyte(0)).array;
				values = aB;
				break;

			default: 
				 throw new MatchException(format!"Unconvertable JsonType '%s'"(et) );
			}
		}
		// A json value (which may be an array)
		else static if( is(T == JsonValue) ){
			// Is a json value, have to make run-time decisions
			switch(thing.type){
			case JsonType.array:
				comps = thing.array.length;
				if(comps == 0) break;    // Init nothing
				if(comps > 3)  throw new RangeError(g_sTooManyComp);

				// Assumes all elements are the same type
				JsonType et = thing.array[0].type;
				switch(et){
				case JsonType.string:   values = thing.jval!(string[]); break;
				case JsonType.integer:  values = thing.jval!(long[]); break;
				case JsonType.uinteger: values = thing.jval!(ulong[]); break;
				case JsonType.float_:   values = thing.jval!(double[]); break;
				case JsonType.true_: .. 
				case JsonType.false_:   values = thing.jval!(bool[]); break;
				default:
					enforce(false, format!"Unknown JsonType '%s'"(et) );
				}
				break;

			case JsonType.object:
				throw new MatchException("JSON Objects can't be converted to calibration Items");

			case JsonType.null_:
				// Successfully do nothing, leave in .init state.
				break;

			default:
				comps = 1;
				JsonType et = thing.type;
				switch(et){
				case JsonType.string:   values = thing.jval!(string); break;
				case JsonType.integer:  values = thing.jval!(long); break;
				case JsonType.uinteger: values = thing.jval!(ulong); break;
				case JsonType.float_:   values = thing.jval!(double); break;
				case JsonType.true_: .. 
				case JsonType.false_:   values = thing.jval!(bool); break;
				default:
					enforce(false, format!"Unknown JsonType '%s'"(et) );
				}
				break;
			}
		}
		// direct dtypes array 
		else static if(isArray!T){
			ElementType!T[3] a;
			if(thing.length > 3){
				throw new RangeError(g_sTooManyComp);
			}
			comps = thing.length;
 			a[0..comps] = thing;
			values = a;
		}
		
		// Finally just a single dtype
		else static if(is(T :void*)){
				values = null;
				comps = 0;
		}
		else{
			T[3] a; a[0] = thing;
			values = a;
			comps = 1;
		}
		return this;
	}
		
	@property bool isNull(){

		return values.match!(
			(void* _) => true,   // Matches if type is void*
			_ => false           // Matches anything else
		);	
	}

	@property bool isReal(){
		return values.match!(
			(float[3] _) => true,
			(double[3] _) => true,
			_ => false
		);
	}

	@property bool isInteger(){
		return values.match!(
			(byte[3]   _) => true,
			(ubyte[3]  _) => true,
			(short[3]  _) => true,
			(ushort[3] _) => true,
			(int[3]    _) => true,
			(uint[3]   _) => true,
			(long[3]   _) => true,
			(ulong[3]  _) => true,
			_ => false
		);
	}	

	@property string typeStringOf(){
		return values.match!(
			a => typeof(a).stringof   // Matches everything
		);	
	}

	@property string itemOf(){
		if(comps == 0) return "";
		if(comps == 1) return "scalar";
		return "vector";
	}

	/++ The number of components in the item.  
	 + All non-null items have at least one.  For now the max is three.
	 +/
	@property ushort components(){
		return to!ushort(comps);		
	}

	@property EncodingType encoding() {
		version(LittleEndian){
			return values.match!(
				(void* _)      => EncodingType.NONE, // nothing also has no known encoding
				(byte[3] _)    => EncodingType.BYTE,
				(ubyte[3] _)   => EncodingType.UBYTE,
				(string[3] _)  => EncodingType.UTF8,
				(ubyte[][3] _) => EncodingType.NONE, 

				(short[3] _)   => EncodingType.LE_INT,
				(int[3] _)     => EncodingType.LE_INT,
				(long[3] _)    => EncodingType.LE_INT,			
				(ushort[3] _)  => EncodingType.LE_UINT,
				(uint[3] _)    => EncodingType.LE_UINT,
				(ulong[3] _)   => EncodingType.LE_UINT,
				(float[3] _)   => EncodingType.LE_REAL,
				(double[3] _)  => EncodingType.LE_REAL
			);
		}
		version(BigEndian){
			return values.match!(
				(void* _)      => EncodingType.NONE, // nothing also has no known encoding
				(byte[3] _)    => EncodingType.BYTE,
				(ubyte[3] _)   => EncodingType.UBYTE,
				(string[3] _)  => EncodingType.UTF8,
				(ubyte[][3] _) => EncodingType.NONE, 

				(short[3] _)   => EncodingType.BE_INT,
				(int[3] _)     => EncodingType.BE_INT,
				(long[3] _)    => EncodingType.BE_INT,			
				(ushort[3] _)  => EncodingType.BE_UINT,
				(uint[3] _)    => EncodingType.BE_UINT,
				(ulong[3] _)   => EncodingType.BE_UINT,
				(float[3] _)   => EncodingType.BE_REAL,
				(double[3] _)  => EncodingType.BE_REAL
			);
		}
	}

	/++ Check to see if two items are equal.  To be equal they must have the same
	    encoding, sizeEa, length and values must compare equal 
	+/
	bool opEquals()(auto ref Item other) {
		if(comps != other.comps) return false;
		if(encoding != other.encoding) return false;
		if(sizeEach != other.sizeEach) return false;

		// Check component wise
		bool bEq = match!(
			(void* _1, void* _2) => true,

			(void* _1, _2) => false,

			(_1, void* _2) => false,

			(_1, _2){
				foreach(i; 0..comps) if(_1[i] != _2[i]) return false;
				return true;
			},

			(_1, _2) => false
			
		)(values, other.values);
		
		return true;
	}

	int opCmp(const Item other) const {
		if( (comps != other.comps) || (comps > 1) )
			throw new MatchException(
				"Ordered comparisions require Items with only a single component"
			);

		return tryMatch!(

			// Watch it!  If Item is const, then members must be const too! 
			(const void* _1, const void* _2) => 0,

			// Automatically works because true implicity converts to 1 and 
			//   false implicity converts to 0 !
			//
			// Automatically fails when comparison operators aren't defined between
			// the two basic types because the "compiles" template condition is not 
			// satisfied
			( _1, _2) {
				return ( (_1[0] > _2[0] ) - (_1[0] < _2[0]) );
			}, 

			// For string and byte types, do a standard alphabetic style comparison
			( _1, _2) {
				long len1 = to!long(_1[0].length);
				long len2 = to!long(_2[0].length);

				foreach(i; 0 .. ((len1 < len2) ? len1 : len2) ){
					int n = ( (_1[0][i] > _2[0][i] ) - (_1[0][i] < _2[0][i]) );
					if(n != 0) return n;
				}

				// At this point, whoever has more remaining data wins
				if(len1 > len2) return 1;
				else if(len2 > len1) return -1;
				return 0;
			}

			// Nothing else compiles, throw match exception

		)(values, other.values);
	}


	/++ Perform a binary operation on two items.  The return type
	 + will be same as the type on the LEFT!  The type on the RIGHT is converted
	 + to the type on the LEFT as needed, with overflow checks
	 +/
	Item opBinary(string op)(Item other)
		if((op == "+")||(op == "-")||(op == "*")||(op == "/"))
	{

		if((comps == 0)||(other.comps == 0))
			return Item();
		
		// Works for anything except byte[] and string arrays, throws in that case
		return tryMatch!(
			(void* _1, _2) => Item(),  // void* always produces an empty item
			(_1, void* _2) => Item(),

			(_1, _2) {

				// let standard arithmetic conversions get the type
				typeof(_1[0] + _2[0])[3] aVals;					
				size_t uComps;

				if(other.comps == 1){    // If they are single valued iterate to my size

					uComps = comps;
					foreach(i; 0..uComps)
						mixin( "aVals[i] = to!(typeof(*(aVals.ptr)))(_1[i] "~op~" _2[0]);" );

				}
				else if(comps == 1){    // if I'm single valued iterate to thier size

					uComps = other.comps;
					foreach(i; 0..uComps)
						mixin( "aVals[i] = to!(typeof(*(aVals.ptr)))(_1[0] "~op~" _2[i]);" );	

				}
				else if(comps == other.comps){ // both multi-valued and same
						
					uComps = comps;
					foreach(i; 0..uComps)
						mixin( "aVals[i] = to!(typeof(*(aVals.ptr)))(_1[i] "~op~" _2[i]);" );

				}
				else{  // multi-valued and not the same
					throw new MatchException(format!(
						"Binary operation '%s' not supported between %s[%d] and %s[%d]"
					)(op, typeStringOf(), comps, other.typeStringOf(), other.comps));
				}

				Item output; 		
				output.values = aVals;
				output.comps = uComps;
				return output;
			}
		)(values, other.values);

	}

	/++ The length of each item value. 
	 + Special values:
	 +   0 indicates a variable length item
	 +   -1 indicates an uninitialized item (void*) content
	 +/
	@property int sizeEach() {
		return values.match!(
			(void* _) => 0,
			(byte[3] _) => 1,
			(short[3] _) => 2,
			(int[3] _) => 4,
			(long[3] _) => 8,
			(ubyte[3] _) => 1,
			(ushort[3] _) => 2,
			(uint[3] _) => 4,
			(ulong[3] _) => 8,
			(float[3] _) => 4,
			(double[3] _) => 8,
			(string[3] _) => VAR_ITEM_LEN,  // -1 = variable length, see var_t.shape (SQL)
			(ubyte[][3] _) => VAR_ITEM_LEN  // -1 = variable length, see var_t.shape (SQL)
		);
	}

	int sizeOf(int idx){
		if(idx > comps)
			throw new RangeError("Index out of range");

		return values.match!(
			(void* _) => 0,
			(ubyte[][3] a) => to!int(a[idx].length),
			(string[3] a) => to!int(codeLength!char(a[idx])),
			a => this.sizeEach()
		);	
	}

	string info(){
		if(isNull()) return "empty";

		string sBytesEa = (sizeEach == 0) ? "*":to!string(sizeEach);

		string sVals = values.match!(
			(void* p) => "null",              // matches null case (void* type)
			(string[3] a) => format!"%s"(a[0..comps]),
			a => format!"%s"(a[0..comps])     // matches everything else
		);

		return format!"%s encoding=%s bytesEa=%s value=%s"(
			itemOf, encoding().toString(), sBytesEa, sVals
		);
	}

	string toString(){
		return info();
	}

	RT fail(RT)(){
		throw new MatchException("Requested return type does not match current value type");
		return RT.init;
	}

	/++ Get the whole array assuming it is exactly the type given as the 
	 + template parameter
	 +/
	TVal[] get(TVal)(){
		return values.match!(
			(TVal[] a) => a[0..3],  // Matches anything that promotable to a slice
			_ => fail!(TVal[])()    // Match anything else
		);	
	}

	/++ Get a single component of an exactly specified type +/
	TComp get(TComp)(int idx){
		if(idx > comps)
			throw new RangeError("Index out of range");

		return values.match!(
			(TComp[3] a) => a[idx],  // Maches a static array of three things
			_ => fail!TComp()        // Matches anything else
		);
	}

	/++ Convert the entire object to the desired slice type if possible +/
	TRet[] as(TRet)(){
		return values.match!(
			(TRet[] a) => a[0..comps],
			(a)        => to!(TRet[])(a[0..comps]),
			_ => fail!(TRet[])()
		);
	}

	/++ Convert the type contained to the type desired if possible +/
	TRet as(TRet)(int idx){
		if(idx > comps)
			throw new RangeError("Index out of range");

		return values.match!(
			(a) => to!TRet(a[idx]),  // matches anything indexable
			_ => fail!TRet()         // matches anything else
		);
	}


	/++ Write the binary value into a buffer of sufficent length and 
	 + return the number of bytes written.  Throws if buffer is too small
	 +/
	size_t write(Endian EN)(ubyte[] buffer){

		size_t uNeed = 0;
		foreach(int i; 0..to!int(comps)) uNeed += sizeOf(i);

		enforce(buffer.length >= uNeed, format!(
			"Output buffer of %d bytes is too small to hold item of %s bytes."
		)(buffer.length, uNeed));

		// BIG FREAKING HINT:
		//
		// To debug wierd match errors compile with:
		//
		//    env DFLAGS="-verrors=spec"   [normal make]  2> errors.txt
		//
		// and grep errors.txt for the module and line number.
		return values.match!(

			(void* _) => uNeed = 0,

			(string[3] valAry) {
				size_t offset = 0;
				foreach(int i; 0..to!int(comps)){                   // comps is from struct scope
					size_t len = sizeOf(i);                          // sizeOf is from struct scope
					string s = toUTF8(valAry[i]);
					buffer[offset..offset+len] = (cast(ubyte[])s)[]; // buffer from outer scope
					offset += len;
				}
				return uNeed;
			},

			(ubyte[][3] valAry){
				size_t offset = 0;
				foreach(int i; 0..to!int(comps)){            // comps is from struct scope
					size_t len = sizeOf(i);                   // sizeOf is from struct scope 
					buffer[offset..offset+len] = valAry[i][]; // buffer from outer scope
					offset += len;
				}
				return uNeed;
			},

			// All intergral types
			( valAry) {
				size_t offset = 0;
				foreach(i; 0..comps){           // comps is from struct scope
					bitWrite!(typeof(valAry[0]), endian)(buffer, valAry[i], offset);  // buffer is from the outer scope
					offset += sizeEach();                    // sizeEach is from struct scope
				}
				return uNeed;
			}
		);
	}
}

// Tests for the Item structure
unittest{
	import std.stdio;

	Item item;
	item.info();
	
	byte[3] stuff = [0x01, 0x02, 0x03];
	item = stuff;
	writeln(item.info());

	writeln(format!("Whole item as bytes %s")(item.as!byte()));
	writeln(format!("Whole item as ulongs %s")(item.as!ulong()));

	byte[3] copyout = item.get!(byte)();
	writeln(format!"The copy out was %s"(copyout));

	byte b = item.get!byte(1);
	writeln(format!"Byte 1 is: %f"(b));

	double d = item.as!(double)(2);
	writeln(format!"Byte 2 as a double: %f"(d));

	// Now turn it into a scalar
	item = 3;
	writeln(item.info());	

	item = null;
	writeln(item.info());

	string[3] other = ["1.23","2.34","3.45"];
	item = other;
	writeln(item.info());
	string[3] sCopyOut = item.get!string();

	writeln(format!("String 2 is %s")(item.get!string(2)));

	writeln(format!("String 2 as double is %.4e")(item.as!double(2)));

	writeln(format!("Whole item as doubles is %s")(item.as!double()));

	// Now try for 2-D vectors
	item = [2.45678f, 3.1415f];
	writeln(item.info());

	// And doubles, just to be sure
	item = [2.45678, 3.1415];
	writeln(item.info());

	// Handling 1-component of raw bytes
	ubyte[] ub = [0x1, 0x2, 0x3, 0x4, 0x5, 0x6];
	item = [ub];

	writeln(item.info());

	// Adding two 1-component items.
	Item one, two;
	one = 1;
	two = 2.0;
	Item three = one + two;
	writeln("One is:", one.info());
	writeln("Two is:", two.info());
	writeln("Three is:", three.info());

	Item check = 3.0;  // For now item types are sticky, no auto promote
	writeln("Check on:", check.info());
	
	assert(check == three);
	writefln("INFO: dastelem.item unittest passed");
}
