#import <Foundation/Foundation.h>
#import "dcdtv330.h"

NS_ASSUME_NONNULL_BEGIN

@class DeviceManager;

@protocol DeviceManagerDelegate <NSObject>
@optional
- (void)deviceManagerDidUpdate:(DeviceManager *)manager;
@end

@interface DeviceManager : NSObject

@property (nonatomic, weak, nullable) id<DeviceManagerDelegate> delegate;
@property (nonatomic, readonly, nullable) dcdtv330_device *device;
@property (nonatomic, readonly, getter=isConnected) BOOL connected;
@property (nonatomic, readonly, getter=isWarm) BOOL warm;
@property (nonatomic, readonly, copy) NSString *statusText;
@property (nonatomic, readonly) uint16_t vendorId;
@property (nonatomic, readonly) uint16_t productId;

- (BOOL)findDevice;
- (BOOL)loadFirmwareIfNeeded:(NSError * _Nullable * _Nullable)error;
- (BOOL)ensureReady:(NSError * _Nullable * _Nullable)error;
- (void)closeDevice;

- (int)tuneFrequencyHz:(uint32_t)freqHz bandwidthHz:(uint32_t)bwHz;
- (BOOL)readStatus:(dcdtv330_status *)outStatus;
- (int)readTS:(uint8_t *)buf length:(size_t)len timeoutMs:(uint32_t)timeoutMs;

@end

NS_ASSUME_NONNULL_END
