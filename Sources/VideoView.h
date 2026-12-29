#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class VideoView;

@protocol VideoViewDelegate <NSObject>
@optional
- (void)videoViewDidRequestStop:(VideoView *)view;
/// Called just before the view leaves the split hierarchy for fullscreen.
- (void)videoViewWillEnterFullscreen:(VideoView *)view;
/// Called after the view has returned from fullscreen into the layout.
- (void)videoViewDidExitFullscreen:(VideoView *)view;
@end

@interface VideoView : NSView

@property (nonatomic, weak, nullable) id<VideoViewDelegate> delegate;

/// Present RGB24 pixels. `displayWidth`/`displayHeight` are the aspect-corrected
/// display size (may differ from pixel width/height when SAR ≠ 1:1).
- (void)displayRGBFrame:(NSData *)rgb
                  width:(int)width
                 height:(int)height
           displayWidth:(CGFloat)displayWidth
          displayHeight:(CGFloat)displayHeight;

- (void)displayRGBFrame:(NSData *)rgb width:(int)width height:(int)height;
- (void)clearFrame;

- (void)toggleFullscreen;
@property (nonatomic, readonly, getter=isFullscreen) BOOL fullscreen;

/// NO while playing radio (audio-only): disables fullscreen / aspect menu and double-click FS.
@property (nonatomic, assign) BOOL videoControlsEnabled;

@end

NS_ASSUME_NONNULL_END
