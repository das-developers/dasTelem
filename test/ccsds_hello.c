/* Copyright (C) 2024 Chris Piker <chris-piker@uiowa.edu>
 * SPDX-License-Identifier: MIT-0 */

/* A null decompressor for testing interfaces the plugin decompression interface.
 * 
 * Assumes CCSDS packets so that the length field can be calculated.
 *
 * Compile with:
 *   gcc -g -Wall -fpic -shared -o null_ccsds_decomp.so null_ccsds_decomp.c 
 *
 * Then set it as you decompressor for a packet type in the pkt_type_t table:
 *
 * update pkt_type_t set dcmp_iface = 'cc64-sp-ow-drt-v0.1', dcmp_plugin = 'null_ccsds_decomp.so'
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
	const Property* pProps,     /* Provides extra config info to the plugin */
	uint32_t uProps,            /* Number of configuration properties */
	prop_write* propFunc,       /* Write back stream properties */
	int32_t nLevel,             /* Caller's current log level */
	log_write* logFunc          /* Write back log messages */
){
	// Ignoring any inputs from pProps and nProps.

	propFunc("decompressor","string","ccsds_hello");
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

	char hello[5] = {'H','E','L','L','O'};
	int i = 0;
	uint8_t uWrote = 0;
	for(uint32_t u = uOrigSz; (u < uBufSz) && (i < 5); ++u, ++i){
		pBuffer[u] = hello[i];
		++uWrote;
	}

	// Set the new CCSDS length
	uint16_t uInPktSz = pBuffer[4]*256 + pBuffer[5] + uWrote;
	pBuffer[4] = (uInPktSz >> 8)&0xFF;
	pBuffer[5] = uInPktSz & 0xFF;

	return uOrigSz + i - 1;  // Send the new length
}
