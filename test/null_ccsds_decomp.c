/* A null decompressor for testing interfaces the plugin decompression interface.
 * 
 * Assumes CCSDS packets so that the length field can be calculated.
 *
 * Compile with:
 *   gcc -g -Wall -fpic -shared -o null_ccsds_decomp.so null_ccsds_decomp.c 
 *
 * Then set it as you decompressor for a packet type in the packet_t table:
 *
 * update packet_t set dcmp_iface = 'cc64-sp-ow-drt-v0.1', dcmp_plugin = 'null_ccsds_decomp.so'
 *   where l0id = YOUR_PKT_ID;
 *
 * And run it via:
 *
 *    dastlm_l0db_reader -D -I YOUR_PKT_ID INST MODEL BEGIN END
 *
 * for some data you have lying around for the instrument, model and time range above.
 *
 */

#include <stdint.h>
#include <stdio.h>

typedef struct property_t{
   const char* name;
   const char* type;
   const char* value;
} Property;

typedef int32_t prop_write(const char* name, const char* type, const char* value);

typedef int32_t log_write(int32_t level, const char* srcfile, int32_t line, const char* msg);


#define LOG_CRIT  100
#define LOG_ERROR  80
#define LOG_WARN   60
#define LOG_INFO   40
#define LOG_DEBUG  20
#define LOG_TRACE   0


int8_t configure(
    const Property* pProps,    /* Provides Config & Info to the plugin */
    uint32_t nProps,           /* Number of configuration properties */
    uint32_t* nLevel,          /* Caller's current log level */
    prop_write* propFunc,      /* Write back stream properties */
    log_write* logFunc         /* Write back log messages */
){
	// Ignoring any inputs from pProps and nProps.

	propFunc("decompressor","string","null_ccsds_decomp");
	logFunc(LOG_INFO, __FILE__, __LINE__, "null_ccsds_decomp loaded");
	return 1;
}

/* A do nothing decompressor that just writes "hello" as many times as it can
   in the buffer free space after legitimate packet data */

int32_t decompress(
   uint16_t uPktId,   // The PacketID as determined by the caller
   uint8_t* pBuffer,  // The buffer with the compressed bytes
   uint32_t uBufSz,   // Size of pBuffer
   int32_t  nLevel,   // Current caller logging leve
   log_write* logFunc // write-back log message function
){

	if(nLevel <= LOG_TRACE){
		char sMsg[64] = {'\0'};
		snprintf(sMsg, 63, "Decompressing x%03hx", uPktId);
		logFunc(LOG_TRACE, __FILE__, __LINE__, "Decompressing a packet");
	}

	// Get CCSDS packet length
	if(uBufSz < 7){
		logFunc(LOG_WARN, __FILE__, __LINE__, "Packet too short for valid CCSDS input");
		return -1;
	}

	uint32_t uOrigSz = pBuffer[4]*256 + pBuffer[5] + 7;

	char hello[5] = {'h','e','l','l','0'};
	int i = 0;
	for(uint32_t u = uOrigSz; u < uBufSz; ++u){
		pBuffer[u] = hello[i];
		if(i < 4) ++i;
		else i = 0;
	}

	return uOrigSz;  // Pretend I didn't change anything
}