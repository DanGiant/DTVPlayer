#import <Foundation/Foundation.h>
#import "Channel.h"

NS_ASSUME_NONNULL_BEGIN

/// One RF frequency (mux/transponder) and the TV services found on it.
@interface FrequencyMux : NSObject <NSCopying>

@property (nonatomic, assign) uint32_t frequencyHz;
@property (nonatomic, assign) uint32_t bandwidthHz;
@property (nonatomic, assign) uint16_t signalStrength; /* 0..65535 */
@property (nonatomic, assign) uint16_t snr;
@property (nonatomic, assign) BOOL locked;
@property (nonatomic, copy) NSArray<Channel *> *channels;

- (instancetype)initWithFrequencyHz:(uint32_t)freqHz bandwidthHz:(uint32_t)bwHz;
- (instancetype)initWithFrequencyHz:(uint32_t)freqHz
                       bandwidthHz:(uint32_t)bwHz
                          channels:(NSArray<Channel *> *)channels
                    signalStrength:(uint16_t)strength
                               snr:(uint16_t)snr
                            locked:(BOOL)locked;

- (NSString *)frequencyMHzString;
- (NSString *)signalPercentString;
- (NSString *)displayTitle; /* e.g. "474 MHz · 3 频道" */
- (NSUInteger)channelCount;

- (NSDictionary *)toDictionary;
+ (instancetype)fromDictionary:(NSDictionary *)dict;

/// Group a flat channel list into muxes by frequencyHz (stable order).
+ (NSArray<FrequencyMux *> *)muxesByGroupingChannels:(NSArray<Channel *> *)channels;

@end

NS_ASSUME_NONNULL_END
