#import "ChannelScanner.h"
#import "TSPATParser.h"
#import "TSPlayer.h"
#import <unistd.h>

@interface ChannelScanner ()
@property (nonatomic, strong) DeviceManager *deviceManager;
@property (nonatomic, assign, readwrite, getter=isScanning) BOOL scanning;
@property (nonatomic, assign, readwrite, getter=isSingleFrequencyScan) BOOL singleFrequencyScan;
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

/** Drain more aggressively after retune / false-lock recovery. */
- (void)flushTSBufferDeep {
    uint8_t sink[16384];
    for (int i = 0; i < 24; i++) {
        int n = [self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:40];
        if (n <= 0 && i > 4) break;
    }
}

/**
 * Capture TS for PAT/PMT parse.
 * - Early-out when programs (and ES if required) appear
 * - Discard pure-noise prefixes instead of growing a useless multi-MB buffer
 * - Keep a rolling recent window once quality appears
 */
- (NSData *)captureTSForParse:(NSUInteger)minBytes
                     maxBytes:(NSUInteger)maxBytes
                    maxRounds:(int)maxRounds
                 requireESPid:(BOOL)requireES {
    NSMutableData *tsCache = [NSMutableData dataWithCapacity:MIN(maxBytes, (NSUInteger)2 * 1024 * 1024)];
    uint8_t buf[16384];
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + (requireES ? 10.0 : 7.0);
    CFAbsoluteTime lastProbe = 0;
    CFAbsoluteTime lastQuality = 0;
    int noiseResets = 0;
    NSData *bestSoFar = nil;
    int bestQuality = 0;

    for (int round = 0; round < maxRounds && !self.stopRequested; round++) {
        while (!self.stopRequested &&
               tsCache.length < maxBytes &&
               CFAbsoluteTimeGetCurrent() < deadline) {
            int n = [self.deviceManager readTS:buf length:sizeof(buf) timeoutMs:400];
            if (n > 0) {
                [tsCache appendBytes:buf length:(NSUInteger)n];
            } else if (tsCache.length >= minBytes) {
                break;
            }

            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            /* Cheap quality gate ~3 Hz — drop demod noise before it fills maxBytes. */
            if (tsCache.length >= 192 * 1024 && (now - lastQuality) >= 0.30) {
                lastQuality = now;
                int q = [TSPATParser mpegTSQuality:tsCache];
                if (q > bestQuality) {
                    bestQuality = q;
                    bestSoFar = [tsCache copy];
                }
                if (q == 0 && tsCache.length >= 384 * 1024) {
                    noiseResets++;
                    [tsCache setLength:0];
                    usleep(250000);
                    [self flushTSBuffer];
                    if (noiseResets >= 4 && !requireES)
                        break; /* give up this round — still noise */
                    continue;
                }
                /* Cap growth: keep last ~3 MB once we have some sync */
                if (q >= 1 && tsCache.length > 3 * 1024 * 1024) {
                    NSUInteger keep = 2 * 1024 * 1024;
                    NSData *tail = [tsCache subdataWithRange:NSMakeRange(tsCache.length - keep, keep)];
                    [tsCache setData:tail];
                }
            }

            if (tsCache.length >= minBytes && (now - lastProbe) >= 0.35) {
                lastProbe = now;
                if ([TSPATParser mpegTSQuality:tsCache] < 1)
                    continue;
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
        }

        if (tsCache.length >= minBytes && [TSPATParser mpegTSQuality:tsCache] >= 1) {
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
            if (probe.count == 0 && bestQuality >= 1)
                bestSoFar = [tsCache copy];
        }

        usleep(200000);
        deadline = CFAbsoluteTimeGetCurrent() + (requireES ? 5.0 : 3.5);
        /* Next round: prefer a clean slate if we only saw noise */
        if ([TSPATParser mpegTSQuality:tsCache] == 0)
            [tsCache setLength:0];
    }

    if (tsCache.length > 0 && [TSPATParser mpegTSQuality:tsCache] >= 1)
        return [tsCache copy];
    if (bestSoFar.length > 0)
        return bestSoFar;
    return [tsCache copy];
}

/** SNR-adaptive post-lock settle (µs). Weak muxes need longer AGC/FEC. */
- (useconds_t)settleUsecForSNR:(uint16_t)snr single:(BOOL)single {
    if (single) {
        if (snr >= 25000) return 800000;
        if (snr >= 12000) return 1200000;
        return 1800000;
    }
    if (snr >= 25000) return 450000;
    if (snr >= 12000) return 700000;
    if (snr >= 6000) return 1000000;
    return 1200000;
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

- (void)runScanWithFrequencies:(NSArray<NSNumber *> *)freqs
                  bandwidthHz:(uint32_t)bw
              singleFrequency:(BOOL)single {
    NSError *err = nil;
    if (![self.deviceManager ensureReady:&err]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.scanning = NO;
            [self.delegate scanner:self didFail:err ?: [NSError errorWithDomain:@"DTVPlayer" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"设备未就绪"}]];
        });
        return;
    }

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
        NSString *intro = single
            ? [NSString stringWithFormat:@"指定频点 %.0f MHz", firstHz / 1e6]
            : [NSString stringWithFormat:
               @"全频带 %.0f–%.0f MHz，共 %lu 点，自 %.0f 起",
               firstHz / 1e6, lastHz / 1e6,
               (unsigned long)total, firstHz / 1e6];
        [self.delegate scanner:self didUpdateProgress:0 frequencyHz:firstHz
                        status:intro locked:NO strength:0 snr:0];
    });

    for (NSUInteger i = 0; i < total; i++) {
        if (self.stopRequested) break;
        uint32_t freq = [freqs[i] unsignedIntValue];
        double progress = (double)i / (double)total;

        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *tuneMsg = single
                ? [NSString stringWithFormat:@"调谐 %.0f MHz…", freq / 1e6]
                : [NSString stringWithFormat:@"调谐中…（%lu/%lu）",
                   (unsigned long)(i + 1), (unsigned long)total];
            [self.delegate scanner:self didUpdateProgress:progress frequencyHz:freq
                            status:tuneMsg locked:NO strength:0 snr:0];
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

        /* Quick RF sample before settle — drives adaptive wait. */
        if ([self.deviceManager readStatus:&st]) {
            strength = st.strength;
            snr = st.snr;
            if (st.lock) locked = YES;
        }
        useconds_t settleUs = [self settleUsecForSNR:snr single:single];
        usleep(settleUs);
        if ([self.deviceManager readStatus:&st]) {
            if (st.strength > strength) strength = st.strength;
            if (st.snr > snr) snr = st.snr;
            if (st.lock) locked = YES;
        }
        [self flushTSBufferDeep];
        /* Skip early post-lock burst (often noise even when CA is set). */
        {
            uint8_t sink[16384];
            CFAbsoluteTime skipUntil = CFAbsoluteTimeGetCurrent() + (single ? 0.40 : 0.25);
            while (CFAbsoluteTimeGetCurrent() < skipUntil && !self.stopRequested)
                (void)[self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:50];
        }

        BOOL weakRF = (snr < 8000 && strength < 20000);
        NSUInteger minCap = single ? (1536 * 1024) : (weakRF ? (1024 * 1024) : (640 * 1024));
        NSUInteger maxCap = single ? (6 * 1024 * 1024) : (weakRF ? (4 * 1024 * 1024) : (3 * 1024 * 1024));
        int rounds = single ? 12 : (weakRF ? 8 : 6);

        NSData *tsCache = [self captureTSForParse:minCap
                                         maxBytes:maxCap
                                        maxRounds:rounds
                                     requireESPid:YES];
        if (self.stopRequested) break;

        if ([self.deviceManager readStatus:&st]) {
            if (st.strength > strength) strength = st.strength;
            if (st.snr > snr) snr = st.snr;
            if (st.lock) locked = YES;
        }

        int tsQ = [TSPATParser mpegTSQuality:tsCache];
        BOOL likelyTS = (tsQ >= 1);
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

        /* Promising RF or partial TS but incomplete program table → extend capture.
         * Never merge prior noise into a fresh buffer. */
        BOOL worthRetry = (!self.stopRequested &&
                           (services.count == 0 || !anyES(services)) &&
                           (likelyTS || snr >= 10000 || strength >= 18000 || single));
        if (worthRetry) {
            BOOL wasNoise = !likelyTS;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.delegate scanner:self didUpdateProgress:doneProgress
                           frequencyHz:freq
                                status:anyPmt(services)
                                    ? @"高清/PMT 未齐，加长采集…"
                                    : (likelyTS ? @"节目表未齐，加长采集…" : @"信号尚可，再次采流…")
                                locked:YES strength:strength snr:snr];
            });
            usleep(400000);
            [self flushTSBufferDeep];
            NSData *more = [self captureTSForParse:1536 * 1024
                                          maxBytes:single ? (8 * 1024 * 1024) : (5 * 1024 * 1024)
                                         maxRounds:single ? 12 : 8
                                      requireESPid:!single /* full-band: accept PAT-only sooner */];
            if (wasNoise) {
                if (more.length > 0) tsCache = more;
            } else if (more.length >= 192 * 1024) {
                if ([TSPATParser mpegTSQuality:more] >= [TSPATParser mpegTSQuality:tsCache])
                    tsCache = more;
                else {
                    NSMutableData *merged = [NSMutableData dataWithData:tsCache];
                    [merged appendData:more];
                    tsCache = merged;
                }
            }
            tsQ = [TSPATParser mpegTSQuality:tsCache];
            likelyTS = (tsQ >= 1);
            services = likelyTS
                ? [TSPATParser channelsFromTSData:tsCache
                                      frequencyHz:freq
                                     bandwidthHz:bw
                                  signalStrength:strength
                                         snr:snr]
                : @[];
        }

        /*
         * Deep recovery (retune): single-freq always; full-band only when RF
         * looks real enough that CA-lock+noise is worth a second tune.
         */
        BOOL deepRecover = (!self.stopRequested && services.count == 0 && !likelyTS &&
                            (single || snr >= 10000 || strength >= 22000));
        if (deepRecover) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.delegate scanner:self didUpdateProgress:doneProgress
                           frequencyHz:freq
                                status:@"已锁定但无有效TS，重新调谐采流…"
                                locked:YES strength:strength snr:snr];
            });
            int trc2 = [self.deviceManager tuneFrequencyHz:freq bandwidthHz:bw];
            if (trc2 == 0 && !self.stopRequested) {
                usleep([self settleUsecForSNR:snr single:YES]);
                if ([self.deviceManager readStatus:&st]) {
                    if (st.strength > strength) strength = st.strength;
                    if (st.snr > snr) snr = st.snr;
                    locked = st.lock ? YES : locked;
                }
                [self flushTSBufferDeep];
                {
                    uint8_t sink[16384];
                    CFAbsoluteTime skipUntil = CFAbsoluteTimeGetCurrent() + 0.45;
                    while (CFAbsoluteTimeGetCurrent() < skipUntil && !self.stopRequested)
                        (void)[self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:50];
                }
                NSData *fresh = [self captureTSForParse:2 * 1024 * 1024
                                               maxBytes:8 * 1024 * 1024
                                              maxRounds:14
                                           requireESPid:NO];
                if (fresh.length > 0 && [TSPATParser mpegTSQuality:fresh] >= 1) {
                    tsCache = fresh;
                    likelyTS = YES;
                    services = [TSPATParser channelsFromTSData:tsCache
                                                   frequencyHz:freq
                                                  bandwidthHz:bw
                                               signalStrength:strength
                                                      snr:snr];
                }
            }
        }

        /* PAT-only: one more ES hunt (playback can re-parse PMT later). */
        if (!self.stopRequested && likelyTS &&
            services.count > 0 && !anyES(services) && anyPmt(services)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.delegate scanner:self didUpdateProgress:doneProgress
                           frequencyHz:freq
                                status:@"已有 PAT，最后加采 PMT…"
                                locked:YES strength:strength snr:snr];
            });
            usleep(350000);
            [self flushTSBuffer];
            NSData *more = [self captureTSForParse:1536 * 1024
                                          maxBytes:6 * 1024 * 1024
                                         maxRounds:8
                                      requireESPid:YES];
            if (more.length > 0 && [TSPATParser mpegTSQuality:more] >= 1) {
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
}

- (void)startScan {
    if (self.scanning) return;
    self.scanning = YES;
    self.singleFrequencyScan = NO;
    self.stopRequested = NO;

    dispatch_async(self.queue, ^{
        uint32_t bw = 8000000;
        NSArray<NSNumber *> *freqs = [self loadFrequencies:&bw];
        [self runScanWithFrequencies:freqs bandwidthHz:bw singleFrequency:NO];
    });
}

- (void)startScanAtFrequencyHz:(uint32_t)freqHz {
    if (self.scanning) return;
    if (freqHz < 100000000 || freqHz > 900000000) {
        NSError *err = [NSError errorWithDomain:@"DTVPlayer" code:-3
                                      userInfo:@{NSLocalizedDescriptionKey:
                                                     @"频点无效（请输入约 474–858 MHz）"}];
        [self.delegate scanner:self didFail:err];
        return;
    }
    self.scanning = YES;
    self.singleFrequencyScan = YES;
    self.stopRequested = NO;

    dispatch_async(self.queue, ^{
        uint32_t bw = 8000000;
        (void)[self loadFrequencies:&bw]; /* pick bandwidth from table */
        [self runScanWithFrequencies:@[@(freqHz)] bandwidthHz:bw singleFrequency:YES];
    });
}

- (void)stopScan {
    self.stopRequested = YES;
    [self.previewPlayer requestStop];
}

@end
