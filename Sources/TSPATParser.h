#import <Foundation/Foundation.h>
#import "Channel.h"

NS_ASSUME_NONNULL_BEGIN

@interface TSPATParser : NSObject

/// Parse MPEG-TS buffer into programs (频道) for one RF frequency.
/// Performs 0x47 resync, collects PAT/PMT/SDT sections with CRC checks.
/// Returns real services when possible; empty array if nothing parseable.
+ (NSArray<Channel *> *)channelsFromTSData:(NSData *)data
                               frequencyHz:(uint32_t)freqHz
                              bandwidthHz:(uint32_t)bwHz
                           signalStrength:(uint16_t)strength
                                      snr:(uint16_t)snr;

/// Align raw USB bytes to 188-byte MPEG-TS packets (may return empty).
+ (NSData *)resyncTSData:(NSData *)data;

/// YES if buffer looks like real MPEG-TS (sync density), not demod noise / wrong standard (e.g. DVB-T into DTMB stick).
+ (BOOL)isLikelyMPEGTS:(NSData *)data;

/// Fast quality score for scan capture: 0=noise/empty, 1=weak/partial TS, 2=good phase-aligned TS.
+ (int)mpegTSQuality:(NSData *)data;

/// Diagnostic summary for developer logs (never nil).
+ (NSString *)diagnoseTSData:(NSData *)data;

/// Fetch a complete PMT section from TS bytes (nil if not found).
+ (nullable NSData *)pmtSectionFromTS:(NSData *)ts pmtPid:(uint16_t)pmtPid;

/// Diagnose why a PMT PID may not yield a section (packet counts, table ids).
+ (NSString *)diagnosePidInTS:(NSData *)ts pid:(uint16_t)pid;

/// Re-read PAT and return PMT PID for a program/service number (0 if missing).
+ (uint16_t)pmtPidFromTS:(NSData *)ts programNumber:(uint16_t)progNum;

/// Parse PMT for video/audio/PCR PIDs. Returns YES if section looks valid.
/// Untyped ES may fall back to PCR_PID only when no audio ES exists (avoids labeling radio as TV).
/// `outVideoStreamType` receives the MPEG-TS stream_type byte for the chosen video ES (0 if unknown).
+ (BOOL)parsePMT:(NSData *)pmt
        videoPid:(uint16_t *)outV
        audioPid:(uint16_t *)outA
          pcrPid:(nullable uint16_t *)outPcr
 videoStreamType:(nullable uint8_t *)outVideoStreamType;

/// Human-readable dump of every ES in a PMT (stream_type + PID + descriptors).
+ (NSString *)describePMT:(NSData *)pmt;

/// SDT map: @{ @(serviceId): @{ @"name": NSString, @"type": @(service_type) } }.
+ (NSDictionary<NSNumber *, NSDictionary *> *)serviceInfoFromSDT:(NSData *)ts;

/// YES for synthetic fallbacks like "节目 1 (SID …)" / "广播 1 (SID …)".
+ (BOOL)isPlaceholderChannelName:(NSString *)name;

@end

NS_ASSUME_NONNULL_END
