#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface Channel : NSObject <NSSecureCoding, NSCopying>

@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) uint32_t frequencyHz;
@property (nonatomic, assign) uint32_t bandwidthHz;
@property (nonatomic, assign) uint16_t serviceId;
@property (nonatomic, assign) uint16_t pmtPid;
@property (nonatomic, assign) uint16_t videoPid;
@property (nonatomic, assign) uint16_t audioPid;
@property (nonatomic, assign) uint16_t signalStrength; /* 0..65535 last scan */
@property (nonatomic, assign) uint16_t snr;            /* relative */
@property (nonatomic, assign) BOOL locked;

- (instancetype)initWithFrequencyHz:(uint32_t)freq name:(NSString *)name;
- (NSDictionary *)toDictionary;
+ (instancetype)fromDictionary:(NSDictionary *)dict;
- (NSString *)frequencyMHzString;
- (NSString *)signalPercentString;

@end

NS_ASSUME_NONNULL_END
