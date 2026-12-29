#import "Channel.h"

@implementation Channel

+ (BOOL)supportsSecureCoding { return YES; }

- (instancetype)initWithFrequencyHz:(uint32_t)freq name:(NSString *)name {
    self = [super init];
    if (self) {
        _frequencyHz = freq;
        _bandwidthHz = 8000000;
        _name = [name copy] ?: @"未命名";
    }
    return self;
}

- (BOOL)isRadio {
    /* PMT wins: Chinese DTMB SDT often tags CNR/radio as service_type=TV. */
    if (self.videoPid == 0 && self.audioPid > 0)
        return YES;
    if (self.videoPid > 0)
        return NO;
    /* No ES yet — fall back to ETSI EN 300 468 service_type */
    switch (self.serviceType) {
        case 0x02: /* digital radio */
        case 0x07: /* FM radio */
        case 0x0A: /* advanced codec digital radio */
            return YES;
        default:
            return NO;
    }
}

- (BOOL)isTelevision {
    if (self.isRadio)
        return NO;
    if (self.videoPid > 0)
        return YES;
    switch (self.serviceType) {
        case 0x01: /* digital TV */
        case 0x16: /* advanced codec digital SD TV */
        case 0x19: /* advanced codec digital HD TV */
        case 0x1F: /* HEVC digital TV */
        case 0x20: /* HEVC UHD */
            return YES;
        default:
            return NO;
    }
}

- (NSString *)mediaKindLabel {
    if (self.isRadio)
        return @"广播";
    if (self.isTelevision || self.videoPid > 0)
        return @"电视";
    return @"节目";
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (self) {
        _name = [coder decodeObjectOfClass:[NSString class] forKey:@"name"];
        _frequencyHz = (uint32_t)[coder decodeInt64ForKey:@"frequencyHz"];
        _bandwidthHz = (uint32_t)[coder decodeInt64ForKey:@"bandwidthHz"];
        _serviceId = (uint16_t)[coder decodeIntForKey:@"serviceId"];
        _pmtPid = (uint16_t)[coder decodeIntForKey:@"pmtPid"];
        _videoPid = (uint16_t)[coder decodeIntForKey:@"videoPid"];
        _audioPid = (uint16_t)[coder decodeIntForKey:@"audioPid"];
        _serviceType = (uint8_t)[coder decodeIntForKey:@"serviceType"];
        _signalStrength = (uint16_t)[coder decodeIntForKey:@"signalStrength"];
        _snr = (uint16_t)[coder decodeIntForKey:@"snr"];
        _locked = [coder decodeBoolForKey:@"locked"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.name forKey:@"name"];
    [coder encodeInt64:self.frequencyHz forKey:@"frequencyHz"];
    [coder encodeInt64:self.bandwidthHz forKey:@"bandwidthHz"];
    [coder encodeInt:self.serviceId forKey:@"serviceId"];
    [coder encodeInt:self.pmtPid forKey:@"pmtPid"];
    [coder encodeInt:self.videoPid forKey:@"videoPid"];
    [coder encodeInt:self.audioPid forKey:@"audioPid"];
    [coder encodeInt:self.serviceType forKey:@"serviceType"];
    [coder encodeInt:self.signalStrength forKey:@"signalStrength"];
    [coder encodeInt:self.snr forKey:@"snr"];
    [coder encodeBool:self.locked forKey:@"locked"];
}

- (id)copyWithZone:(NSZone *)zone {
    Channel *c = [[Channel allocWithZone:zone] initWithFrequencyHz:self.frequencyHz name:self.name];
    c.bandwidthHz = self.bandwidthHz;
    c.serviceId = self.serviceId;
    c.pmtPid = self.pmtPid;
    c.videoPid = self.videoPid;
    c.audioPid = self.audioPid;
    c.serviceType = self.serviceType;
    c.signalStrength = self.signalStrength;
    c.snr = self.snr;
    c.locked = self.locked;
    return c;
}

- (NSDictionary *)toDictionary {
    return @{
        @"name": self.name ?: @"",
        @"frequencyHz": @(self.frequencyHz),
        @"bandwidthHz": @(self.bandwidthHz),
        @"serviceId": @(self.serviceId),
        @"pmtPid": @(self.pmtPid),
        @"videoPid": @(self.videoPid),
        @"audioPid": @(self.audioPid),
        @"serviceType": @(self.serviceType),
        @"signalStrength": @(self.signalStrength),
        @"snr": @(self.snr),
        @"locked": @(self.locked),
    };
}

+ (instancetype)fromDictionary:(NSDictionary *)dict {
    Channel *c = [[Channel alloc] initWithFrequencyHz:[dict[@"frequencyHz"] unsignedIntValue]
                                                 name:dict[@"name"]];
    c.bandwidthHz = [dict[@"bandwidthHz"] unsignedIntValue] ?: 8000000;
    c.serviceId = (uint16_t)[dict[@"serviceId"] unsignedIntValue];
    c.pmtPid = (uint16_t)[dict[@"pmtPid"] unsignedIntValue];
    c.videoPid = (uint16_t)[dict[@"videoPid"] unsignedIntValue];
    c.audioPid = (uint16_t)[dict[@"audioPid"] unsignedIntValue];
    c.serviceType = (uint8_t)[dict[@"serviceType"] unsignedIntValue];
    c.signalStrength = (uint16_t)[dict[@"signalStrength"] unsignedIntValue];
    c.snr = (uint16_t)[dict[@"snr"] unsignedIntValue];
    c.locked = [dict[@"locked"] boolValue];
    return c;
}

- (NSString *)frequencyMHzString {
    return [NSString stringWithFormat:@"%.0f MHz", self.frequencyHz / 1e6];
}

- (NSString *)signalPercentString {
    unsigned pct = (unsigned)((self.signalStrength * 100u) / 65535u);
    return [NSString stringWithFormat:@"%u%%", pct];
}

@end
