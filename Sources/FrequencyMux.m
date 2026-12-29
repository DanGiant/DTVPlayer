#import "FrequencyMux.h"

@implementation FrequencyMux

- (instancetype)initWithFrequencyHz:(uint32_t)freqHz bandwidthHz:(uint32_t)bwHz {
    return [self initWithFrequencyHz:freqHz
                        bandwidthHz:bwHz
                           channels:@[]
                     signalStrength:0
                                snr:0
                             locked:NO];
}

- (instancetype)initWithFrequencyHz:(uint32_t)freqHz
                       bandwidthHz:(uint32_t)bwHz
                          channels:(NSArray<Channel *> *)channels
                    signalStrength:(uint16_t)strength
                               snr:(uint16_t)snr
                            locked:(BOOL)locked {
    self = [super init];
    if (self) {
        _frequencyHz = freqHz;
        _bandwidthHz = bwHz ?: 8000000;
        _channels = [channels copy] ?: @[];
        _signalStrength = strength;
        _snr = snr;
        _locked = locked;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    NSMutableArray *chs = [NSMutableArray arrayWithCapacity:self.channels.count];
    for (Channel *c in self.channels)
        [chs addObject:[c copy]];
    return [[FrequencyMux allocWithZone:zone] initWithFrequencyHz:self.frequencyHz
                                                     bandwidthHz:self.bandwidthHz
                                                        channels:chs
                                                  signalStrength:self.signalStrength
                                                             snr:self.snr
                                                          locked:self.locked];
}

- (NSString *)frequencyMHzString {
    return [NSString stringWithFormat:@"%.0f MHz", self.frequencyHz / 1e6];
}

- (NSString *)signalPercentString {
    unsigned pct = (unsigned)((self.signalStrength * 100u) / 65535u);
    return [NSString stringWithFormat:@"%u%%", pct];
}

- (NSUInteger)channelCount {
    return self.channels.count;
}

- (NSString *)displayTitle {
    return [NSString stringWithFormat:@"%@ · %lu 节目",
            self.frequencyMHzString, (unsigned long)self.channelCount];
}

- (NSDictionary *)toDictionary {
    NSMutableArray *chs = [NSMutableArray arrayWithCapacity:self.channels.count];
    for (Channel *c in self.channels)
        [chs addObject:[c toDictionary]];
    return @{
        @"frequencyHz": @(self.frequencyHz),
        @"bandwidthHz": @(self.bandwidthHz),
        @"signalStrength": @(self.signalStrength),
        @"snr": @(self.snr),
        @"locked": @(self.locked),
        @"channels": chs,
    };
}

+ (instancetype)fromDictionary:(NSDictionary *)dict {
    NSMutableArray<Channel *> *chs = [NSMutableArray array];
    id raw = dict[@"channels"];
    if ([raw isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)raw) {
            if ([item isKindOfClass:[NSDictionary class]])
                [chs addObject:[Channel fromDictionary:item]];
        }
    }
    uint32_t freq = [dict[@"frequencyHz"] unsignedIntValue];
    uint32_t bw = [dict[@"bandwidthHz"] unsignedIntValue] ?: 8000000;
    /* Ensure child channels carry the mux frequency. */
    for (Channel *c in chs) {
        if (c.frequencyHz == 0) c.frequencyHz = freq;
        if (c.bandwidthHz == 0) c.bandwidthHz = bw;
    }
    return [[FrequencyMux alloc] initWithFrequencyHz:freq
                                        bandwidthHz:bw
                                           channels:chs
                                     signalStrength:(uint16_t)[dict[@"signalStrength"] unsignedIntValue]
                                                snr:(uint16_t)[dict[@"snr"] unsignedIntValue]
                                             locked:[dict[@"locked"] boolValue]];
}

+ (NSArray<FrequencyMux *> *)muxesByGroupingChannels:(NSArray<Channel *> *)channels {
    NSMutableArray<FrequencyMux *> *muxes = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, FrequencyMux *> *byFreq = [NSMutableDictionary dictionary];

    for (Channel *c in channels) {
        NSNumber *key = @(c.frequencyHz);
        FrequencyMux *mux = byFreq[key];
        if (!mux) {
            mux = [[FrequencyMux alloc] initWithFrequencyHz:c.frequencyHz
                                               bandwidthHz:c.bandwidthHz ?: 8000000
                                                  channels:@[]
                                            signalStrength:c.signalStrength
                                                       snr:c.snr
                                                    locked:c.locked];
            byFreq[key] = mux;
            [muxes addObject:mux];
        }
        NSMutableArray *chs = [mux.channels mutableCopy] ?: [NSMutableArray array];
        /* Skip pure placeholder "频点 xxx" rows when real services exist later — keep all for migration. */
        BOOL isPlaceholder = (c.serviceId == 0 && c.videoPid == 0 && c.audioPid == 0 &&
                              [c.name hasPrefix:@"频点"]);
        if (!isPlaceholder || chs.count == 0)
            [chs addObject:c];
        mux.channels = chs;
        if (c.signalStrength > mux.signalStrength) mux.signalStrength = c.signalStrength;
        if (c.snr > mux.snr) mux.snr = c.snr;
        mux.locked = mux.locked || c.locked;
    }
    return muxes;
}

@end
