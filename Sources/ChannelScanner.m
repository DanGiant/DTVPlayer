#import "ChannelScanner.h"
#import "TSPATParser.h"
#import "TSPlayer.h"
#import <unistd.h>

@interface ChannelScanner ()
@property (nonatomic, strong) DeviceManager *deviceManager;
@property (nonatomic, assign, readwrite, getter=isScanning) BOOL scanning;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) BOOL stopRequested;
@end

@implementation ChannelScanner

- (instancetype)initWithDeviceManager:(DeviceManager *)deviceManager {
    self = [super init];
    if (self) {
        _deviceManager = deviceManager;
        _queue = dispatch_queue_create("com.dcdtv.scanner", DISPATCH_QUEUE_SERIAL);
        _previewDuration = 3.0;
        _previewDuringScan = YES;
    }
    return self;
}

- (NSArray<NSNumber *> *)loadFrequencies:(uint32_t *)outBw {
    *outBw = 8000000;
    NSString *path = [[NSBundle mainBundle] pathForResource:@"Frequencies" ofType:@"json"];
    if (!path) {
        path = [[NSBundle mainBundle].resourcePath stringByAppendingPathComponent:@"Frequencies.json"];
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return @[];
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (json[@"bandwidth_hz"]) *outBw = [json[@"bandwidth_hz"] unsignedIntValue];
    NSArray *raw = json[@"frequencies_hz"] ?: @[];
    /* Always ascending full-band order (474→858); never prioritize saved muxes. */
    return [raw sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        return [a compare:b];
    }];
}

- (void)flushTSBuffer {
    uint8_t sink[8192];
    for (int i = 0; i < 8; i++) {
        int n = [self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:50];
        if (n <= 0) break;
    }
}

/// Capture aligned TS until we have enough data or timeout. Retries grow the buffer.
/// HD muxes need more bytes/time: PAT/PMT are sparse relative to video bitrate.
- (NSData *)captureTSForParse:(NSUInteger)minBytes
                     maxBytes:(NSUInteger)maxBytes
                    maxRounds:(int)maxRounds
                 requireESPid:(BOOL)requireES {
    NSMutableData *tsCache = [NSMutableData dataWithCapacity:maxBytes];
    uint8_t buf[8192];
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + (requireES ? 12.0 : 8.0);
    CFAbsoluteTime lastProbe = 0;

    for (int round = 0; round < maxRounds && !self.stopRequested; round++) {
        while (!self.stopRequested &&
               tsCache.length < maxBytes &&
               CFAbsoluteTimeGetCurrent() < deadline) {
            int n = [self.deviceManager readTS:buf length:sizeof(buf) timeoutMs:500];
            if (n > 0) {
                [tsCache appendBytes:buf length:(NSUInteger)n];
            } else if (tsCache.length >= minBytes) {
                break;
            }
            /* Probe at most ~4 Hz — HD buffers are large and parse is not free. */
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (tsCache.length >= minBytes && (now - lastProbe) >= 0.25) {
                lastProbe = now;
                NSArray<Channel *> *probe = [TSPATParser channelsFromTSData:tsCache
                                                               frequencyHz:0
                                                              bandwidthHz:8000000
                                                           signalStrength:0
                                                                      snr:0];
                BOOL hasES = NO;
                BOOL hasSid = probe.count > 0;
                for (Channel *c in probe) {
                    if (c.videoPid > 0 || c.audioPid > 0) { hasES = YES; break; }
                }
                if (hasES)
                    return [tsCache copy];
                /* Enough for a PAT listing when caller allows PAT-only */
                if (!requireES && hasSid && tsCache.length >= minBytes * 2)
                    return [tsCache copy];
            }
        }
        if (tsCache.length >= minBytes) {
            NSArray<Channel *> *probe = [TSPATParser channelsFromTSData:tsCache
                                                           frequencyHz:0
                                                          bandwidthHz:8000000
                                                       signalStrength:0
                                                                  snr:0];
            BOOL hasES = NO;
            for (Channel *c in probe) {
                if (c.videoPid > 0 || c.audioPid > 0) { hasES = YES; break; }
            }
            if (hasES)
                return [tsCache copy];
            if (!requireES && probe.count > 0)
                return [tsCache copy];
        }
        /* Wait a bit and keep appending */
        usleep(200000);
        deadline = CFAbsoluteTimeGetCurrent() + (requireES ? 6.0 : 4.0);
    }
    return [tsCache copy];
}

- (void)previewChannels:(NSArray<Channel *> *)chs
            frequencyHz:(uint32_t)freq
               progress:(double)progress {
    if (!self.previewDuringScan || self.previewDuration <= 0 || !self.previewPlayer)
        return;
    if (chs.count == 0) return;

    /* At most one short preview per mux — previewing every service made the
     * scan appear stuck on the first locked frequency (e.g. 554 MHz). */
    Channel *pick = nil;
    for (Channel *ch in chs) {
        if (ch.videoPid > 0 || ch.audioPid > 0) { pick = ch; break; }
    }
    if (!pick) return;
    if (self.stopRequested) return;

    dispatch_sync(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(scanner:willPreviewChannel:)]) {
            [self.delegate scanner:self willPreviewChannel:pick];
        }
        [self.delegate scanner:self didUpdateProgress:progress frequencyHz:freq
                        status:[NSString stringWithFormat:@"预览 %@ …", pick.name ?: @"节目"]
                        locked:YES strength:pick.signalStrength snr:pick.snr];
    });

    NSTimeInterval dur = MIN(self.previewDuration, 1.5);
    [self.previewPlayer previewChannel:pick duration:dur alreadyTuned:YES];
}

- (void)startScan {
    if (self.scanning) return;
    self.scanning = YES;
    self.stopRequested = NO;

    dispatch_async(self.queue, ^{
        NSError *err = nil;
        if (![self.deviceManager ensureReady:&err]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.scanning = NO;
                [self.delegate scanner:self didFail:err ?: [NSError errorWithDomain:@"DTVPlayer" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"设备未就绪"}]];
            });
            return;
        }

        uint32_t bw = 8000000;
        NSArray<NSNumber *> *freqs = [self loadFrequencies:&bw];
        NSMutableArray<FrequencyMux *> *foundMuxes = [NSMutableArray array];
        NSUInteger total = freqs.count;
        if (total == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.scanning = NO;
                [self.delegate scanner:self didFail:[NSError errorWithDomain:@"DTVPlayer" code:-2 userInfo:@{NSLocalizedDescriptionKey:@"频点表为空"}]];
            });
            return;
        }

        uint32_t firstHz = [freqs.firstObject unsignedIntValue];
        uint32_t lastHz = [freqs.lastObject unsignedIntValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.delegate scanner:self didUpdateProgress:0 frequencyHz:firstHz
                            status:[NSString stringWithFormat:
                                    @"全频带 %.0f–%.0f MHz，共 %lu 点，自 %.0f 起",
                                    firstHz / 1e6, lastHz / 1e6,
                                    (unsigned long)total, firstHz / 1e6]
                            locked:NO strength:0 snr:0];
        });

        for (NSUInteger i = 0; i < total; i++) {
            if (self.stopRequested) break;
            uint32_t freq = [freqs[i] unsignedIntValue];
            double progress = (double)i / (double)total;

            dispatch_async(dispatch_get_main_queue(), ^{
                [self.delegate scanner:self didUpdateProgress:progress frequencyHz:freq
                                status:[NSString stringWithFormat:
                                        @"调谐中…（%lu/%lu）",
                                        (unsigned long)(i + 1), (unsigned long)total]
                                locked:NO strength:0 snr:0];
            });

            int trc = [self.deviceManager tuneFrequencyHz:freq bandwidthHz:bw];
            BOOL locked = NO;
            uint16_t strength = 0, snr = 0;
            dcdtv330_status st = {0};

            if (trc == 0) {
                /* tune() already waited for CA lock + TS probe; confirm status */
                for (int t = 0; t < 15; t++) {
                    if (self.stopRequested) break;
                    if ([self.deviceManager readStatus:&st]) {
                        strength = st.strength;
                        snr = st.snr;
                        if (st.lock) { locked = YES; break; }
                    }
                    usleep(50000);
                }
                /* Even if status bit flickers, trust successful tune() TS probe */
                if (!locked) locked = YES;
            }

            NSString *status = locked ? @"已锁定，采集 TS / 解析节目…" : @"未锁定";
            double doneProgress = (double)(i + 1) / (double)total;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.delegate scanner:self didUpdateProgress:doneProgress
                           frequencyHz:freq status:status locked:locked
                              strength:strength snr:snr];
            });

            if (!locked) continue;
            if (self.stopRequested) break;

            /* Settle after lock — first TS after tune is often unsynced garbage.
             * HD muxes need a longer settle; CA lock ≠ PSI ready. */
            usleep(700000);
            /* Re-read RF after AGC settles — immediate post-tune strength is often 0. */
            if ([self.deviceManager readStatus:&st]) {
                strength = st.strength;
                snr = st.snr;
                if (st.lock) locked = YES;
            }
            [self flushTSBuffer];

            NSData *tsCache = [self captureTSForParse:768 * 1024
                                             maxBytes:4 * 1024 * 1024
                                            maxRounds:8
                                         requireESPid:YES];
            if (self.stopRequested) break;

            /* Final RF sample for the mux/channel list (after TS flowing). */
            if ([self.deviceManager readStatus:&st]) {
                if (st.strength > strength) strength = st.strength;
                if (st.snr > snr) snr = st.snr;
                if (st.lock) locked = YES;
            }

            BOOL likelyTS = [TSPATParser isLikelyMPEGTS:tsCache];
            NSArray<Channel *> *services = likelyTS
                ? [TSPATParser channelsFromTSData:tsCache
                                      frequencyHz:freq
                                     bandwidthHz:bw
                                  signalStrength:strength
                                             snr:snr]
                : @[];

            BOOL (^anyES)(NSArray<Channel *> *) = ^BOOL(NSArray<Channel *> *chs) {
                for (Channel *c in chs) {
                    if (c.videoPid > 0 || c.audioPid > 0) return YES;
                }
                return NO;
            };
            BOOL (^anyPmt)(NSArray<Channel *> *) = ^BOOL(NSArray<Channel *> *chs) {
                for (Channel *c in chs) {
                    if (c.serviceId > 0 && c.pmtPid > 0) return YES;
                }
                return NO;
            };

            /*
             * HD second chance: empty list, PAT without ES (sparse PMT on high-bitrate
             * mux), or high SNR but first capture looked like noise.
             */
            BOOL retryCapture = (!self.stopRequested &&
                                 (likelyTS || snr >= 10000) &&
                                 (services.count == 0 || !anyES(services)));
            if (retryCapture) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self.delegate scanner:self didUpdateProgress:doneProgress
                               frequencyHz:freq
                                    status:anyPmt(services)
                                        ? @"高清/PMT 未齐，加长采集…"
                                        : (likelyTS ? @"节目表未齐，加长采集…" : @"信号尚可，再次采流…")
                                    locked:YES strength:strength snr:snr];
                });
                usleep(500000);
                [self flushTSBuffer];
                NSData *more = [self captureTSForParse:1536 * 1024
                                              maxBytes:6 * 1024 * 1024
                                             maxRounds:10
                                          requireESPid:YES];
                if (more.length >= 192 * 1024) {
                    NSMutableData *merged = [NSMutableData dataWithData:more];
                    if (tsCache.length && tsCache.length < 2 * 1024 * 1024)
                        [merged appendData:tsCache];
                    tsCache = merged;
                } else {
                    NSMutableData *merged = [tsCache mutableCopy] ?: [NSMutableData data];
                    if (more.length) [merged appendData:more];
                    tsCache = merged;
                }
                likelyTS = [TSPATParser isLikelyMPEGTS:tsCache];
                services = likelyTS
                    ? [TSPATParser channelsFromTSData:tsCache
                                          frequencyHz:freq
                                         bandwidthHz:bw
                                      signalStrength:strength
                                             snr:snr]
                    : @[];
            }

            /* Third chance: still PAT-only — accept listing without ES rather than
             * discarding the whole HD frequency (playback re-parses PMT). */
            if (!self.stopRequested && likelyTS &&
                services.count > 0 && !anyES(services) && anyPmt(services)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self.delegate scanner:self didUpdateProgress:doneProgress
                               frequencyHz:freq
                                    status:@"已有 PAT，最后加采 PMT…"
                                    locked:YES strength:strength snr:snr];
                });
                usleep(400000);
                [self flushTSBuffer];
                NSData *more = [self captureTSForParse:2 * 1024 * 1024
                                              maxBytes:8 * 1024 * 1024
                                             maxRounds:8
                                          requireESPid:YES];
                if (more.length > 0) {
                    NSMutableData *merged = [tsCache mutableCopy] ?: [NSMutableData data];
                    [merged appendData:more];
                    tsCache = merged;
                    services = [TSPATParser channelsFromTSData:tsCache
                                                   frequencyHz:freq
                                                  bandwidthHz:bw
                                               signalStrength:strength
                                                          snr:snr];
                }
            }

            /* Drop invents with neither ES nor a real PMT pointer */
            if (services.count > 0 && !anyES(services) && !anyPmt(services))
                services = @[];

            NSString *diag = [TSPATParser diagnoseTSData:tsCache];
            NSString *parseStatus;
            if (services.count > 0) {
                NSUInteger withES = 0;
                for (Channel *c in services)
                    if (c.videoPid > 0 || c.audioPid > 0) withES++;
                if (withES == services.count) {
                    parseStatus = [NSString stringWithFormat:@"解析到 %lu 个节目",
                                   (unsigned long)services.count];
                } else {
                    parseStatus = [NSString stringWithFormat:
                                   @"解析到 %lu 个节目（%lu 路已定位音视频）",
                                   (unsigned long)services.count, (unsigned long)withES];
                }
            } else if (!likelyTS) {
                parseStatus = @"锁定但无有效MPEG-TS";
            } else {
                parseStatus = @"锁定但未解析到节目";
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.delegate scanner:self didUpdateProgress:doneProgress
                           frequencyHz:freq
                                status:[NSString stringWithFormat:@"%@ (%@)", parseStatus, diag]
                                locked:YES strength:strength snr:snr];
            });

            /* Only keep muxes that have real services — empty false-locks clutter the list */
            if (services.count == 0)
                continue;

            FrequencyMux *mux = [[FrequencyMux alloc] initWithFrequencyHz:freq
                                                             bandwidthHz:bw
                                                                channels:services
                                                          signalStrength:strength
                                                                     snr:snr
                                                                  locked:YES];
            [foundMuxes addObject:mux];

            FrequencyMux *muxCopy = [mux copy];
            dispatch_sync(dispatch_get_main_queue(), ^{
                [self.delegate scanner:self didFindMux:muxCopy];
            });

            if (!self.stopRequested) {
                [self previewChannels:services frequencyHz:freq progress:doneProgress];
            }
        }

        NSArray *all = [foundMuxes copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.scanning = NO;
            [self.delegate scannerDidFinish:self muxes:all];
        });
    });
}

- (void)stopScan {
    self.stopRequested = YES;
    [self.previewPlayer requestStop];
}

@end
