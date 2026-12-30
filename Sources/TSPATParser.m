#import "TSPATParser.h"
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/error.h>
#include <string.h>

@implementation TSPATParser

#pragma mark - CRC / sync

static uint32_t crc32_mpeg(const uint8_t *data, size_t len) {
    uint32_t crc = 0xFFFFFFFF;
    for (size_t i = 0; i < len; i++) {
        crc ^= ((uint32_t)data[i]) << 24;
        for (int b = 0; b < 8; b++) {
            if (crc & 0x80000000)
                crc = (crc << 1) ^ 0x04C11DB7;
            else
                crc <<= 1;
        }
    }
    return crc;
}

static BOOL section_crc_ok(const uint8_t *s, NSUInteger total) {
    if (total < 4) return NO;
    uint32_t expect = ((uint32_t)s[total - 4] << 24) | ((uint32_t)s[total - 3] << 16) |
                      ((uint32_t)s[total - 2] << 8) | (uint32_t)s[total - 1];
    uint32_t got = crc32_mpeg(s, total - 4);
    return expect == got;
}

+ (NSData *)resyncTSData:(NSData *)data {
    if (data.length < 188 * 8) return [NSData data];
    const uint8_t *bytes = data.bytes;
    NSUInteger len = data.length;

    /*
     * Score each phase 0..187 by sync density on several windows across the
     * buffer. Early post-tune USB is often noise while real TS appears later;
     * scoring only the first 512KB used to miss those muxes (aligned=0B).
     */
    NSUInteger bestPhase = NSNotFound;
    NSUInteger bestHits = 0;
    NSUInteger bestWinStart = 0;
    const NSUInteger winSize = 256 * 1024;
    NSUInteger winStep = 128 * 1024;
    if (winStep > len) winStep = len;

    for (NSUInteger winStart = 0; winStart + 188 * 16 <= len; ) {
        NSUInteger sampleEnd = MIN(len, winStart + winSize);
        for (NSUInteger phase = 0; phase < 188; phase++) {
            NSUInteger hits = 0;
            NSUInteger probes = 0;
            for (NSUInteger off = winStart + phase; off + 188 <= sampleEnd; off += 188) {
                probes++;
                if (bytes[off] == 0x47)
                    hits++;
            }
            if (probes < 8) continue;
            /* ≥35% sync — real DTMB ≫85%; allow weak BER / late lock */
            if (hits * 100 >= probes * 35 && hits > bestHits) {
                bestHits = hits;
                bestPhase = phase;
                bestWinStart = winStart;
            }
        }
        if (winStart + winStep + 188 * 16 > len) break;
        winStart += winStep;
        /* Cap work on multi-MB captures */
        if (winStart > 4 * 1024 * 1024) break;
    }

    if (bestPhase == NSNotFound) {
        /* Sustained run: ≥6 of 8 consecutive syncs (tolerate 1–2 BER hits). */
        for (NSUInteger i = 0; i + 188 * 8 <= len; i++) {
            int hits8 = 0;
            for (int k = 0; k < 8; k++) {
                if (bytes[i + (NSUInteger)k * 188] == 0x47) hits8++;
            }
            if (hits8 < 6) continue;
            NSUInteger start = i;
            NSUInteger usable = ((len - start) / 188) * 188;
            NSUInteger hits = 0, pkts = 0;
            NSUInteger check = MIN(usable, (NSUInteger)64 * 1024);
            for (NSUInteger off = 0; off + 188 <= check; off += 188) {
                pkts++;
                if (bytes[start + off] == 0x47) hits++;
            }
            if (pkts >= 8 && hits * 100 >= pkts * 35)
                return [data subdataWithRange:NSMakeRange(start, usable)];
            /* Skip ahead — dense search is O(n); jump a packet */
            if (i + 188 < len) i += 187;
        }
        return [NSData data];
    }

    NSUInteger start = bestWinStart + bestPhase;
    while (start + 188 <= len && bytes[start] != 0x47)
        start += 188;
    if (start + 188 > len)
        return [NSData data];

    NSUInteger usable = ((len - start) / 188) * 188;
    if (usable < 188 * 8) return [NSData data];

    /* Final gate: returned window must remain mostly synced */
    {
        NSUInteger hits = 0, pkts = 0;
        NSUInteger check = MIN(usable, (NSUInteger)256 * 1024);
        for (NSUInteger off = 0; off + 188 <= check; off += 188) {
            pkts++;
            if (bytes[start + off] == 0x47) hits++;
        }
        if (pkts < 8 || hits * 100 < pkts * 35)
            return [NSData data];
    }
    return [data subdataWithRange:NSMakeRange(start, usable)];
}

#pragma mark - Section assembly

/**
 * Collect complete PSI sections for `pid`.
 * @param expectedTableId  <0 to accept any; else require matching table_id.
 * @param requireCRC       when YES, drop sections that fail MPEG CRC.
 */
+ (NSArray<NSData *> *)sectionsFromTS:(NSData *)ts
                                  pid:(uint16_t)pid
                      expectedTableId:(int)expectedTableId
                           requireCRC:(BOOL)requireCRC {
    NSData *aligned = [self resyncTSData:ts];
    if (aligned.length < 188) return @[];

    const uint8_t *bytes = aligned.bytes;
    NSUInteger len = aligned.length;
    NSMutableArray<NSData *> *out = [NSMutableArray array];

    NSMutableData *section = [NSMutableData data];
    __block BOOL started = NO;
    __block NSUInteger needed = 0; /* 0 = unknown until header available */

    /* Emit one completed section from the front of `section` if possible.
       Returns YES if a section was consumed (caller may loop for packing). */
    BOOL (^tryEmit)(void) = ^BOOL {
        if (!started || needed == 0 || section.length < needed) return NO;
        NSData *done = [section subdataWithRange:NSMakeRange(0, needed)];
        const uint8_t *s = done.bytes;
        BOOL tidOK = (expectedTableId < 0) || (s[0] == (uint8_t)expectedTableId);
        BOOL crcOK = !requireCRC || section_crc_ok(s, needed);
        if (tidOK && crcOK)
            [out addObject:done];
        if (section.length > needed) {
            NSData *rest = [section subdataWithRange:NSMakeRange(needed, section.length - needed)];
            [section setData:rest];
            needed = 0;
            if (section.length >= 3) {
                const uint8_t *r = section.bytes;
                uint16_t sl = ((r[1] & 0x0F) << 8) | r[2];
                needed = (NSUInteger)sl + 3;
                if (needed < 8 || needed > 4096) {
                    started = NO;
                    needed = 0;
                    [section setLength:0];
                } else {
                    started = YES;
                }
            } else {
                started = (section.length > 0);
                needed = 0;
            }
        } else {
            started = NO;
            needed = 0;
            [section setLength:0];
        }
        return YES;
    };

    void (^updateNeeded)(void) = ^{
        if (!started || needed != 0 || section.length < 3) return;
        const uint8_t *s = section.bytes;
        uint16_t sectionLength = ((s[1] & 0x0F) << 8) | s[2];
        needed = (NSUInteger)sectionLength + 3;
        if (needed < 8 || needed > 4096) {
            started = NO;
            needed = 0;
            [section setLength:0];
        }
    };

    for (NSUInteger off = 0; off + 188 <= len; off += 188) {
        const uint8_t *p = bytes + off;
        if (p[0] != 0x47) continue;
        /* Skip packets with transport_error_indicator */
        if (p[1] & 0x80) continue;

        uint16_t packetPid = ((p[1] & 0x1F) << 8) | p[2];
        if (packetPid != pid) continue;

        BOOL pusi = (p[1] & 0x40) != 0;
        int afc = (p[3] >> 4) & 0x3;
        int idx = 4;
        if (afc == 2 || afc == 3) {
            int afl = p[4];
            idx = 5 + afl;
            if (idx >= 188) continue;
        }
        if (afc == 0 || afc == 2) continue; /* no payload */
        if (idx >= 188) continue;

        if (pusi) {
            /*
             * pointer_field: first `pointer` bytes of payload finish the PREVIOUS
             * section; the new section starts after that. Dropping those bytes
             * was why scan saw lots of TS but PAT=no.
             */
            int pointer = p[idx++];
            if (pointer < 0 || idx + pointer > 188) {
                started = NO;
                needed = 0;
                [section setLength:0];
                continue;
            }
            if (started && pointer > 0) {
                [section appendBytes:p + idx length:(NSUInteger)pointer];
                updateNeeded();
                while (tryEmit()) {}
            } else if (!started && pointer > 0) {
                /* Orphan tail with no prior section — skip */
            }
            idx += pointer;

            /* New section begins here */
            started = YES;
            needed = 0;
            [section setLength:0];
            if (idx < 188)
                [section appendBytes:p + idx length:(NSUInteger)(188 - idx)];
        } else if (started) {
            [section appendBytes:p + idx length:(NSUInteger)(188 - idx)];
        } else {
            continue;
        }

        updateNeeded();
        while (tryEmit()) {}
    }

    /* Never silently drop CRC — that invented bogus SIDs (e.g. 32829) from video PIDs. */
    return out;
}

+ (NSData *)bestSectionFromTS:(NSData *)ts pid:(uint16_t)pid tableId:(int)tableId {
    NSArray<NSData *> *secs = [self sectionsFromTS:ts pid:pid expectedTableId:tableId requireCRC:YES];
    if (secs.count == 0) return nil;
    /* Prefer longest (most programs / descriptors) */
    NSData *best = secs.firstObject;
    for (NSData *s in secs) {
        if (s.length > best.length) best = s;
    }
    return best;
}

#pragma mark - SDT names / service_type

/** @{ @(sid): @{ @"name": NSString, @"type": @(service_type) } } */
+ (NSDictionary<NSNumber *, NSDictionary *> *)serviceInfoFromSDT:(NSData *)ts {
    NSMutableDictionary<NSNumber *, NSDictionary *> *map = [NSMutableDictionary dictionary];
    /* SDT actual=0x42, other=0x46 on PID 0x0011 */
    for (int tid = 0x42; tid <= 0x46; tid += 4) {
        NSArray<NSData *> *secs = [self sectionsFromTS:ts pid:0x0011 expectedTableId:tid requireCRC:YES];
        for (NSData *sec in secs) {
            if (sec.length < 11) continue;
            const uint8_t *s = sec.bytes;
            uint16_t sectionLength = ((s[1] & 0x0F) << 8) | s[2];
            NSUInteger end = MIN(sec.length, (NSUInteger)sectionLength + 3);
            if (end < 12) continue;
            end -= 4; /* CRC */
            NSUInteger pos = 11; /* after original_network_id + reserved */
            while (pos + 5 <= end) {
                uint16_t sid = (uint16_t)((s[pos] << 8) | s[pos + 1]);
                uint16_t descLoop = ((s[pos + 3] & 0x0F) << 8) | s[pos + 4];
                pos += 5;
                NSUInteger descEnd = MIN(end, pos + descLoop);
                NSString *name = nil;
                uint8_t serviceType = 0;
                while (pos + 2 <= descEnd) {
                    uint8_t tag = s[pos];
                    uint8_t dlen = s[pos + 1];
                    if (pos + 2 + dlen > descEnd) break;
                    if (tag == 0x48 && dlen >= 3) { /* service_descriptor */
                        serviceType = s[pos + 2];
                        uint8_t providerLen = s[pos + 3];
                        NSUInteger nameOff = pos + 4 + providerLen;
                        if (nameOff < pos + 2 + dlen) {
                            uint8_t nameLen = s[nameOff];
                            if (nameOff + 1 + nameLen <= pos + 2 + dlen && nameLen > 0) {
                                name = [self dvbString:s + nameOff + 1 length:nameLen];
                            }
                        }
                    }
                    pos += 2 + dlen;
                }
                pos = descEnd;
                if (name.length == 0 && serviceType == 0)
                    continue;
                NSMutableDictionary *info = [NSMutableDictionary dictionary];
                if (name.length > 0) info[@"name"] = name;
                if (serviceType > 0) info[@"type"] = @(serviceType);
                NSDictionary *prev = map[@(sid)];
                if (!prev || (serviceType > 0 && [prev[@"type"] unsignedIntValue] == 0) ||
                    (name.length > 0 && ![prev[@"name"] length])) {
                    if (prev) {
                        if (!info[@"name"] && prev[@"name"]) info[@"name"] = prev[@"name"];
                        if (!info[@"type"] && prev[@"type"]) info[@"type"] = prev[@"type"];
                    }
                    map[@(sid)] = info;
                }
            }
        }
    }
    return map;
}

+ (NSDictionary<NSNumber *, NSString *> *)serviceNamesFromSDT:(NSData *)ts {
    NSDictionary *info = [self serviceInfoFromSDT:ts];
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    for (NSNumber *sid in info) {
        NSString *name = info[sid][@"name"];
        if (name.length > 0) map[sid] = name;
    }
    return map;
}

+ (BOOL)isPlaceholderChannelName:(NSString *)name {
    if (name.length == 0) return YES;
    return [name hasPrefix:@"节目 "] || [name hasPrefix:@"广播 "];
}

+ (BOOL)sdtServiceTypeIsRadio:(uint8_t)t {
    return (t == 0x02 || t == 0x07 || t == 0x0A);
}

/** Decode DVB text (prefer UTF-8 / GB2312 common in CN; strip control codes). */
+ (NSString *)dvbString:(const uint8_t *)bytes length:(NSUInteger)len {
    if (len == 0) return @"";
    NSUInteger off = 0;
    NSStringEncoding enc = NSUTF8StringEncoding;
    /* First byte may be encoding select per ETSI EN 300 468 */
    if (bytes[0] < 0x20) {
        switch (bytes[0]) {
            case 0x01: enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingISOLatin1); break;
            case 0x11: enc = NSUTF16BigEndianStringEncoding; break;
            case 0x14: enc = NSUTF8StringEncoding; break;
            case 0x13: /* GB-2312-80 */
                enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
                break;
            default:
                enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
                break;
        }
        off = 1;
    } else {
        /* China DTMB often raw GB without select byte */
        enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
    }
    if (off >= len) return @"";
    NSData *d = [NSData dataWithBytes:bytes + off length:len - off];
    NSString *s = [[NSString alloc] initWithData:d encoding:enc];
    if (!s)
        s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s)
        s = [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
    if (!s) return [NSString stringWithFormat:@"节目"];
    /* Strip non-printable */
    NSMutableString *clean = [NSMutableString stringWithCapacity:s.length];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= 0x20 || c == '\t') [clean appendFormat:@"%C", c];
    }
    NSString *trimmed = [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.length ? trimmed : @"节目";
}

#pragma mark - PMT

+ (NSData *)pmtSectionFromTS:(NSData *)ts pmtPid:(uint16_t)pmtPid {
    if (pmtPid == 0 || pmtPid == 0x1FFF) return nil;
    NSData *sec = [self bestSectionFromTS:ts pid:pmtPid tableId:0x02];
    if (sec) return sec;
    /* Accept any table on this PID (some muxes oddities) then filter */
    NSArray<NSData *> *any = [self sectionsFromTS:ts pid:pmtPid expectedTableId:-1 requireCRC:NO];
    for (NSData *s in any) {
        if (s.length > 0 && ((const uint8_t *)s.bytes)[0] == 0x02)
            return s;
    }
    return nil;
}

+ (NSString *)diagnosePidInTS:(NSData *)ts pid:(uint16_t)pid {
    NSData *aligned = [self resyncTSData:ts];
    if (aligned.length < 188)
        return [NSString stringWithFormat:@"pid=%u: no aligned TS (%lu B)", pid, (unsigned long)ts.length];
    const uint8_t *bytes = aligned.bytes;
    NSUInteger len = aligned.length;
    NSUInteger pkts = 0, pusi = 0, scrambled = 0;
    NSMutableSet<NSNumber *> *tids = [NSMutableSet set];
    for (NSUInteger off = 0; off + 188 <= len; off += 188) {
        const uint8_t *p = bytes + off;
        if (p[0] != 0x47) continue;
        uint16_t packetPid = ((p[1] & 0x1F) << 8) | p[2];
        if (packetPid != pid) continue;
        pkts++;
        if (p[1] & 0x40) pusi++;
        if ((p[3] >> 6) & 0x3) scrambled++;
        int afc = (p[3] >> 4) & 0x3;
        int idx = 4;
        if (afc == 2 || afc == 3) {
            int afl = p[4];
            idx = 5 + afl;
            if (idx >= 188) continue;
        }
        if (afc == 0 || afc == 2) continue;
        if (p[1] & 0x40) {
            int pointer = p[idx];
            int ti = idx + 1 + pointer;
            if (ti < 188) [tids addObject:@(p[ti])];
        }
    }
    NSMutableString *tidStr = [NSMutableString string];
    for (NSNumber *t in tids)
        [tidStr appendFormat:@"0x%02x ", t.unsignedIntValue];
    return [NSString stringWithFormat:
            @"pid=%u: pkts=%lu pusi=%lu scrambled=%lu table_ids=[%@] aligned=%luB",
            pid, (unsigned long)pkts, (unsigned long)pusi, (unsigned long)scrambled,
            tidStr.length ? tidStr : @"none", (unsigned long)aligned.length];
}

+ (uint16_t)pmtPidFromTS:(NSData *)ts programNumber:(uint16_t)progNum {
    NSData *pat = [self bestSectionFromTS:ts pid:0x0000 tableId:0x00];
    if (pat.length < 12) return 0;
    const uint8_t *s = pat.bytes;
    uint16_t sl = ((s[1] & 0x0F) << 8) | s[2];
    NSUInteger end = MIN(pat.length, (NSUInteger)sl + 3);
    if (end < 12) return 0;
    end -= 4;
    for (NSUInteger pos = 8; pos + 4 <= end; pos += 4) {
        uint16_t prog = (uint16_t)((s[pos] << 8) | s[pos + 1]);
        uint16_t pid = (uint16_t)(((s[pos + 2] & 0x1F) << 8) | s[pos + 3]);
        if (prog == progNum) return pid;
    }
    return 0;
}

+ (NSString *)describePMT:(NSData *)pmt {
    if (pmt.length < 12 || ((const uint8_t *)pmt.bytes)[0] != 0x02)
        return @"PMT: (invalid)";
    const uint8_t *p = pmt.bytes;
    uint16_t sl = ((p[1] & 0x0F) << 8) | p[2];
    NSUInteger pmtEnd = MIN(pmt.length, (NSUInteger)sl + 3);
    if (pmtEnd < 12) return @"PMT: (short)";
    pmtEnd -= 4;
    uint16_t progNum = (uint16_t)((p[3] << 8) | p[4]);
    uint16_t pcrPid = (uint16_t)(((p[8] & 0x1F) << 8) | p[9]);
    uint16_t programInfoLen = ((p[10] & 0x0F) << 8) | p[11];
    NSMutableString *s = [NSMutableString stringWithFormat:
                          @"PMT prog=%u PCR=%u info=%u ES:",
                          progNum, pcrPid, programInfoLen];
    NSUInteger i = 12 + programInfoLen;
    int n = 0;
    while (i + 5 <= pmtEnd && n < 24) {
        uint8_t streamType = p[i];
        uint16_t esPid = ((p[i + 1] & 0x1F) << 8) | p[i + 2];
        uint16_t esInfoLen = ((p[i + 3] & 0x0F) << 8) | p[i + 4];
        [s appendFormat:@" [type=0x%02x pid=%u dlen=%u", streamType, esPid, esInfoLen];
        if (esInfoLen > 0 && i + 5 + esInfoLen <= pmtEnd) {
            NSUInteger d = i + 5;
            NSUInteger dEnd = i + 5 + esInfoLen;
            while (d + 2 <= dEnd) {
                uint8_t tag = p[d];
                uint8_t dlen = p[d + 1];
                if (tag == 0x05 && dlen >= 4 && d + 2 + 4 <= dEnd) {
                    const uint8_t *f = p + d + 2;
                    [s appendFormat:@" reg=%c%c%c%c",
                     f[0] > 31 ? f[0] : '.', f[1] > 31 ? f[1] : '.',
                     f[2] > 31 ? f[2] : '.', f[3] > 31 ? f[3] : '.'];
                } else {
                    [s appendFormat:@" tag=0x%02x", tag];
                }
                d += 2 + dlen;
            }
        }
        [s appendString:@"]"];
        i += 5 + esInfoLen;
        n++;
    }
    if (i + 5 <= pmtEnd)
        [s appendString:@" …"];
    return s;
}

+ (BOOL)parsePMT:(NSData *)pmt
        videoPid:(uint16_t *)outV
        audioPid:(uint16_t *)outA
          pcrPid:(uint16_t *)outPcr
 videoStreamType:(uint8_t *)outVideoStreamType {
    if (outV) *outV = 0;
    if (outA) *outA = 0;
    if (outPcr) *outPcr = 0;
    if (outVideoStreamType) *outVideoStreamType = 0;
    if (pmt.length < 12) return NO;
    const uint8_t *p = pmt.bytes;
    if (p[0] != 0x02) return NO;
    uint16_t sl = ((p[1] & 0x0F) << 8) | p[2];
    NSUInteger pmtEnd = MIN(pmt.length, (NSUInteger)sl + 3);
    if (pmtEnd < 12) return NO;
    pmtEnd -= 4;
    uint16_t pcrPid = (uint16_t)(((p[8] & 0x1F) << 8) | p[9]);
    if (outPcr) *outPcr = pcrPid;
    uint16_t programInfoLen = ((p[10] & 0x0F) << 8) | p[11];
    NSUInteger i = 12 + programInfoLen;
    uint16_t fallbackEs = 0;
    uint8_t fallbackType = 0;
    uint16_t video = 0, audio = 0;
    uint8_t videoType = 0;

    while (i + 5 <= pmtEnd) {
        uint8_t streamType = p[i];
        uint16_t esPid = ((p[i + 1] & 0x1F) << 8) | p[i + 2];
        uint16_t esInfoLen = ((p[i + 3] & 0x0F) << 8) | p[i + 4];

        /* Recognized video — include common Chinese HD (AVS+/AVS2/AVS3/H.264/HEVC).
         * Bare 0x80/0x06 alone used to invent bogus vPID via PCR; only accept those
         * with registration / known HD private types. */
        BOOL isVideo = (streamType == 0x01 || streamType == 0x02 ||
                        streamType == 0x1B || streamType == 0x24 ||
                        streamType == 0x42 || streamType == 0x10 ||
                        streamType == 0x1F || streamType == 0x20 ||
                        streamType == 0xD1 || streamType == 0xD2 ||
                        streamType == 0xD3 || streamType == 0xD4 ||
                        streamType == 0xEA || streamType == 0xDB ||
                        streamType == 0x25 || streamType == 0x27 ||
                        streamType == 0x86);
        BOOL isAudio = (streamType == 0x03 || streamType == 0x04 ||
                        streamType == 0x0F || streamType == 0x11 ||
                        streamType == 0x81 || streamType == 0x83 ||
                        streamType == 0x84 || streamType == 0x87 ||
                        streamType == 0x0A || streamType == 0x82 ||
                        streamType == 0xA0 || streamType == 0xA1);

        if (esInfoLen > 0 && i + 5 + esInfoLen <= pmtEnd) {
            NSUInteger d = i + 5;
            NSUInteger dEnd = i + 5 + esInfoLen;
            while (d + 2 <= dEnd) {
                uint8_t tag = p[d];
                uint8_t dlen = p[d + 1];
                if (tag == 0x6A || tag == 0x7A || tag == 0x81 || tag == 0x0A ||
                    tag == 0x7B || tag == 0x7C)
                    isAudio = YES;
                if (tag == 0x28 || tag == 0x2A || tag == 0x1B || tag == 0x38 ||
                    tag == 0x3A)
                    isVideo = YES;
                if (tag == 0x05 && dlen >= 4 && d + 2 + 4 <= dEnd) {
                    const uint8_t *f = p + d + 2;
                    if ((f[0] == 'A' && f[1] == 'V' && f[2] == 'S') ||
                        (f[0] == 'H' && f[1] == 'E' && f[2] == 'V') ||
                        (f[0] == 'A' && f[1] == 'V' && f[2] == 'C') ||
                        (f[0] == 'C' && f[1] == 'A' && f[2] == 'V') ||
                        (f[0] == 'h' && f[1] == 'v' && f[2] == 'c') ||
                        (f[0] == 'a' && f[1] == 'v' && f[2] == 'c'))
                        isVideo = YES;
                    if ((f[0] == 'A' && f[1] == 'C' && f[2] == '-' && f[3] == '3') ||
                        (f[0] == 'D' && f[1] == 'R' && f[2] == 'A') ||
                        (f[0] == 'd' && f[1] == 'r' && f[2] == 'a'))
                        isAudio = YES;
                    /* Private stream_type 0x06/0x80 used for HD video on many DTMB muxes */
                    if ((streamType == 0x06 || streamType == 0x80 || streamType == 0xEA) &&
                        !isAudio)
                        isVideo = YES;
                }
                d += 2 + dlen;
            }
        }

        if (!video && isVideo) {
            video = esPid;
            videoType = streamType;
        }
        if (!audio && isAudio) audio = esPid;
        /* Prefer ES that shares PCR_PID as HD video fallback (common on DTMB). */
        if (!fallbackEs && isVideo == NO && isAudio == NO &&
            streamType != 0x05 && streamType != 0x0B &&
            streamType != 0x0C && streamType != 0x0D &&
            esPid != 0x1FFF && esPid != 0) {
            if (pcrPid != 0 && esPid == pcrPid) {
                fallbackEs = esPid;
                fallbackType = streamType;
            } else if (!fallbackEs) {
                fallbackEs = esPid;
                fallbackType = streamType;
            }
        }

        i += 5 + esInfoLen;
    }

    /* Never invent a video PID for audio-only (radio) services — PCR/data
     * fallback would later make the player latch onto another program's ES. */
    if (!video && fallbackEs && !audio) {
        video = fallbackEs;
        videoType = fallbackType;
    }

    if (outV) *outV = video;
    if (outA) *outA = audio;
    if (outVideoStreamType) *outVideoStreamType = videoType;
    return YES;
}

+ (void)parsePMT:(NSData *)pmt videoPid:(uint16_t *)outV audioPid:(uint16_t *)outA {
    [self parsePMT:pmt videoPid:outV audioPid:outA pcrPid:NULL videoStreamType:NULL];
}

#pragma mark - Public

+ (NSUInteger)rawSyncCount:(NSData *)data offset:(NSUInteger)off limit:(NSUInteger)limit {
    if (!data || off >= data.length) return 0;
    const uint8_t *raw = data.bytes;
    NSUInteger end = MIN(data.length, off + limit);
    NSUInteger c47 = 0;
    for (NSUInteger i = off; i < end; i++)
        if (raw[i] == 0x47) c47++;
    return c47;
}

+ (int)mpegTSQuality:(NSData *)data {
    if (data.length < 188 * 16) return 0;

    /* Check several 64KB windows — post-tune noise often fills the head. */
    NSUInteger bestRaw = 0;
    NSUInteger win = 64 * 1024;
    for (NSUInteger off = 0; off + win / 2 <= data.length; off += win / 2) {
        NSUInteger c = [self rawSyncCount:data offset:off limit:win];
        if (c > bestRaw) bestRaw = c;
        if (off > 2 * 1024 * 1024) break;
    }
    /* Random ≈256/64KB; real TS ≫320. */
    BOOL rawLooksLive = (bestRaw >= 320);

    NSData *aligned = [self resyncTSData:data];
    if (aligned.length < 188 * 8)
        return rawLooksLive ? 1 : 0;

    const uint8_t *b = aligned.bytes;
    NSUInteger pkts = 0, hits = 0, pid0 = 0;
    NSUInteger lim = MIN(aligned.length, (NSUInteger)256 * 1024);
    for (NSUInteger off = 0; off + 188 <= lim; off += 188) {
        pkts++;
        if (b[off] != 0x47) continue;
        hits++;
        uint16_t pid = (uint16_t)(((b[off + 1] & 0x1F) << 8) | b[off + 2]);
        if (pid == 0) pid0++;
    }
    if (pkts == 0) return rawLooksLive ? 1 : 0;
    if (pid0 > 0 || hits * 100 >= pkts * 50)
        return 2;
    if (hits * 100 >= pkts * 20 || rawLooksLive)
        return 1;
    return 0;
}

+ (BOOL)isLikelyMPEGTS:(NSData *)data {
    return [self mpegTSQuality:data] >= 1;
}

+ (NSString *)diagnoseTSData:(NSData *)data {
    NSData *aligned = [self resyncTSData:data];
    NSUInteger packets = aligned.length / 188;
    NSUInteger pid0 = 0, pid0Pusi = 0, tei = 0, scrambled = 0, syncHits = 0;
    if (aligned.length >= 188) {
        const uint8_t *b = aligned.bytes;
        for (NSUInteger off = 0; off + 188 <= aligned.length; off += 188) {
            if (b[off] == 0x47) syncHits++;
            else continue;
            if (b[off + 1] & 0x80) tei++;
            if ((b[off + 3] >> 6) & 0x3) scrambled++;
            uint16_t pid = ((b[off + 1] & 0x1F) << 8) | b[off + 2];
            if (pid == 0) {
                pid0++;
                if (b[off + 1] & 0x40) pid0Pusi++;
            }
        }
    }
    NSArray<NSData *> *patSecs = [self sectionsFromTS:data pid:0x0000
                                      expectedTableId:0x00 requireCRC:YES];
    NSUInteger patPrograms = 0;
    NSMutableSet<NSNumber *> *patSidSet = [NSMutableSet set];
    for (NSData *pat in patSecs) {
        if (pat.length < 8) continue;
        const uint8_t *s = pat.bytes;
        uint16_t sl = ((s[1] & 0x0F) << 8) | s[2];
        NSUInteger end = MIN(pat.length, (NSUInteger)sl + 3);
        if (end < 12) continue;
        end -= 4;
        for (NSUInteger pos = 8; pos + 4 <= end; pos += 4) {
            uint16_t prog = (uint16_t)((s[pos] << 8) | s[pos + 1]);
            if (prog != 0) [patSidSet addObject:@(prog)];
        }
    }
    patPrograms = patSidSet.count;
    NSDictionary *names = [self serviceNamesFromSDT:data];
    if (data.length >= 188 && aligned.length == 0) {
        const uint8_t *b = data.bytes;
        NSUInteger c47 = 0;
        NSUInteger lim = MIN(data.length, (NSUInteger)64 * 1024);
        for (NSUInteger i = 0; i < lim; i++)
            if (b[i] == 0x47) c47++;
        /* ~256 expected if random; ~340 if real TS in 64KB */
        NSString *hint = (c47 < 400)
            ? @"疑似噪声/无有效TS"
            : @"同步失败";
        return [NSString stringWithFormat:
                @"raw=%luB aligned=0B (%@) 0x47@64KB=%lu PAT=no",
                (unsigned long)data.length, hint, (unsigned long)c47];
    }
    return [NSString stringWithFormat:
            @"raw=%luB aligned=%luB pkts=%lu sync=%lu/%lu pid0=%lu/%luPUSI TEI=%lu scr=%lu "
            @"PAT=%@/%lusec programs=%lu SDT=%lu",
            (unsigned long)data.length, (unsigned long)aligned.length, (unsigned long)packets,
            (unsigned long)syncHits, (unsigned long)packets,
            (unsigned long)pid0, (unsigned long)pid0Pusi,
            (unsigned long)tei, (unsigned long)scrambled,
            patSecs.count ? @"yes" : @"no", (unsigned long)patSecs.count,
            (unsigned long)patPrograms, (unsigned long)names.count];
}

+ (NSArray<Channel *> *)channelsFromTSData:(NSData *)data
                               frequencyHz:(uint32_t)freqHz
                              bandwidthHz:(uint32_t)bwHz
                           signalStrength:(uint16_t)strength
                                      snr:(uint16_t)snr {
    NSMutableArray<Channel *> *result = [NSMutableArray array];
    if (data.length < 188) return result;
    /* Refuse to invent programs from demod noise (HK DVB-T false lock, etc.) */
    if (![self isLikelyMPEGTS:data]) return result;

    NSDictionary<NSNumber *, NSDictionary *> *sdtInfo = [self serviceInfoFromSDT:data];

    /* --- PAT (table_id 0x00, PID 0): merge ALL section_numbers (HD muxes often split) --- */
    NSArray<NSData *> *patSecs = [self sectionsFromTS:data pid:0x0000
                                      expectedTableId:0x00 requireCRC:YES];
    NSMutableArray<NSDictionary *> *programs = [NSMutableArray array];
    NSMutableSet<NSNumber *> *patSids = [NSMutableSet set];

    for (NSData *pat in patSecs) {
        if (pat.length < 8) continue;
        const uint8_t *s = pat.bytes;
        uint16_t sectionLength = ((s[1] & 0x0F) << 8) | s[2];
        NSUInteger end = MIN(pat.length, (NSUInteger)sectionLength + 3);
        if (end < 12) continue;
        end -= 4;
        NSUInteger pos = 8;
        while (pos + 4 <= end) {
            uint16_t programNumber = (uint16_t)((s[pos] << 8) | s[pos + 1]);
            uint16_t pmtPid = (uint16_t)(((s[pos + 2] & 0x1F) << 8) | s[pos + 3]);
            pos += 4;
            if (programNumber == 0) continue; /* NIT */
            if (pmtPid == 0 || pmtPid == 0x1FFF) continue;
            if ([patSids containsObject:@(programNumber)]) continue;
            [patSids addObject:@(programNumber)];
            [programs addObject:@{@"sid": @(programNumber), @"pmt": @(pmtPid)}];
        }
    }

    /* Fallback: CRC-valid PMT only (never accept video PES as PMT). */
    if (programs.count == 0) {
        NSData *aligned = [self resyncTSData:data];
        const uint8_t *bytes = aligned.bytes;
        NSUInteger len = aligned.length;
        NSMutableSet<NSNumber *> *candidatePids = [NSMutableSet set];
        for (NSUInteger off = 0; off + 188 <= len; off += 188) {
            if (bytes[off] != 0x47) continue;
            if (bytes[off + 1] & 0x80) continue; /* TEI */
            uint16_t packetPid = ((bytes[off + 1] & 0x1F) << 8) | bytes[off + 2];
            if (packetPid == 0 || packetPid == 0x1FFF || packetPid == 0x11) continue;
            BOOL pusi = (bytes[off + 1] & 0x40) != 0;
            if (!pusi) continue;
            [candidatePids addObject:@(packetPid)];
        }
        for (NSNumber *pidNum in candidatePids) {
            uint16_t pid = pidNum.unsignedShortValue;
            NSArray<NSData *> *pmts = [self sectionsFromTS:data pid:pid
                                          expectedTableId:0x02 requireCRC:YES];
            for (NSData *pmt in pmts) {
                if (pmt.length < 12) continue;
                const uint8_t *p = pmt.bytes;
                /* Reject PES start codes mistaken for table_id packing */
                if (p[0] != 0x02) continue;
                uint16_t sid = (uint16_t)((p[3] << 8) | p[4]);
                if (sid == 0) continue;
                uint16_t v = 0, a = 0;
                [self parsePMT:pmt videoPid:&v audioPid:&a];
                /* Require at least one ES so video PIDs (e.g. 513) aren't invents */
                if (v == 0 && a == 0) continue;
                [programs addObject:@{@"sid": @(sid), @"pmt": @(pid)}];
                break;
            }
        }
    }

    int index = 1;
    NSMutableSet<NSNumber *> *seenSid = [NSMutableSet set];
    for (NSDictionary *prog in programs) {
        uint16_t sid = (uint16_t)[prog[@"sid"] unsignedIntValue];
        uint16_t pmtPid = (uint16_t)[prog[@"pmt"] unsignedIntValue];
        if ([seenSid containsObject:@(sid)]) continue;
        [seenSid addObject:@(sid)];

        uint16_t videoPid = 0, audioPid = 0;
        NSData *pmt = [self bestSectionFromTS:data pid:pmtPid tableId:0x02];
        if (pmt)
            [self parsePMT:pmt videoPid:&videoPid audioPid:&audioPid];

        NSDictionary *sdt = sdtInfo[@(sid)];
        uint8_t serviceType = (uint8_t)[sdt[@"type"] unsignedIntValue];
        NSString *name = sdt[@"name"];
        BOOL radio = (videoPid == 0 && audioPid > 0) ||
                     [self sdtServiceTypeIsRadio:serviceType];
        if (name.length == 0) {
            name = radio
                ? [NSString stringWithFormat:@"广播 %d (SID %u)", index, sid]
                : [NSString stringWithFormat:@"节目 %d (SID %u)", index, sid];
        }

        Channel *c = [[Channel alloc] initWithFrequencyHz:freqHz name:name];
        c.bandwidthHz = bwHz;
        c.serviceId = sid;
        c.pmtPid = pmtPid;
        c.videoPid = videoPid;
        c.audioPid = audioPid;
        /* Audio-only ⇒ force radio type even when SDT wrongly says TV (CNR etc.). */
        c.serviceType = radio ? (serviceType == 0 ? (uint8_t)0x02 : serviceType) : serviceType;
        if (radio && ![self sdtServiceTypeIsRadio:c.serviceType])
            c.serviceType = 0x02;
        c.signalStrength = strength;
        c.snr = snr;
        c.locked = YES;
        [result addObject:c];
        index++;
    }

    /* FFmpeg mpegts is more robust when our PAT assembly misses PID0 under resync */
    BOOL hasES = NO;
    for (Channel *c in result) {
        if (c.videoPid > 0 || c.audioPid > 0) { hasES = YES; break; }
    }
    if (result.count == 0 || !hasES) {
        NSArray<Channel *> *viaFF =
            [self channelsFromTSDataViaFFmpeg:data
                                 frequencyHz:freqHz
                                bandwidthHz:bwHz
                             signalStrength:strength
                                        snr:snr];
        if (viaFF.count > result.count)
            return viaFF;
        if (result.count == 0 && viaFF.count > 0)
            return viaFF;
    }

    /* Fill missing SDT fields; never let SDT "TV" override audio-only radio. */
    if (sdtInfo.count > 0) {
        for (Channel *c in result) {
            NSDictionary *sdt = sdtInfo[@(c.serviceId)];
            if (!sdt) continue;
            uint8_t t = (uint8_t)[sdt[@"type"] unsignedIntValue];
            if (c.videoPid == 0 && c.audioPid > 0) {
                if (![self sdtServiceTypeIsRadio:c.serviceType])
                    c.serviceType = 0x02;
            } else if (t > 0 && c.serviceType == 0) {
                c.serviceType = t;
            }
            NSString *n = sdt[@"name"];
            if (n.length > 0 && ([c.name hasPrefix:@"节目 "] || [c.name hasPrefix:@"广播 "]))
                c.name = n;
        }
    }

    return result;
}

#pragma mark - FFmpeg-assisted program list

typedef struct {
    const uint8_t *data;
    int64_t size;
    int64_t pos;
} TSPATMemBuf;

static int tspat_mem_read(void *opaque, uint8_t *buf, int buf_size) {
    TSPATMemBuf *m = (TSPATMemBuf *)opaque;
    int64_t left = m->size - m->pos;
    if (left <= 0) return AVERROR_EOF;
    int n = (int)((left < (int64_t)buf_size) ? left : (int64_t)buf_size);
    memcpy(buf, m->data + m->pos, (size_t)n);
    m->pos += n;
    return n;
}

static int64_t tspat_mem_seek(void *opaque, int64_t offset, int whence) {
    TSPATMemBuf *m = (TSPATMemBuf *)opaque;
    if (whence == AVSEEK_SIZE)
        return m->size;
    int64_t neu = m->pos;
    if (whence == SEEK_SET) neu = offset;
    else if (whence == SEEK_CUR) neu = m->pos + offset;
    else if (whence == SEEK_END) neu = m->size + offset;
    else return AVERROR(EINVAL);
    if (neu < 0 || neu > m->size) return AVERROR(EINVAL);
    m->pos = neu;
    return neu;
}

+ (NSArray<Channel *> *)channelsFromTSDataViaFFmpeg:(NSData *)data
                                        frequencyHz:(uint32_t)freqHz
                                       bandwidthHz:(uint32_t)bwHz
                                    signalStrength:(uint16_t)strength
                                               snr:(uint16_t)snr {
    NSMutableArray<Channel *> *result = [NSMutableArray array];
    if (data.length < 188 * 32) return result;

    NSData *aligned = [self resyncTSData:data];
    if (aligned.length < 188 * 32)
        aligned = data;

    TSPATMemBuf mem = { aligned.bytes, (int64_t)aligned.length, 0 };
    unsigned char *iobuf = av_malloc(32768);
    if (!iobuf) return result;

    AVIOContext *avio = avio_alloc_context(iobuf, 32768, 0, &mem,
                                           tspat_mem_read, NULL, tspat_mem_seek);
    if (!avio) {
        av_free(iobuf);
        return result;
    }

    AVFormatContext *fmt = avformat_alloc_context();
    if (!fmt) {
        av_freep(&avio->buffer);
        avio_context_free(&avio);
        return result;
    }
    fmt->pb = avio;

    const AVInputFormat *mpegts = av_find_input_format("mpegts");
    AVDictionary *opts = NULL;
    av_dict_set(&opts, "scan_all_pmts", "1", 0);
    /* Longer analyse so SDT service_name metadata is filled when present */
    av_dict_set(&opts, "probesize", "2500000", 0);
    av_dict_set(&opts, "analyzeduration", "4000000", 0);

    int ret = avformat_open_input(&fmt, "dtv://scan", mpegts, &opts);
    av_dict_free(&opts);
    if (ret < 0) {
        fmt->pb = NULL;
        avformat_free_context(fmt);
        av_freep(&avio->buffer);
        avio_context_free(&avio);
        return result;
    }

    avformat_find_stream_info(fmt, NULL);

    NSDictionary<NSNumber *, NSDictionary *> *sdtInfo = [self serviceInfoFromSDT:aligned];
    int index = 1;
    NSMutableSet<NSNumber *> *seen = [NSMutableSet set];

    for (unsigned p = 0; p < fmt->nb_programs; p++) {
        AVProgram *prog = fmt->programs[p];
        if (!prog) continue;
        uint16_t sid = (uint16_t)prog->program_num;
        if (sid == 0 || [seen containsObject:@(sid)]) continue;

        uint16_t videoPid = 0, audioPid = 0, pmtPid = 0;
        if (prog->pmt_pid > 0 && prog->pmt_pid < 0x1FFF)
            pmtPid = (uint16_t)prog->pmt_pid;

        for (unsigned i = 0; i < prog->nb_stream_indexes; i++) {
            unsigned si = prog->stream_index[i];
            if (si >= fmt->nb_streams) continue;
            AVStream *st = fmt->streams[si];
            if (!st || !st->codecpar) continue;
            int pid = st->id & 0x1FFF;
            if (pid <= 0 || pid >= 0x1FFF) continue;
            enum AVMediaType t = st->codecpar->codec_type;
            enum AVCodecID cid = st->codecpar->codec_id;
            BOOL looksVideo = (t == AVMEDIA_TYPE_VIDEO) ||
                (cid == AV_CODEC_ID_H264 || cid == AV_CODEC_ID_HEVC ||
                 cid == AV_CODEC_ID_CAVS || cid == AV_CODEC_ID_MPEG2VIDEO ||
                 cid == AV_CODEC_ID_MPEG4);
            BOOL looksAudio = (t == AVMEDIA_TYPE_AUDIO);
            if (looksVideo && videoPid == 0)
                videoPid = (uint16_t)pid;
            else if (looksAudio && audioPid == 0)
                audioPid = (uint16_t)pid;
        }
        /* HD muxes often leave FFmpeg codec_type=DATA — fill from our PMT parse. */
        if ((videoPid == 0 || audioPid == 0) && pmtPid > 0) {
            NSData *pmt = [self pmtSectionFromTS:aligned pmtPid:pmtPid];
            if (pmt) {
                uint16_t v = 0, a = 0;
                [self parsePMT:pmt videoPid:&v audioPid:&a];
                if (videoPid == 0 && v > 0) videoPid = v;
                if (audioPid == 0 && a > 0) audioPid = a;
            }
        }
        /* Keep PAT/PMT-listed HD services even before ES PIDs resolve */
        if (videoPid == 0 && audioPid == 0 && pmtPid == 0)
            continue;

        [seen addObject:@(sid)];
        NSDictionary *sdt = sdtInfo[@(sid)];
        uint8_t serviceType = (uint8_t)[sdt[@"type"] unsignedIntValue];
        NSString *name = sdt[@"name"];
        if (name.length == 0 && prog->metadata) {
            AVDictionaryEntry *e =
                av_dict_get(prog->metadata, "service_name", NULL, 0);
            if (!e)
                e = av_dict_get(prog->metadata, "SERVICE_NAME", NULL, 0);
            if (e && e->value && e->value[0])
                name = @(e->value);
        }
        BOOL radio = (videoPid == 0 && audioPid > 0) ||
                     [self sdtServiceTypeIsRadio:serviceType];
        if (name.length == 0) {
            name = radio
                ? [NSString stringWithFormat:@"广播 %d (SID %u)", index, sid]
                : [NSString stringWithFormat:@"节目 %d (SID %u)", index, sid];
        }

        Channel *c = [[Channel alloc] initWithFrequencyHz:freqHz name:name];
        c.bandwidthHz = bwHz;
        c.serviceId = sid;
        c.pmtPid = pmtPid;
        c.videoPid = videoPid;
        c.audioPid = audioPid;
        c.serviceType = serviceType;
        if (radio && ![self sdtServiceTypeIsRadio:c.serviceType])
            c.serviceType = 0x02;
        c.signalStrength = strength;
        c.snr = snr;
        c.locked = YES;
        [result addObject:c];
        index++;
    }

    avformat_close_input(&fmt);
    return result;
}

@end
