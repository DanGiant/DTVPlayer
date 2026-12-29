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
/// MPEG SDT service_type (0x01 TV, 0x02/0x0A radio, 0 = unknown).
@property (nonatomic, assign) uint8_t serviceType;
@property (nonatomic, assign) uint16_t signalStrength; /* 0..65535 last scan */
@property (nonatomic, assign) uint16_t snr;            /* relative */
@property (nonatomic, assign) BOOL locked;

/// Digital radio (SDT type or audio-only PMT). TV with unresolved video is not radio.
@property (nonatomic, readonly, getter=isRadio) BOOL radio;
/// Convenience: has a video ES PID from scan/PMT.
@property (nonatomic, readonly, getter=isTelevision) BOOL television;

- (instancetype)initWithFrequencyHz:(uint32_t)freq name:(NSString *)name;
- (NSDictionary *)toDictionary;
+ (instancetype)fromDictionary:(NSDictionary *)dict;
- (NSString *)frequencyMHzString;
- (NSString *)signalPercentString;
/// Short UI tag: @"电视" / @"广播" / @"节目".
- (NSString *)mediaKindLabel;

@end

NS_ASSUME_NONNULL_END
