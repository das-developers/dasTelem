# Decompression Plugin Interface List

Flight software data compression schemes are as varied as missions.  Thus, 
dastelem does not attempt to define general parsing rules for decompressing
packets.  Instead  it uses binary plugins to hand decompression, with the plugin
binary path listed in the database instead.  The following decompression plugin
interfaces are supported.

## Plugin Interface cc64-sp-ow-drt-v0.1

For this interface, decompression occurs at the following stage of the
packet processing sequence:

1. Packet selection from the DB
2. \>>> *Decompression* <<<
3. Un-segmentation
4. Level 0 channel data parsing to Level 1 variable data
5. Level 1 variable data calibration to quicklook data

The value entered in in `packet_t.dcmp_iface` for this interface is:
```
  cc64-sp-ow-drt-v0.1
```

Subsections of the interface identifier have the following meaning:

* **cc64** - C Function Call, 64-bit architecture
* **sp**  - Single Packet
* **ow**  - Overwite
* **drt** - D Runtime available
* **v0.1** - Version 0.1

Taking them one at a time:

* **cc64** - Function calls into the plugin use the C function call interface
  that is standard for the current operating system.  For Linux this is 
  [System V Application Binary Interface AMD64](http://refspecs.linuxfoundation.org/elf/x86_64-abi-0.99.pdf),
  For Windows this is the [Windows x64 ABI convention](https://learn.microsoft.com/en-us/cpp/build/x64-software-conventions?view=msvc-170&viewFallbackFrom=vs-2017).

* **sp** - Single packet, the atomic unit of decompression is a single 
  packet.

* **ow** - The decompressor should overwrite the original bytes with the
  decompressed bytes.  The supplied buffer will be big enough to hold
  the the increased size of the decompressed packet.

* **drt** - D runtime available.  The plugin is loaded by dastlm_l1db_reader
  using the D function (Runtime.loadLibrary).  Note if dastlm_l1db_reader 
  is not linked against libphobos.so *this interface is not supported*.

* **v0.1** - Function call definition set `0.1`.  Other versions of this interface definition may have different function names or different expectations on function behavior.

### cc64-sp-ow-drt-v0.1 function interface:

Using the C99 fixed with types, the specific function in the .so/.dll that will called has the signature:

```c
   extern(C) int32_t decompPacket(
   	uint16_t uPktID, uint8_t* pBuffer, uint32_t uBufSz, const Property* pProps,
   	uint32_t uPropSz, prop_write* putProp, log_write* logMsg, int32_t nLogLevel
   );
```

* **uPktId** - The ID of the packet to be decompressed

* **pBuffer** - A pointer to an array of bytes containing the compressed
  version of the packet.

* **uBufSz** - The number of bytes in the input packet

* **pProps** - A pointer to an array of `Property` structures providing extra data
  to the pluging, may be NULL.  Property structures have the following definition:
  ```c
  typedef struct property_t{
     const char* name;
     const char* type;
     const char* value;
  } Property;
  ```
  where acceptable values of `type` and `value` are the same as the `prop_write()`
  function definition below.

* **uPropSz** - The number of properties provided via pProps

* **putProp** - A function for writing back properties of the decompressed packet.
  *(See function signature below for details)*

* **logMsg** - A function for writing back log message about the decompression
  operation. *(See function signature below for details)*

* **nLogLevel** - An interger representing the level of messages that will be logged by the main program.  Plugins can save a few compute cycles by not calling `logMsg` if the logging level is *less than* this value.  *(Values from das2C, log.h repeated below)*

**Return Value:**
The return value is the number of bytes over-written at `pBuffer`, or
-1 of the packet could not be decompressed.  It is assumed that any log messages
associated with decompression failure are provided by the plugin via the
`logMsg` function.


The property call-back function is defined as:
```c
typedef int32_t prop_write(const char* name, const char* type, const char* value);
```
All string pointers are null (`\0`) terminated.
In `prop_write` the understood strings for `type` and the corresponding `value` strings are defined below.  These definitions were selected to match the `PropType` attribute from the XML schema, "das-basic-stream-v3.0.xsd":

|type|value format|
|----|------------|
|"bool"|One of the ASCII Strings `"true"`, `"false"`, `"1"` or `"0"`|
|"datetime"|An ISO-8601 ASCII time string with out the time zone (UTC is implied)<p>or the string `"now"` which represents the current datetime in UTC|
|"datetimeRange"|To datetimes as above separated by the string `" to "`|
|"int"|An ASCII integer in the range −9,223,372,036,854,775,807, +9,223,372,036,854,775,807 (long 64)|
|"intRange"|A pair of ASCII integers in the range above, separated by the string `" to "` |
|"real"|An ASCII floating point value in the range ±0.000000000000001×10^−308 to ±1.797693134862315×10^308,<p> exponential format is not required, nor is a decimal point for whole numbers, nor is a sign for positive numbers|
|"realRange"|A pair of ASCII floating point values in the range above separated by the string `" to "` |
|"string"|A generic UTF-8 encoded string, no particular interpretation is suggested.|

The logger call-back function is defined as:
```c
typedef int32_t log_write(int32_t level, const char* srcfile, int32_t line, const char* msg);
```
The parameters of the logging callback are listed below:
|Parameter|Purpose|
|---------|-------|
|level|The logging level for the given message *(see definiton table below)* |
|srcfile| The source file from which the log message was generated.  This is typically provided via the compiler macro __FILE__ in C and other languages |
|line|The line of the source file from which the log message was generated.  Typically provided via the compiler macro __LINE__ in C and other languages |
|msg|A UTF-8 encoded, null terminated, (aka `"\0"`) character string providing a message from the plugin |

Log level integers an corresponding strings are
|Log Level|Common Meaning|
|---------|--------------|
| >=255   |No Logging at all|
| >=100   |**Critical** - probably last message before program exits abrutly|
| >=80    |**Error** - indicates a normal error and program will likely exit |
| >=60    |**Warning** - A problem that an operator should know about |
| >=40    |**Info** - routine, but sparse, messages |
| >=20    |**Debug** - More verbose informational messages |
| >=0     |**Trace** - Rediculously verbose logging, possibly every function call, expected to fill up log files quickly|

### cc64-sp-ow-drt-v0.1 plugin expectations:

The function is expected to:

1. Return the number of bytes in the new packet, or -1 on an error.
2. Overwrite the input packet buffer data with the new packet data
3. Optionally, write property structs containing processing metadata such as compression ratios
4. Optionally, write any error/info/debug statements via the logger

The overall plugin is expected to:

1. If using the D runtime, be compiled against libphobos2.so. Static
   compilation will result in two (or more) garbage collectors running
   at the same time attempting to change the same internal globals.
   (this would be bad)

### cc64-sp-ow-drt-v0.1 interface limitiations and implications:

Since the call inteface provides the size of the working buffer, but not
the size of the input packet, the plugin must understand packet parsing 
rules sufficently to determine the number of valid input bytes on it's own.
Since the plugin must understand compressed packet structures in general 
this is not a burdonsome requirement.

The atomic unit of operation is a single packet.  This means segmented sets
must be un-segmented before they can be sent to the plugin function, unless
decompression is preformed segment by segment.

For this particular interface the plugin may make use of the D garbage
collector.  This works because libphobos2 is linked by the main program.
