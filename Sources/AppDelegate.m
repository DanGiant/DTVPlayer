#import "AppDelegate.h"
#import "MainViewController.h"

@interface AppDelegate ()
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) MainViewController *mainVC;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.mainVC = [[MainViewController alloc] init];
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1100, 680)
                                              styleMask:NSWindowStyleMaskTitled |
                                                        NSWindowStyleMaskClosable |
                                                        NSWindowStyleMaskMiniaturizable |
                                                        NSWindowStyleMaskResizable
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"DTVPlayer — DCDTV330";
    self.window.contentViewController = self.mainVC;
    self.window.minSize = NSMakeSize(720, 480);
    /* Green button → native fullscreen; title-bar double-click still zooms. */
    self.window.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
    /* Restore last frame; center only on first launch. */
    if (![self.window setFrameUsingName:@"DTVPlayer.MainWindow"])
        [self.window center];
    [self.window setFrameAutosaveName:@"DTVPlayer.MainWindow"];
    [self.window makeKeyAndOrderFront:nil];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    [self.mainVC persistLayoutPreferences];
    [self.window saveFrameUsingName:@"DTVPlayer.MainWindow"];
    return NSTerminateNow;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [self.mainVC persistLayoutPreferences];
    [self.window saveFrameUsingName:@"DTVPlayer.MainWindow"];
}

@end
