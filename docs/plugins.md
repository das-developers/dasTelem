# Decompression plugin interface list

Since compression schemes are as varied as missions, *das* Telem does not
attempt to hold parsing rules for decompressing packets.  Instead it provides
a 1-N plug-in interfaces for sending level 0 packets through an external
decompressor.  The supported interfaces are listed below.

## cfc64-dra-sp-ow-v0.1

**Interface Identifier:** `dastlm-cc-dr-pp-ow-v0.1`

Subsections of the interface identifier have the following meaning:

* **cfc64** - C Function Call, 64-bit architecture
* **dra** - D Runtime Available
* **sp**  - Single Packet
* **ow**  - OverWite
* **v0.1** - Version 0.1

Taking them one at a time:

* **cfc64** - Function calls into the plugin use the C function call interface
  that is standard for the current operating system.  For Linux this is 
  [System V Application Binary Interface AMD64](http://refspecs.linuxfoundation.org/elf/x86_64-abi-0.99.pdf),
  For Windows this is the [Windows x64 ABI convention](https://learn.microsoft.com/en-us/cpp/build/x64-software-conventions?view=msvc-170&viewFallbackFrom=vs-2017).

* **dra** - D runtime available.  The plugin is loaded by dastlm_l1db_reader
  using the D function (Runtime.loadLibrary).  Note if dastlm_l1db_reader 
  is not linked against libphobos.so *this interface is not supported*.

* **sp** - Single packet, the atomic unit of decompression is a single 
  packet.

* **ow** - The decompressor should overwrite the original bytes with the
  decompressed bytes.  The supplied buffer will be big enough to hold
  the the increased size of the decompressed packet.

Using the C99 fixed with types, the specific function in the .so/.dll that
will called by dastelem has the signature:

```c
   extern(C) int32_t decmpPacket(
   	uint16_t uPktID, uint8_t* pBuffer, uint32_t uBufSize, const Property* pProps,
   	uint32_t uPropSz, prop_write* putProp, log_write* logMsg
   );
```
Where the call-back function types are defined as follows:
```c
typedef int32_t prop_write(const char* name, const char* type, const char value);

typedef int32_t log_write(int32_t level, const char* srcfile, int32_t line, const char* msg);
```
and the understood strings and expected value formats for `type` in `prop_write` are:
|type|value format|
|----|------------|
|bool|One of the ASCII Strings `true`, `false`, `1` or `0`|
|datetime|An ISO-8601 ASCII time string with out the time zone (UTC is implied)<p>or the string `now` which represents the current datetime in UTC|
|datetimeRange|To datetimes as above separated by the string ` to `|
|int|An ASCII integer in the range −9,223,372,036,854,775,807, +9,223,372,036,854,775,807 (long 64)|
|intRange|A pair of ASCII integers in the range above, separated by the string ` to ` |
|real|An ASCII floating point value in the range ±0.000000000000001×10^−308 to ±1.797693134862315×10^308,<p> exponential format is not required, nor is a decimal point for whole numbers, nor is a sign for positive numbers|
|realRange|A pair of ASCII floating point values in the range above separated by the string ` to ` |
|string|A generic UTF-8 encoded string, no particular interpretation is suggested.|

### cfc64-dra-sp-ow-v0.1 expected plugin operation:

* The plugin may make use of the D garbage collector, because libphobos2 
  is linked by the main program.  This works so long as the plugin and
  dastlm_l0db_reader are compiled against the save version of libphobos

The function is expected to:

1. Return the number of bytes in the new packet, or -1 on an error.
2. Over-write the input packet data with the new packet data
  3. Optionally, write property structs containing processing metadata such as compression ratios
  4. Optionally, write any error/info/debug statements via the logger

The re-written packet must match the format of the "read-as" APID, which must already be defined in the existing parsing rules tables (which are apid_t, chan_t, var_t, param_t & dataset_t).

In this way the L1/QL reader can be expanded with fast binary parsing, but:
 * Random decompression routines need not be describable via any sort of DB schema.
 * Processing plugins need not worry about memory management
 * Multiple APIDs can be handled by the same plugin if desired.

This doesn't change the code Kevin is writing now, but the current core functionality will likely end up inside a different framework.

One can imagine doing this even more efficiently with a DB aware compiler-driver, but I think that's outside the scope of what we want to deal with this month.  Maybe next mission.
