#import "ChannelStore.h"

@interface ChannelStore ()
@property (nonatomic, copy, readwrite) NSArray<FrequencyMux *> *muxes;
@end

@implementation ChannelStore

- (instancetype)init {
    self = [super init];
    if (self) {
        _muxes = @[];
        [self load];
    }
    return self;
}

- (NSURL *)storeURL {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *appSupport = [[fm URLsForDirectory:NSApplicationSupportDirectory
                                    inDomains:NSUserDomainMask] firstObject];
    NSURL *dir = [appSupport URLByAppendingPathComponent:@"DTVPlayer" isDirectory:YES];
    [fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir URLByAppendingPathComponent:@"channels.json"];
}

- (NSArray<Channel *> *)allChannels {
    NSMutableArray *all = [NSMutableArray array];
    for (FrequencyMux *mux in self.muxes)
        [all addObjectsFromArray:mux.channels];
    return all;
}

- (void)replaceAllMuxes:(NSArray<FrequencyMux *> *)muxes {
    self.muxes = [muxes copy] ?: @[];
}

- (void)addOrUpdateMux:(FrequencyMux *)mux {
    if (!mux) return;
    NSMutableArray<FrequencyMux *> *m = [self.muxes mutableCopy] ?: [NSMutableArray array];
    NSUInteger idx = [m indexOfObjectPassingTest:^BOOL(FrequencyMux *obj, NSUInteger i, BOOL *stop) {
        return obj.frequencyHz == mux.frequencyHz;
    }];
    if (idx == NSNotFound)
        [m addObject:[mux copy]];
    else
        m[idx] = [mux copy];
    self.muxes = m;
}

- (BOOL)save {
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:self.muxes.count];
    for (FrequencyMux *mux in self.muxes)
        [arr addObject:[mux toDictionary]];
    NSDictionary *root = @{
        @"version": @2,
        @"muxes": arr,
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:NSJSONWritingPrettyPrinted error:nil];
    if (!data) return NO;
    return [data writeToURL:self.storeURL atomically:YES];
}

- (BOOL)load {
    NSData *data = [NSData dataWithContentsOfURL:self.storeURL];
    if (!data) {
        self.muxes = @[];
        return NO;
    }
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];

    /* v2: { version, muxes: [ ... ] } */
    if ([json isKindOfClass:[NSDictionary class]]) {
        NSDictionary *root = (NSDictionary *)json;
        NSArray *arr = root[@"muxes"];
        if ([arr isKindOfClass:[NSArray class]]) {
            NSMutableArray *muxes = [NSMutableArray array];
            for (id item in arr) {
                if ([item isKindOfClass:[NSDictionary class]])
                    [muxes addObject:[FrequencyMux fromDictionary:item]];
            }
            /* Clear legacy PCR→videoPid=8000; classify audio-only as radio. */
            BOOL scrubbed = NO;
            for (FrequencyMux *mux in muxes) {
                for (Channel *ch in mux.channels) {
                    if (ch.videoPid == 8000) {
                        ch.videoPid = 0;
                        scrubbed = YES;
                    }
                    /* Audio-only is radio even if an older scan stored SDT type=TV. */
                    if (ch.videoPid == 0 && ch.audioPid > 0 &&
                        ch.serviceType != 0x02 && ch.serviceType != 0x07 &&
                        ch.serviceType != 0x0A) {
                        ch.serviceType = 0x02; /* digital radio */
                        scrubbed = YES;
                    }
                }
            }
            self.muxes = muxes;
            if (scrubbed) [self save];
            return YES;
        }
    }

    /* v1 migration: flat [ channelDict, ... ] */
    if ([json isKindOfClass:[NSArray class]]) {
        NSMutableArray *chs = [NSMutableArray array];
        for (id item in (NSArray *)json) {
            if ([item isKindOfClass:[NSDictionary class]])
                [chs addObject:[Channel fromDictionary:item]];
        }
        self.muxes = [FrequencyMux muxesByGroupingChannels:chs];
        [self save]; /* rewrite as v2 */
        return YES;
    }

    self.muxes = @[];
    return NO;
}

@end
