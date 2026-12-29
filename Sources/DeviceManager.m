#import "DeviceManager.h"
#import <unistd.h>
#import <errno.h>

@interface DeviceManager ()
@property (nonatomic, assign) dcdtv330_device *device;
@property (nonatomic, copy, readwrite) NSString *statusText;
@property (nonatomic, assign, readwrite) uint16_t vendorId;
@property (nonatomic, assign, readwrite) uint16_t productId;
@property (nonatomic, assign, readwrite, getter=isWarm) BOOL warm;
@end

@implementation DeviceManager

- (instancetype)init {
    self = [super init];
    if (self) {
        _statusText = @"未连接";
        dcdtv330_set_log_level(DCDTV330_LOG_INFO);
    }
    return self;
}

- (void)dealloc {
    [self closeDevice];
}

- (BOOL)isConnected {
    return self.device != NULL;
}

- (void)notify {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(deviceManagerDidUpdate:)]) {
            [self.delegate deviceManagerDidUpdate:self];
        }
    });
}

- (BOOL)findDevice {
    [self closeDevice];
    dcdtv330_device *dev = dcdtv330_open();
    if (!dev) {
        self.statusText = @"未找到 DCDTV330（请插入电视棒）";
        [self notify];
        return NO;
    }
    self.device = dev;
    self.vendorId = dcdtv330_vendor_id(dev);
    self.productId = dcdtv330_product_id(dev);
    self.warm = dcdtv330_is_warm(dev);
    if (self.warm) {
        self.statusText = [NSString stringWithFormat:@"已找到电视棒（warm %04x:%04x）",
                           self.vendorId, self.productId];
    } else {
        self.statusText = [NSString stringWithFormat:@"已找到电视棒（cold %04x:%04x，需加载固件）",
                           self.vendorId, self.productId];
    }
    [self notify];
    return YES;
}

- (NSString *)firmwarePath {
    NSString *res = [[NSBundle mainBundle] pathForResource:@"dvb-usb-dcdtv330-01" ofType:@"fw"];
    if (res) return res;
    NSString *beside = [[NSBundle mainBundle].bundlePath stringByDeletingLastPathComponent];
    NSString *p = [beside stringByAppendingPathComponent:@"Resources/dvb-usb-dcdtv330-01.fw"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    return @"../dcdtv330-mac/firmware/dvb-usb-dcdtv330-01.fw";
}

- (BOOL)loadFirmwareIfNeeded:(NSError **)error {
    if (!self.device) {
        if (![self findDevice]) {
            if (error) {
                *error = [NSError errorWithDomain:@"DTVPlayer" code:1
                                        userInfo:@{NSLocalizedDescriptionKey: @"未找到设备"}];
            }
            return NO;
        }
    }
    if (self.warm) return YES;

    NSString *fw = [self firmwarePath];
    int rc = dcdtv330_load_firmware(self.device, fw.fileSystemRepresentation);
    if (rc != 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"DTVPlayer" code:rc
                                    userInfo:@{NSLocalizedDescriptionKey:
                        [NSString stringWithFormat:@"固件加载失败: %s", dcdtv330_strerror(rc)]}];
        }
        return NO;
    }

    [self closeDevice];
    self.statusText = @"固件已加载，等待重新枚举…";
    [self notify];
    sleep(2);

    for (int i = 0; i < 10; i++) {
        if ([self findDevice] && self.warm) return YES;
        usleep(500000);
    }
    if (error) {
        *error = [NSError errorWithDomain:@"DTVPlayer" code:2
                                userInfo:@{NSLocalizedDescriptionKey: @"固件后未检测到 warm 设备"}];
    }
    return NO;
}

- (BOOL)ensureReady:(NSError **)error {
    if (!self.device && ![self findDevice]) {
        if (error) {
            *error = [NSError errorWithDomain:@"DTVPlayer" code:1
                                    userInfo:@{NSLocalizedDescriptionKey: @"未找到电视棒"}];
        }
        return NO;
    }
    if (![self loadFirmwareIfNeeded:error]) return NO;

    int rc = dcdtv330_init_frontend(self.device);
    if (rc != 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"DTVPlayer" code:rc
                                    userInfo:@{NSLocalizedDescriptionKey:
                        [NSString stringWithFormat:@"前端初始化失败: %s", dcdtv330_strerror(rc)]}];
        }
        return NO;
    }
    self.statusText = @"电视棒就绪";
    [self notify];
    return YES;
}

- (void)closeDevice {
    if (self.device) {
        dcdtv330_close(self.device);
        self.device = NULL;
    }
    self.warm = NO;
    self.vendorId = 0;
    self.productId = 0;
}

- (int)tuneFrequencyHz:(uint32_t)freqHz bandwidthHz:(uint32_t)bwHz {
    if (!self.device) return -ENODEV;
    return dcdtv330_tune(self.device, freqHz, bwHz);
}

- (BOOL)readStatus:(dcdtv330_status *)outStatus {
    if (!self.device || !outStatus) return NO;
    return dcdtv330_get_status(self.device, outStatus) == 0;
}

- (int)readTS:(uint8_t *)buf length:(size_t)len timeoutMs:(uint32_t)timeoutMs {
    if (!self.device) return -ENODEV;
    return dcdtv330_read_ts(self.device, buf, len, timeoutMs);
}

@end
