#import "VideoView.h"

typedef NS_ENUM(NSInteger, VideoAspectMode) {
    VideoAspectModeStream = 0, /* 码流推荐 DAR */
    VideoAspectMode4x3,
    VideoAspectMode16x9,
    VideoAspectMode1x1,
    VideoAspectMode16x10,
    VideoAspectMode21x9,
    VideoAspectModePixel, /* 按像素 1:1，不做 SAR/DAR 校正 */
};

@interface VideoView ()
@property (nonatomic, strong, nullable) NSImage *currentImage;
@property (nonatomic, assign) CGFloat streamAspect; /* from bitstream / SAR; 0 = use image size */
@property (nonatomic, assign) VideoAspectMode aspectMode;
@property (nonatomic, assign, readwrite, getter=isFullscreen) BOOL fullscreen;
@end

@implementation VideoView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = NSColor.blackColor.CGColor;
        /* Live-resize must re-letterbox; default layer policy stretches a snapshot. */
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        self.layer.needsDisplayOnBoundsChange = YES;
        [self setPostsFrameChangedNotifications:YES];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onFrameChanged:)
                                                     name:NSViewFrameDidChangeNotification
                                                   object:self];
        _streamAspect = 0;
        _aspectMode = VideoAspectModeStream;
        _videoControlsEnabled = YES;
        self.hidden = YES; /* only shown while a TV channel is playing */
    }
    return self;
}

- (void)setVideoControlsEnabled:(BOOL)videoControlsEnabled {
    _videoControlsEnabled = videoControlsEnabled;
    if (!videoControlsEnabled && (self.isFullscreen || [self isInFullScreenMode]))
        [self toggleFullscreen];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)onFrameChanged:(NSNotification *)note {
    (void)note;
    [self setNeedsDisplay:YES];
    if (self.inLiveResize)
        [self displayIfNeeded];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self setNeedsDisplay:YES];
}

- (void)layout {
    [super layout];
    [self setNeedsDisplay:YES];
}

- (void)viewDidEndLiveResize {
    [super viewDidEndLiveResize];
    [self setNeedsDisplay:YES];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self setNeedsDisplay:YES];
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (CGFloat)effectiveAspectForImageSize:(NSSize)img {
    switch (self.aspectMode) {
        case VideoAspectMode4x3:   return 4.0 / 3.0;
        case VideoAspectMode16x9:  return 16.0 / 9.0;
        case VideoAspectMode1x1:   return 1.0;
        case VideoAspectMode16x10: return 16.0 / 10.0;
        case VideoAspectMode21x9:  return 21.0 / 9.0;
        case VideoAspectModePixel:
            if (img.height >= 1) return img.width / img.height;
            return 0;
        case VideoAspectModeStream:
        default:
            if (self.streamAspect >= 0.05) return self.streamAspect;
            if (img.height >= 1) return img.width / img.height;
            return 0;
    }
}

- (void)displayRGBFrame:(NSData *)rgb width:(int)width height:(int)height {
    [self displayRGBFrame:rgb width:width height:height
             displayWidth:width displayHeight:height];
}

- (void)displayRGBFrame:(NSData *)rgb
                  width:(int)width
                 height:(int)height
           displayWidth:(CGFloat)displayWidth
          displayHeight:(CGFloat)displayHeight {
    if (!rgb || width <= 0 || height <= 0) return;
    size_t expected = (size_t)width * (size_t)height * 3;
    if (rgb.length < expected) return;

    CGFloat dar = 0;
    if (displayWidth > 1 && displayHeight > 1)
        dar = displayWidth / displayHeight;

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:width
                      pixelsHigh:height
                   bitsPerSample:8
                 samplesPerPixel:3
                        hasAlpha:NO
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:width * 3
                    bitsPerPixel:24];
    memcpy(rep.bitmapData, rgb.bytes, expected);
    NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(width, height)];
    [image addRepresentation:rep];

    dispatch_async(dispatch_get_main_queue(), ^{
        self.currentImage = image;
        self.streamAspect = dar;
        /* Keep the frame while hidden (radio); draw only when visible so we
         * never letterbox into a stale/zero frame during window live-resize. */
        if (!self.hidden)
            [self setNeedsDisplay:YES];
    });
}

- (void)clearFrame {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.currentImage = nil;
        self.streamAspect = 0;
        [self setNeedsDisplay:YES];
    });
}

- (NSRect)letterboxRectForBounds:(NSRect)bounds {
    if (!self.currentImage) return NSZeroRect;
    NSSize img = self.currentImage.size;
    if (img.width < 1 || img.height < 1) return NSZeroRect;

    CGFloat aspect = [self effectiveAspectForImageSize:img];
    if (aspect < 0.05) return NSZeroRect;

    CGFloat viewW = NSWidth(bounds);
    CGFloat viewH = NSHeight(bounds);
    CGFloat fitW = viewW;
    CGFloat fitH = fitW / aspect;
    if (fitH > viewH) {
        fitH = viewH;
        fitW = fitH * aspect;
    }
    return NSMakeRect((viewW - fitW) / 2.0, (viewH - fitH) / 2.0, fitW, fitH);
}

- (void)drawRect:(NSRect)dirtyRect {
    [NSColor.blackColor setFill];
    NSRectFill(self.bounds);
    if (!self.currentImage) return;
    NSRect dst = [self letterboxRectForBounds:self.bounds];
    if (NSWidth(dst) < 1 || NSHeight(dst) < 1) return;
    [self.currentImage drawInRect:dst
                         fromRect:NSZeroRect
                        operation:NSCompositingOperationCopy
                         fraction:1.0];
}

#pragma mark - Context menu / fullscreen

- (NSString *)streamAspectLabel {
    if (self.streamAspect < 0.05) return @"码流推荐";
    /* Match common ratios for a short label */
    CGFloat a = self.streamAspect;
    if (fabs(a - 4.0 / 3.0) < 0.03) return @"码流推荐（4:3）";
    if (fabs(a - 16.0 / 9.0) < 0.03) return @"码流推荐（16:9）";
    if (fabs(a - 1.0) < 0.03) return @"码流推荐（1:1）";
    if (fabs(a - 2.21) < 0.05) return @"码流推荐（2.21:1）";
    return [NSString stringWithFormat:@"码流推荐（%.2f:1）", a];
}

- (NSMenu *)aspectRatioSubmenu {
    NSMenu *sub = [[NSMenu alloc] initWithTitle:@"显示宽高比"];
    struct {
        NSString *title;
        VideoAspectMode mode;
    } items[] = {
        { [self streamAspectLabel], VideoAspectModeStream },
        { @"4:3",   VideoAspectMode4x3 },
        { @"16:9",  VideoAspectMode16x9 },
        { @"1:1",   VideoAspectMode1x1 },
        { @"16:10", VideoAspectMode16x10 },
        { @"21:9",  VideoAspectMode21x9 },
        { @"像素比（不校正）", VideoAspectModePixel },
    };
    for (size_t i = 0; i < sizeof(items) / sizeof(items[0]); i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:items[i].title
                                                    action:@selector(onMenuAspect:)
                                             keyEquivalent:@""];
        it.target = self;
        it.tag = items[i].mode;
        it.state = (self.aspectMode == items[i].mode)
            ? NSControlStateValueOn : NSControlStateValueOff;
        [sub addItem:it];
        if (i == 0)
            [sub addItem:[NSMenuItem separatorItem]];
    }
    return sub;
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    (void)event;
    BOOL videoOK = self.videoControlsEnabled;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"画面"];
    NSMenuItem *stop = [[NSMenuItem alloc] initWithTitle:@"停止播放"
                                                  action:@selector(onMenuStop:)
                                           keyEquivalent:@""];
    stop.target = self;
    [menu addItem:stop];

    NSString *fsTitle = self.isFullscreen ? @"退出全屏" : @"全屏";
    NSMenuItem *fs = [[NSMenuItem alloc] initWithTitle:fsTitle
                                                action:@selector(onMenuFullscreen:)
                                         keyEquivalent:@""];
    fs.target = self;
    fs.enabled = videoOK; /* 广播 / 无视频时禁用全屏 */
    [menu addItem:fs];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *aspect = [[NSMenuItem alloc] initWithTitle:@"显示宽高比"
                                                    action:nil
                                             keyEquivalent:@""];
    aspect.submenu = [self aspectRatioSubmenu];
    aspect.enabled = videoOK;
    if (!videoOK) {
        for (NSMenuItem *it in aspect.submenu.itemArray)
            it.enabled = NO;
    }
    [menu addItem:aspect];

    return menu;
}

- (void)onMenuAspect:(NSMenuItem *)sender {
    if (![sender isKindOfClass:[NSMenuItem class]]) return;
    self.aspectMode = (VideoAspectMode)sender.tag;
    [self setNeedsDisplay:YES];
}

- (void)onMenuStop:(id)sender {
    (void)sender;
    if ([self.delegate respondsToSelector:@selector(videoViewDidRequestStop:)])
        [self.delegate videoViewDidRequestStop:self];
}

- (void)onMenuFullscreen:(id)sender {
    (void)sender;
    [self toggleFullscreen];
}

- (void)toggleFullscreen {
    if (self.isFullscreen || [self isInFullScreenMode]) {
        [self exitFullScreenModeWithOptions:nil];
        self.fullscreen = NO;
        [self setNeedsDisplay:YES];
        /* Defer so split view has re-inserted us before restore runs. */
        VideoView *view = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([view.delegate respondsToSelector:@selector(videoViewDidExitFullscreen:)])
                [view.delegate videoViewDidExitFullscreen:view];
        });
        return;
    }

    if (!self.videoControlsEnabled)
        return;

    if ([self.delegate respondsToSelector:@selector(videoViewWillEnterFullscreen:)])
        [self.delegate videoViewWillEnterFullscreen:self];

    NSScreen *screen = self.window.screen ?: [NSScreen mainScreen];
    NSDictionary *opts = @{
        NSFullScreenModeAllScreens: @NO,
        NSFullScreenModeApplicationPresentationOptions:
            @(NSApplicationPresentationAutoHideDock | NSApplicationPresentationAutoHideMenuBar)
    };
    if ([self enterFullScreenMode:screen withOptions:opts]) {
        self.fullscreen = YES;
        [self setNeedsDisplay:YES];
        [self displayIfNeeded];
        /* Bounds settle after the fullscreen transition — re-letterbox. */
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf setNeedsDisplay:YES];
            [weakSelf displayIfNeeded];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf setNeedsDisplay:YES];
            [weakSelf displayIfNeeded];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf setNeedsDisplay:YES];
            [weakSelf displayIfNeeded];
        });
    } else if ([self.delegate respondsToSelector:@selector(videoViewDidExitFullscreen:)]) {
        /* enter failed — clear the frozen-layout flag taken in willEnter. */
        [self.delegate videoViewDidExitFullscreen:self];
    }
}

- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == 53 /* Escape */ && self.isFullscreen) {
        [self toggleFullscreen];
        return;
    }
    [super keyDown:event];
}

- (void)mouseDown:(NSEvent *)event {
    if (event.clickCount == 2) {
        [self toggleFullscreen];
        return;
    }
    [super mouseDown:event];
}

@end
