#import <Foundation/Foundation.h>
#import "Channel.h"
#import "FrequencyMux.h"
#import "DeviceManager.h"

NS_ASSUME_NONNULL_BEGIN

@class ChannelScanner;
@class TSPlayer;

@protocol ChannelScannerDelegate <NSObject>
- (void)scanner:(ChannelScanner *)scanner didUpdateProgress:(double)progress
    frequencyHz:(uint32_t)freqHz
         status:(NSString *)status
          locked:(BOOL)locked
        strength:(uint16_t)strength
             snr:(uint16_t)snr;
/// One RF frequency locked; `mux.channels` holds services on that mux (may be empty).
- (void)scanner:(ChannelScanner *)scanner didFindMux:(FrequencyMux *)mux;
- (void)scannerDidFinish:(ChannelScanner *)scanner muxes:(NSArray<FrequencyMux *> *)allMuxes;
- (void)scanner:(ChannelScanner *)scanner didFail:(NSError *)error;
@optional
/// Called on the main queue just before a brief A/V preview during scan.
- (void)scanner:(ChannelScanner *)scanner willPreviewChannel:(Channel *)channel;
@end

@interface ChannelScanner : NSObject

@property (nonatomic, weak, nullable) id<ChannelScannerDelegate> delegate;
@property (nonatomic, readonly, getter=isScanning) BOOL scanning;
/// YES while a single-frequency scan is in progress (or last finished one).
@property (nonatomic, readonly, getter=isSingleFrequencyScan) BOOL singleFrequencyScan;

/// Soft-decode player used for brief A/V preview when a channel is found (optional).
@property (nonatomic, weak, nullable) TSPlayer *previewPlayer;
/// Seconds to preview each found channel (default 3). Set 0 to disable.
@property (nonatomic, assign) NSTimeInterval previewDuration;
/// When YES (default), decode and briefly show/play each found channel before continuing.
@property (nonatomic, assign) BOOL previewDuringScan;

- (instancetype)initWithDeviceManager:(DeviceManager *)deviceManager;
/// Full UHF band from Frequencies.json (474–858 MHz).
- (void)startScan;
/// Scan only one RF frequency (Hz). Results are reported via the same delegate.
- (void)startScanAtFrequencyHz:(uint32_t)freqHz;
- (void)stopScan;

@end

NS_ASSUME_NONNULL_END
