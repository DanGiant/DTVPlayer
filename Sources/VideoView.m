#import "VideoView.h"

@interface VideoView ()
@property (nonatomic, strong, nullable) NSImage *currentImage;
@property (nonatomic, assign) CGFloat displayAspect; /* width/height for letterbox; 0 = use image size */
@property (nonatomic, assign, readwrite, getter=isFullscreen) BOOL fullscreen;
@end

@implementation VideoView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = NSColor.blackColor.CGColor;
        [self setPostsFrameChangedNotifications:YES];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onFrameChanged:)
                                                     name:NSViewFrameDidChangeNotification
                                                   object:self];
        _displayAspect = 0;
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)onFrameChanged:(NSNotification *)note {
    (void)note;
    [self setNeedsDisplay:YES];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self setNeedsDisplay:YES];
}

- (void)layout {
    [super layout];
    [self setNeedsDisplay:YES];
}

- (BOOL)acceptsFirstResponder {
    return YES;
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
        self.displayAspect = dar;
        [self setNeedsDisplay:YES];
    });
}

- (void)clearFrame {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.currentImage = nil;
        self.displayAspect = 0;
        [self setNeedsDisplay:YES];
    });
}

- (NSRect)letterboxRectForBounds:(NSRect)bounds {
    if (!self.currentImage) return NSZeroRect;
    NSSize img = self.currentImage.size;
    if (img.width < 1 || img.height < 1) return NSZeroRect;

    CGFloat aspect = self.displayAspect;
    if (aspect < 0.05)
        aspect = img.width / img.height;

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

- (NSMenu *)menuForEvent:(NSEvent *)event {
    (void)event;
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
    [menu addItem:fs];
    return menu;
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
