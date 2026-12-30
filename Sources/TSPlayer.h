#import <Foundation/Foundation.h>
#import "Channel.h"
#import "DeviceManager.h"
#import "VideoView.h"
#import "DTVLog.h"

NS_ASSUME_NONNULL_BEGIN

@class TSPlayer;

@protocol TSPlayerDelegate <NSObject>
@optional
- (void)player:(TSPlayer *)player didChangePlaying:(BOOL)playing;
- (void)player:(TSPlayer *)player didFail:(NSError *)error;
- (void)player:(TSPlayer *)player statusMessage:(NSString *)message;
/// Console log. `level` == Developer lines are hidden when the UI is in user mode.
- (void)player:(TSPlayer *)player didAppendLog:(NSString *)line level:(DTVLogLevel)level;
/// Live SDT names/types discovered while playing (same RF mux). Keys are @(serviceId).
/// `types` values are @(service_type); may be empty if only names were present.
- (void)player:(TSPlayer *)player
didUpdateServiceInfo:(NSDictionary<NSNumber *, NSDictionary *> *)info
    frequencyHz:(uint32_t)frequencyHz;
- (void)player:(TSPlayer *)player didChangeRecording:(BOOL)recording path:(nullable NSString *)path;
@end

@interface TSPlayer : NSObject

@property (nonatomic, weak, nullable) id<TSPlayerDelegate> delegate;
@property (nonatomic, weak, nullable) VideoView *videoView;
@property (nonatomic, readonly, getter=isPlaying) BOOL playing;
@property (nonatomic, strong, nullable, readonly) Channel *currentChannel;
@property (nonatomic, readonly, getter=isRecording) BOOL recording;
@property (nonatomic, strong, nullable, readonly) NSString *recordingPath;
/// Linear gain 0…1 applied to AudioQueue (default 1). Safe to set while stopped.
@property (nonatomic, assign) float volume;

- (instancetype)initWithDeviceManager:(DeviceManager *)deviceManager;
- (void)playChannel:(Channel *)channel;
/// Blocking brief preview (call from a background queue). Stops after `seconds` or stop.
/// Pass alreadyTuned:YES when the tuner is already on this frequency (e.g. mid-scan).
- (void)previewChannel:(Channel *)channel
              duration:(NSTimeInterval)seconds
          alreadyTuned:(BOOL)alreadyTuned;
/// Signal the decode loop to exit without waiting/clearing (safe from any thread).
- (void)requestStop;
- (void)stop;

/// Default directory: ~/Downloads/DTVPlayer/
+ (NSString *)defaultRecordingDirectory;
/// Start writing demux-aligned MPEG-TS (current program filter) to a .ts file.
/// Requires playback in progress. Returns NO and fills error on failure.
- (BOOL)startRecording:(NSError * _Nullable * _Nullable)error;
- (void)stopRecording;

@end

NS_ASSUME_NONNULL_END
