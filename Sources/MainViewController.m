#import "MainViewController.h"
#import "DeviceManager.h"
#import "ChannelStore.h"
#import "ChannelScanner.h"
#import "TSPlayer.h"
#import "TSPATParser.h"
#import "VideoView.h"
#import "Channel.h"
#import "FrequencyMux.h"
#import "DTVLog.h"

static NSString * const kUDMediaListWidth = @"DTVPlayer.mediaListWidth";
static NSString * const kUDLogPaneHeight = @"DTVPlayer.logPaneHeight";

@interface MainViewController () <DeviceManagerDelegate, ChannelScannerDelegate, TSPlayerDelegate,
    VideoViewDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSplitViewDelegate>

@property (nonatomic, strong) DeviceManager *deviceManager;
@property (nonatomic, strong) ChannelStore *channelStore;
@property (nonatomic, strong) ChannelScanner *scanner;
@property (nonatomic, strong) TSPlayer *player;

@property (nonatomic, strong) NSTextField *deviceLabel;
@property (nonatomic, strong) NSButton *findButton;
@property (nonatomic, strong) NSButton *scanButton;
@property (nonatomic, strong) NSButton *scanFreqButton;
@property (nonatomic, strong) NSButton *stopScanButton;
@property (nonatomic, strong) NSButton *saveButton;
@property (nonatomic, strong) NSButton *playButton;
@property (nonatomic, strong) NSButton *stopPlayButton;
@property (nonatomic, strong) NSButton *recordButton;
@property (nonatomic, strong) NSButton *prevButton;
@property (nonatomic, strong) NSButton *nextButton;
@property (nonatomic, strong) NSTextField *volumeLabel;
@property (nonatomic, strong) NSSlider *volumeSlider;
@property (nonatomic, strong) NSButton *clearLogButton;
@property (nonatomic, strong) NSSegmentedControl *logModeControl;
@property (nonatomic, strong) NSProgressIndicator *progress;
@property (nonatomic, strong) NSTextField *scanStatusLabel;
@property (nonatomic, strong) NSTextField *signalLabel;
@property (nonatomic, strong) NSOutlineView *outlineView;
@property (nonatomic, strong) NSView *mediaHost;       /* right pane: video or radio */
@property (nonatomic, strong) VideoView *videoView;
@property (nonatomic, strong) NSView *radioPane;
@property (nonatomic, strong) NSImageView *radioIconView;
@property (nonatomic, strong) NSTextField *radioLabel;
@property (nonatomic, strong) NSTextField *playerStatusLabel;
@property (nonatomic, strong) NSTextField *logTitleLabel;
@property (nonatomic, strong) NSScrollView *logScroll;
@property (nonatomic, strong) NSTextView *logTextView;
@property (nonatomic, strong) NSSplitView *mainSplit;   /* top content | bottom log */
@property (nonatomic, strong) NSSplitView *mediaSplit;  /* left list | right video */

@property (nonatomic, copy) NSArray<FrequencyMux *> *displayMuxes;
@property (nonatomic, assign) NSInteger flatChannelIndex; /* index in flattened channel list */
@property (nonatomic, assign) NSUInteger logLineCount;
@property (nonatomic, assign) DTVLogMode logMode;
/** Single-freq scan: results shown but not written until user hits 保存频道. */
@property (nonatomic, assign) BOOL pendingUnsavedScanMerge;

/** Fixed pane sizes — window resize must not change these; only divider drag does. */
@property (nonatomic, assign) CGFloat preferredListWidth;
@property (nonatomic, assign) CGFloat preferredLogHeight;
@property (nonatomic, assign) BOOL applyingSplitLayout;
/** While video is fullscreen (or restoring), ignore split resize → don't clobber prefs. */
@property (nonatomic, assign) BOOL layoutFrozenForFullscreen;
/** Window whose geometry notifications we currently observe. */
@property (nonatomic, weak) NSWindow *geometryObservedWindow;

@end

@implementation MainViewController

- (void)loadView {
    self.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 1100, 780)];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.deviceManager = [[DeviceManager alloc] init];
    self.deviceManager.delegate = self;
    self.channelStore = [[ChannelStore alloc] init];
    self.scanner = [[ChannelScanner alloc] initWithDeviceManager:self.deviceManager];
    self.scanner.delegate = self;
    self.player = [[TSPlayer alloc] initWithDeviceManager:self.deviceManager];
    self.player.delegate = self;
    self.scanner.previewPlayer = self.player;
    self.scanner.previewDuringScan = YES;
    self.scanner.previewDuration = 3.0;
    self.displayMuxes = self.channelStore.muxes;
    self.flatChannelIndex = -1;
    self.logMode = (DTVLogMode)[[NSUserDefaults standardUserDefaults] integerForKey:kDTVLogModeDefaultsKey];
    if (self.logMode != DTVLogModeUser && self.logMode != DTVLogModeDeveloper)
        self.logMode = DTVLogModeUser;

    [self buildUI];
    self.player.videoView = self.videoView;
    [self reloadOutline];
    [self updateLogChrome];
    [self updateRecordButton];
    [self updateVolumeControls];
    [self appendUserLog:@"就绪。选择频道后即可播放。"];
    [self appendDevLog:@"开发日志已启用时可查看搜台/播放管线细节（USB、TS、demux、解码错误等）。"];
    [self.deviceManager findDevice];
}

#pragma mark - UI

- (NSButton *)button:(NSString *)title action:(SEL)action {
    NSButton *b = [NSButton buttonWithTitle:title target:self action:action];
    b.bezelStyle = NSBezelStyleRounded;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    return b;
}

- (NSTextField *)label:(NSString *)text bold:(BOOL)bold {
    NSTextField *t = [NSTextField labelWithString:text];
    t.translatesAutoresizingMaskIntoConstraints = NO;
    if (bold) t.font = [NSFont boldSystemFontOfSize:13];
    return t;
}

- (void)buildUI {
    NSView *root = self.view;

    self.deviceLabel = [self label:@"设备: —" bold:YES];
    self.findButton = [self button:@"搜索电视棒" action:@selector(onFind:)];
    self.scanButton = [self button:@"搜索电视台" action:@selector(onScan:)];
    self.scanFreqButton = [self button:@"指定频点" action:@selector(onScanFrequency:)];
    self.scanFreqButton.toolTip = @"只搜一个频点；结果不自动保存，需点「保存频道」合并";
    self.stopScanButton = [self button:@"停止搜索" action:@selector(onStopScan:)];
    self.saveButton = [self button:@"保存频道" action:@selector(onSave:)];
    self.playButton = [self button:@"播放" action:@selector(onPlay:)];
    self.stopPlayButton = [self button:@"停止播放" action:@selector(onStopPlay:)];
    self.recordButton = [self button:@"录像" action:@selector(onRecord:)];
    self.recordButton.toolTip = @"录制当前节目 MPEG-TS 到 ~/Downloads/DTVPlayer/";
    self.prevButton = [self button:@"上一台" action:@selector(onPrev:)];
    self.nextButton = [self button:@"下一台" action:@selector(onNext:)];
    self.volumeLabel = [self label:@"音量" bold:NO];
    self.volumeSlider = [[NSSlider alloc] initWithFrame:NSZeroRect];
    self.volumeSlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.volumeSlider.minValue = 0.0;
    self.volumeSlider.maxValue = 1.0;
    self.volumeSlider.doubleValue = 1.0;
    self.volumeSlider.continuous = YES;
    self.volumeSlider.target = self;
    self.volumeSlider.action = @selector(onVolumeChanged:);
    self.volumeSlider.toolTip = @"播放音量（仅播放电视/广播时可用）";
    [self.volumeSlider.widthAnchor constraintEqualToConstant:120].active = YES;
    self.clearLogButton = [self button:@"清空日志" action:@selector(onClearLog:)];
    self.logModeControl = [NSSegmentedControl segmentedControlWithLabels:@[@"用户", @"开发"]
                                                            trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                  target:self
                                                                  action:@selector(onLogModeChanged:)];
    self.logModeControl.translatesAutoresizingMaskIntoConstraints = NO;
    self.logModeControl.selectedSegment = (self.logMode == DTVLogModeDeveloper) ? 1 : 0;
    self.logModeControl.toolTip = @"用户：简明状态；开发：详细操作与管线诊断";

    self.progress = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progress.translatesAutoresizingMaskIntoConstraints = NO;
    self.progress.style = NSProgressIndicatorStyleBar;
    self.progress.minValue = 0;
    self.progress.maxValue = 1;
    self.progress.doubleValue = 0;
    self.progress.indeterminate = NO;

    self.scanStatusLabel = [self label:@"搜台状态: 空闲" bold:NO];
    self.signalLabel = [self label:@"信号: —" bold:NO];
    self.playerStatusLabel = [self label:@"播放: 停止" bold:NO];
    self.logTitleLabel = [self label:@"状态日志" bold:YES];

    /* --- Program list --- */
    NSScrollView *listScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    listScroll.translatesAutoresizingMaskIntoConstraints = NO;
    listScroll.hasVerticalScroller = YES;
    listScroll.borderType = NSBezelBorder;
    listScroll.autohidesScrollers = YES;

    self.outlineView = [[NSOutlineView alloc] initWithFrame:NSZeroRect];
    NSTableColumn *c0 = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    c0.title = @"频点 / 节目";
    c0.width = 180;
    c0.minWidth = 80;
    NSTableColumn *c1 = [[NSTableColumn alloc] initWithIdentifier:@"info"];
    c1.title = @"信息";
    c1.width = 70;
    c1.minWidth = 40;
    NSTableColumn *c2 = [[NSTableColumn alloc] initWithIdentifier:@"signal"];
    c2.title = @"信号";
    c2.width = 50;
    c2.minWidth = 36;
    NSTableColumn *c3 = [[NSTableColumn alloc] initWithIdentifier:@"snr"];
    c3.title = @"SNR";
    c3.width = 45;
    c3.minWidth = 36;
    [self.outlineView addTableColumn:c0];
    [self.outlineView addTableColumn:c1];
    [self.outlineView addTableColumn:c2];
    [self.outlineView addTableColumn:c3];
    self.outlineView.outlineTableColumn = c0;
    self.outlineView.dataSource = self;
    self.outlineView.delegate = self;
    self.outlineView.allowsEmptySelection = YES;
    self.outlineView.allowsMultipleSelection = NO;
    self.outlineView.indentationPerLevel = 14;
    self.outlineView.autosaveExpandedItems = NO;
    /* Persist column widths across launches */
    self.outlineView.autosaveName = @"DTVPlayer.channelOutline";
    self.outlineView.autosaveTableColumns = YES;
    listScroll.documentView = self.outlineView;

    self.videoView = [[VideoView alloc] initWithFrame:NSZeroRect];
    self.videoView.wantsLayer = YES;
    self.videoView.layer.cornerRadius = 2;
    self.videoView.delegate = self;
    self.videoView.hidden = YES;
    /* autoresizing (not AL) — hide/show after radio must not leave a stale frame. */
    self.videoView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    self.radioPane = [[NSView alloc] initWithFrame:NSZeroRect];
    self.radioPane.wantsLayer = YES;
    self.radioPane.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;
    self.radioPane.layer.cornerRadius = 2;
    self.radioPane.hidden = YES;
    self.radioPane.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    NSImage *radioImg = [NSImage imageNamed:@"radio-placeholder"];
    if (!radioImg) {
        NSString *path = [[NSBundle mainBundle] pathForResource:@"radio-placeholder" ofType:@"png"];
        if (path) radioImg = [[NSImage alloc] initWithContentsOfFile:path];
    }
    if (!radioImg) {
        if (@available(macOS 11.0, *)) {
            radioImg = [NSImage imageWithSystemSymbolName:@"radio"
                                accessibilityDescription:@"广播"];
        }
    }
    self.radioIconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    self.radioIconView.translatesAutoresizingMaskIntoConstraints = NO;
    self.radioIconView.image = radioImg;
    self.radioIconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    self.radioIconView.editable = NO;

    self.radioLabel = [NSTextField labelWithString:@"广播节目"];
    self.radioLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.radioLabel.alignment = NSTextAlignmentCenter;
    self.radioLabel.font = [NSFont systemFontOfSize:15 weight:NSFontWeightMedium];
    self.radioLabel.textColor = NSColor.secondaryLabelColor;

    [self.radioPane addSubview:self.radioIconView];
    [self.radioPane addSubview:self.radioLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.radioIconView.centerXAnchor constraintEqualToAnchor:self.radioPane.centerXAnchor],
        [self.radioIconView.centerYAnchor constraintEqualToAnchor:self.radioPane.centerYAnchor constant:-18],
        [self.radioIconView.widthAnchor constraintEqualToConstant:128],
        [self.radioIconView.heightAnchor constraintEqualToConstant:128],
        [self.radioLabel.topAnchor constraintEqualToAnchor:self.radioIconView.bottomAnchor constant:12],
        [self.radioLabel.centerXAnchor constraintEqualToAnchor:self.radioPane.centerXAnchor],
        [self.radioLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.radioPane.leadingAnchor constant:16],
        [self.radioLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.radioPane.trailingAnchor constant:-16],
    ]];

    /* Right-click on radio pane: stop only (no video commands). */
    NSMenu *radioMenu = [[NSMenu alloc] initWithTitle:@"广播"];
    NSMenuItem *stopRadio = [[NSMenuItem alloc] initWithTitle:@"停止播放"
                                                       action:@selector(onStopPlay:)
                                                keyEquivalent:@""];
    stopRadio.target = self;
    [radioMenu addItem:stopRadio];
    self.radioPane.menu = radioMenu;

    self.mediaHost = [[NSView alloc] initWithFrame:NSZeroRect];
    self.mediaHost.translatesAutoresizingMaskIntoConstraints = NO;
    self.mediaHost.wantsLayer = YES;
    self.mediaHost.layer.backgroundColor = NSColor.controlBackgroundColor.CGColor;
    self.mediaHost.layer.cornerRadius = 2;
    /* Frame-based fill of mediaHost — NSSplitView resizes the host by frame. */
    self.videoView.frame = self.mediaHost.bounds;
    self.radioPane.frame = self.mediaHost.bounds;
    [self.mediaHost addSubview:self.videoView];
    [self.mediaHost addSubview:self.radioPane];

    /* Horizontal: list | media host (drag divider to resize; video redraws on resize) */
    self.mediaSplit = [[NSSplitView alloc] initWithFrame:NSZeroRect];
    self.mediaSplit.translatesAutoresizingMaskIntoConstraints = NO;
    self.mediaSplit.vertical = YES;
    self.mediaSplit.dividerStyle = NSSplitViewDividerStyleThin;
    self.mediaSplit.delegate = self;
    /* Manual UserDefaults persistence — system autosave fights Auto Layout. */
    [self.mediaSplit addArrangedSubview:listScroll];
    [self.mediaSplit addArrangedSubview:self.mediaHost];
    /* Higher holding priority → keep width when the window is resized */
    [self.mediaSplit setHoldingPriority:NSLayoutPriorityDefaultHigh forSubviewAtIndex:0];
    [self.mediaSplit setHoldingPriority:NSLayoutPriorityDefaultLow forSubviewAtIndex:1];

    NSStackView *playRow = [NSStackView stackViewWithViews:@[
        self.prevButton, self.playButton, self.stopPlayButton, self.recordButton, self.nextButton,
        self.volumeLabel, self.volumeSlider, self.playerStatusLabel]];
    playRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    playRow.spacing = 8;
    playRow.alignment = NSLayoutAttributeCenterY;
    playRow.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *upperPane = [[NSView alloc] initWithFrame:NSZeroRect];
    upperPane.translatesAutoresizingMaskIntoConstraints = NO;
    [upperPane addSubview:self.mediaSplit];
    [upperPane addSubview:playRow];
    [NSLayoutConstraint activateConstraints:@[
        [self.mediaSplit.topAnchor constraintEqualToAnchor:upperPane.topAnchor],
        [self.mediaSplit.leadingAnchor constraintEqualToAnchor:upperPane.leadingAnchor],
        [self.mediaSplit.trailingAnchor constraintEqualToAnchor:upperPane.trailingAnchor],
        [self.mediaSplit.bottomAnchor constraintEqualToAnchor:playRow.topAnchor constant:-8],

        [playRow.leadingAnchor constraintEqualToAnchor:upperPane.leadingAnchor],
        [playRow.trailingAnchor constraintLessThanOrEqualToAnchor:upperPane.trailingAnchor],
        [playRow.bottomAnchor constraintEqualToAnchor:upperPane.bottomAnchor],
        [playRow.heightAnchor constraintEqualToConstant:28],
    ]];

    /* Log pane */
    self.logScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.logScroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.logScroll.hasVerticalScroller = YES;
    self.logScroll.hasHorizontalScroller = YES;
    self.logScroll.autohidesScrollers = YES;
    self.logScroll.borderType = NSBezelBorder;
    self.logScroll.drawsBackground = YES;

    self.logTextView = [[NSTextView alloc] initWithFrame:NSZeroRect];
    self.logTextView.editable = NO;
    self.logTextView.selectable = YES;
    self.logTextView.richText = NO;
    self.logTextView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.logTextView.textColor = NSColor.labelColor;
    self.logTextView.backgroundColor = NSColor.textBackgroundColor;
    self.logTextView.autoresizingMask = NSViewWidthSizable;
    self.logTextView.minSize = NSMakeSize(0, 0);
    self.logTextView.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    self.logTextView.verticallyResizable = YES;
    self.logTextView.horizontallyResizable = YES;
    self.logTextView.textContainer.containerSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    self.logTextView.textContainer.widthTracksTextView = NO;
    self.logScroll.documentView = self.logTextView;

    NSStackView *logHeader = [NSStackView stackViewWithViews:@[self.logTitleLabel, self.logModeControl, self.clearLogButton]];
    logHeader.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    logHeader.spacing = 12;
    logHeader.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *logPane = [[NSView alloc] initWithFrame:NSZeroRect];
    logPane.translatesAutoresizingMaskIntoConstraints = NO;
    [logPane addSubview:logHeader];
    [logPane addSubview:self.logScroll];
    [NSLayoutConstraint activateConstraints:@[
        [logHeader.topAnchor constraintEqualToAnchor:logPane.topAnchor],
        [logHeader.leadingAnchor constraintEqualToAnchor:logPane.leadingAnchor],
        [logHeader.trailingAnchor constraintLessThanOrEqualToAnchor:logPane.trailingAnchor],

        [self.logScroll.topAnchor constraintEqualToAnchor:logHeader.bottomAnchor constant:4],
        [self.logScroll.leadingAnchor constraintEqualToAnchor:logPane.leadingAnchor],
        [self.logScroll.trailingAnchor constraintEqualToAnchor:logPane.trailingAnchor],
        [self.logScroll.bottomAnchor constraintEqualToAnchor:logPane.bottomAnchor],
    ]];

    /* Vertical: upper (list+video) | log (drag divider to resize log height) */
    self.mainSplit = [[NSSplitView alloc] initWithFrame:NSZeroRect];
    self.mainSplit.translatesAutoresizingMaskIntoConstraints = NO;
    self.mainSplit.vertical = NO;
    self.mainSplit.dividerStyle = NSSplitViewDividerStyleThin;
    self.mainSplit.delegate = self;
    [self.mainSplit addArrangedSubview:upperPane];
    [self.mainSplit addArrangedSubview:logPane];
    [self.mainSplit setHoldingPriority:NSLayoutPriorityDefaultLow forSubviewAtIndex:0];
    [self.mainSplit setHoldingPriority:NSLayoutPriorityDefaultHigh forSubviewAtIndex:1];

    NSStackView *top = [NSStackView stackViewWithViews:@[self.deviceLabel, self.findButton, self.scanButton, self.scanFreqButton, self.stopScanButton, self.saveButton]];
    top.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    top.spacing = 8;
    top.translatesAutoresizingMaskIntoConstraints = NO;

    [root addSubview:top];
    [root addSubview:self.progress];
    [root addSubview:self.scanStatusLabel];
    [root addSubview:self.signalLabel];
    [root addSubview:self.mainSplit];

    [NSLayoutConstraint activateConstraints:@[
        [top.topAnchor constraintEqualToAnchor:root.topAnchor constant:12],
        [top.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [top.trailingAnchor constraintLessThanOrEqualToAnchor:root.trailingAnchor constant:-12],

        [self.progress.topAnchor constraintEqualToAnchor:top.bottomAnchor constant:8],
        [self.progress.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [self.progress.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [self.progress.heightAnchor constraintEqualToConstant:12],

        [self.scanStatusLabel.topAnchor constraintEqualToAnchor:self.progress.bottomAnchor constant:6],
        [self.scanStatusLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [self.signalLabel.centerYAnchor constraintEqualToAnchor:self.scanStatusLabel.centerYAnchor],
        [self.signalLabel.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],

        [self.mainSplit.topAnchor constraintEqualToAnchor:self.scanStatusLabel.bottomAnchor constant:8],
        [self.mainSplit.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [self.mainSplit.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [self.mainSplit.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-12],
    ]];

    /* Drop stale system split autosave (conflicts with Auto Layout). */
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud removeObjectForKey:@"NSSplitView Subview Frames DTVPlayer.mainSplit"];
    [ud removeObjectForKey:@"NSSplitView Subview Frames DTVPlayer.mediaSplit"];

    CGFloat savedList = [ud doubleForKey:kUDMediaListWidth];
    CGFloat savedLog = [ud doubleForKey:kUDLogPaneHeight];
    self.preferredListWidth = (savedList >= 180.0 && savedList <= 800.0) ? savedList : 280.0;
    self.preferredLogHeight = (savedLog >= 100.0 && savedLog <= 600.0) ? savedLog : 160.0;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self applyPreferredSplitPositions];
        [self syncMediaOverlaysToHost];
        [self.videoView setNeedsDisplay:YES];
    });
}

- (void)applyPreferredSplitPositions {
    if (!self.mediaSplit.window) return;
    self.applyingSplitLayout = YES;

    [self.view layoutSubtreeIfNeeded];
    CGFloat mediaW = NSWidth(self.mediaSplit.bounds);
    CGFloat mainH = NSHeight(self.mainSplit.bounds);

    if (mediaW > 200 && self.mediaSplit.arrangedSubviews.count >= 2) {
        CGFloat listW = MAX(180, MIN(self.preferredListWidth, mediaW * 0.55));
        listW = MIN(listW, mediaW - 200);
        [self.mediaSplit setPosition:listW ofDividerAtIndex:0];
    }
    if (mainH > 200 && self.mainSplit.arrangedSubviews.count >= 2) {
        CGFloat logH = MAX(100, MIN(self.preferredLogHeight, mainH * 0.45));
        CGFloat topH = mainH - logH - self.mainSplit.dividerThickness;
        if (topH >= 120)
            [self.mainSplit setPosition:topH ofDividerAtIndex:0];
    }

    self.applyingSplitLayout = NO;
    [self syncMediaOverlaysToHost];
}

- (void)captureSplitPreferencesFromViews {
    if (self.mediaSplit.arrangedSubviews.count >= 1) {
        CGFloat listW = NSWidth(self.mediaSplit.arrangedSubviews[0].frame);
        if (listW >= 180 && listW <= 900)
            self.preferredListWidth = listW;
    }
    if (self.mainSplit.arrangedSubviews.count >= 2) {
        CGFloat logH = NSHeight(self.mainSplit.arrangedSubviews[1].frame);
        if (logH >= 80 && logH <= 800)
            self.preferredLogHeight = logH;
    }
}

- (void)persistLayoutPreferences {
    if (self.applyingSplitLayout || self.layoutFrozenForFullscreen) return;
    [self captureSplitPreferencesFromViews];

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setDouble:self.preferredListWidth forKey:kUDMediaListWidth];
    [ud setDouble:self.preferredLogHeight forKey:kUDLogPaneHeight];
    [ud synchronize];
}

#pragma mark - Split view

- (CGFloat)splitView:(NSSplitView *)splitView constrainMinCoordinate:(CGFloat)proposedMinimumPosition ofSubviewAt:(NSInteger)dividerIndex {
    if (splitView == self.mediaSplit)
        return 180;
    if (splitView == self.mainSplit)
        return 160;
    return proposedMinimumPosition;
}

- (CGFloat)splitView:(NSSplitView *)splitView constrainMaxCoordinate:(CGFloat)proposedMaximumPosition ofSubviewAt:(NSInteger)dividerIndex {
    if (splitView == self.mediaSplit)
        return MAX(180, NSWidth(splitView.bounds) - 200);
    if (splitView == self.mainSplit)
        return MAX(160, NSHeight(splitView.bounds) - 100);
    return proposedMaximumPosition;
}

/** Keep list width / log height stable when the window itself is resized. */
- (BOOL)splitView:(NSSplitView *)splitView shouldAdjustSizeOfSubview:(NSView *)view {
    if (splitView == self.mediaSplit &&
        splitView.arrangedSubviews.count >= 1 &&
        view == splitView.arrangedSubviews[0])
        return NO;
    if (splitView == self.mainSplit &&
        splitView.arrangedSubviews.count >= 2 &&
        view == splitView.arrangedSubviews[1])
        return NO;
    return YES;
}

- (void)splitViewDidResizeSubviews:(NSNotification *)notification {
    (void)notification;
    /* Window edge-drag: intermediate frames would corrupt saved list/log sizes.
     * Divider drags do not set window.inLiveResize, so prefs still update. */
    NSWindow *w = self.view.window;
    if (!self.applyingSplitLayout && !self.layoutFrozenForFullscreen &&
        !(w && w.inLiveResize))
        [self persistLayoutPreferences];
    [self refreshVideoLetterbox];
}

#pragma mark - Window geometry → video layout

- (void)installWindowGeometryObservers {
    NSWindow *w = self.view.window;
    if (!w || w == self.geometryObservedWindow)
        return;
    [self uninstallWindowGeometryObservers];
    self.geometryObservedWindow = w;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self
           selector:@selector(onMainWindowDidResize:)
               name:NSWindowDidResizeNotification
             object:w];
    [nc addObserver:self
           selector:@selector(onMainWindowDidMove:)
               name:NSWindowDidMoveNotification
             object:w];
    [nc addObserver:self
           selector:@selector(onMainWindowBackingChanged:)
               name:NSWindowDidChangeBackingPropertiesNotification
             object:w];
    [nc addObserver:self
           selector:@selector(onMainWindowFullscreenChanged:)
               name:NSWindowDidEnterFullScreenNotification
             object:w];
    [nc addObserver:self
           selector:@selector(onMainWindowFullscreenChanged:)
               name:NSWindowDidExitFullScreenNotification
             object:w];
}

- (void)uninstallWindowGeometryObservers {
    NSWindow *w = self.geometryObservedWindow;
    if (!w)
        return;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc removeObserver:self name:NSWindowDidResizeNotification object:w];
    [nc removeObserver:self name:NSWindowDidMoveNotification object:w];
    [nc removeObserver:self name:NSWindowDidChangeBackingPropertiesNotification object:w];
    [nc removeObserver:self name:NSWindowDidEnterFullScreenNotification object:w];
    [nc removeObserver:self name:NSWindowDidExitFullScreenNotification object:w];
    self.geometryObservedWindow = nil;
}

/**
 * Never force split positions here — that fights NSSplitView live resize and
 * prevents the video pane from absorbing window size changes. Letterbox only;
 * shouldAdjustSizeOfSubview keeps list/log fixed.
 */
- (void)onMainWindowDidResize:(NSNotification *)note {
    (void)note;
    if (self.layoutFrozenForFullscreen)
        return;
    [self refreshVideoLetterbox];
    /* Title-bar zoom is not a live-resize session; coalesce a prefs snap. */
    NSWindow *w = self.geometryObservedWindow;
    if (w && !w.inLiveResize)
        [self schedulePreferredSplitSnap];
}

- (void)onMainWindowDidMove:(NSNotification *)note {
    (void)note;
    if (self.layoutFrozenForFullscreen)
        return;
    [self refreshVideoLetterbox];
}

- (void)onMainWindowBackingChanged:(NSNotification *)note {
    (void)note;
    [self refreshVideoLetterbox];
}

- (void)onMainWindowFullscreenChanged:(NSNotification *)note {
    (void)note;
    if (self.layoutFrozenForFullscreen)
        return;
    [self schedulePreferredSplitSnap];
    [self refreshVideoLetterbox];
}

/** Coalesce zoom/fullscreen snaps so we don't fight an in-progress edge drag. */
- (void)schedulePreferredSplitSnap {
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(performPreferredSplitSnap)
                                               object:nil];
    [self performSelector:@selector(performPreferredSplitSnap)
               withObject:nil
               afterDelay:0.05];
}

- (void)performPreferredSplitSnap {
    if (self.layoutFrozenForFullscreen)
        return;
    if (self.view.window.inLiveResize) {
        [self schedulePreferredSplitSnap];
        return;
    }
    [self applyPreferredSplitPositions];
    [self refreshVideoLetterbox];
}

- (void)refreshVideoLetterbox {
    if (self.videoView.hidden && !self.videoView.isFullscreen &&
        ![self.videoView isInFullScreenMode])
        return;
    /* Keep overlay frames matched while the split/window is resizing. */
    if (!self.videoView.isFullscreen && ![self.videoView isInFullScreenMode])
        [self syncMediaOverlaysToHost];
    [self.videoView setNeedsDisplay:YES];
    if (self.view.window.inLiveResize || self.videoView.inLiveResize)
        [self.videoView displayIfNeeded];
}

#pragma mark - Helpers

- (NSArray<Channel *> *)flatChannels {
    NSMutableArray *all = [NSMutableArray array];
    for (FrequencyMux *mux in self.displayMuxes)
        [all addObjectsFromArray:mux.channels];
    return all;
}

- (NSUInteger)totalChannelCount {
    NSUInteger n = 0;
    for (FrequencyMux *mux in self.displayMuxes)
        n += mux.channels.count;
    return n;
}

- (void)reloadOutline {
    [self.outlineView reloadData];
    for (FrequencyMux *mux in self.displayMuxes)
        [self.outlineView expandItem:mux];
}

- (void)selectChannelInOutline:(Channel *)channel {
    if (!channel) return;
    FrequencyMux *parent = nil;
    for (FrequencyMux *mux in self.displayMuxes) {
        if (mux.frequencyHz == channel.frequencyHz) {
            parent = mux;
            break;
        }
    }
    if (!parent) return;
    [self.outlineView expandItem:parent];
    NSInteger row = [self.outlineView rowForItem:channel];
    if (row < 0) {
        /* Channel instance may differ; find by identity fields. */
        for (Channel *c in parent.channels) {
            if (c.serviceId == channel.serviceId && c.videoPid == channel.videoPid) {
                row = [self.outlineView rowForItem:c];
                channel = c;
                break;
            }
        }
    }
    if (row >= 0) {
        [self.outlineView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
        [self.outlineView scrollRowToVisible:row];
    }
    NSArray<Channel *> *flat = [self flatChannels];
    NSUInteger idx = [flat indexOfObjectIdenticalTo:channel];
    if (idx == NSNotFound) {
        idx = [flat indexOfObjectPassingTest:^BOOL(Channel *obj, NSUInteger i, BOOL *stop) {
            return obj.frequencyHz == channel.frequencyHz && obj.serviceId == channel.serviceId;
        }];
    }
    if (idx != NSNotFound)
        self.flatChannelIndex = (NSInteger)idx;
}

#pragma mark - Play log

- (void)updateLogChrome {
    BOOL dev = (self.logMode == DTVLogModeDeveloper);
    self.logTitleLabel.stringValue = dev ? @"开发日志（详细操作/状态）" : @"状态日志";
    self.logModeControl.selectedSegment = dev ? 1 : 0;
}

- (BOOL)shouldShowLogLevel:(DTVLogLevel)level {
    if (level == DTVLogLevelUser) return YES;
    return self.logMode == DTVLogModeDeveloper;
}

- (void)appendLog:(NSString *)message level:(DTVLogLevel)level {
    if (message.length == 0) return;
    if (![self shouldShowLogLevel:level]) return;

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"HH:mm:ss.SSS";
    NSString *prefix = (level == DTVLogLevelDeveloper) ? @"[DEV] " : @"";
    NSString *line = [NSString stringWithFormat:@"[%@] %@%@\n",
                      [fmt stringFromDate:[NSDate date]], prefix, message];

    NSTextView *tv = self.logTextView;
    if (!tv) return;

    BOOL stickToBottom = YES;
    NSClipView *clip = self.logScroll.contentView;
    if (clip) {
        CGFloat maxY = MAX(0, tv.bounds.size.height - clip.bounds.size.height);
        stickToBottom = (clip.bounds.origin.y >= maxY - 8);
    }

    NSColor *color = (level == DTVLogLevelDeveloper)
        ? [NSColor secondaryLabelColor]
        : [NSColor labelColor];

    [tv.textStorage appendAttributedString:
     [[NSAttributedString alloc] initWithString:line
                                     attributes:@{
         NSFontAttributeName: tv.font ?: [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular],
         NSForegroundColorAttributeName: color
     }]];
    self.logLineCount++;

    if (self.logLineCount > 800) {
        NSString *all = tv.string ?: @"";
        NSArray<NSString *> *lines = [all componentsSeparatedByString:@"\n"];
        if (lines.count > 400) {
            NSString *trimmed = [[[lines subarrayWithRange:NSMakeRange(lines.count - 400, 400)]
                                  componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
            tv.string = trimmed;
            self.logLineCount = 400;
        }
    }

    if (stickToBottom) {
        [tv scrollRangeToVisible:NSMakeRange(tv.string.length, 0)];
    }
}

- (void)appendUserLog:(NSString *)message {
    [self appendLog:message level:DTVLogLevelUser];
}

- (void)appendDevLog:(NSString *)message {
    [self appendLog:message level:DTVLogLevelDeveloper];
}

- (void)onLogModeChanged:(id)sender {
    DTVLogMode mode = (self.logModeControl.selectedSegment == 1)
        ? DTVLogModeDeveloper : DTVLogModeUser;
    if (mode == self.logMode) return;
    self.logMode = mode;
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:kDTVLogModeDefaultsKey];
    [self updateLogChrome];
    self.logTextView.string = @"";
    self.logLineCount = 0;
    if (mode == DTVLogModeDeveloper) {
        [self appendUserLog:@"已切换到开发日志：显示详细操作与管线状态。"];
    } else {
        [self appendUserLog:@"已切换到用户日志：仅显示简明状态。"];
    }
}

- (void)onClearLog:(id)sender {
    self.logTextView.string = @"";
    self.logLineCount = 0;
    [self appendUserLog:@"日志已清空。"];
}

#pragma mark - Actions

- (void)onFind:(id)sender {
    BOOL ok = [self.deviceManager findDevice];
    if (!ok) {
        [self alert:@"未找到 DCDTV330，请确认已插入 USB 电视棒。"];
        return;
    }
    if (!self.deviceManager.isWarm) {
        NSError *err = nil;
        if (![self.deviceManager loadFirmwareIfNeeded:&err]) {
            [self alert:err.localizedDescription ?: @"固件加载失败"];
        }
    }
}

- (void)onScan:(id)sender {
    if (self.scanner.isScanning) return;
    [self.player stop];
    self.pendingUnsavedScanMerge = NO;
    self.displayMuxes = @[];
    self.flatChannelIndex = -1;
    [self reloadOutline];
    [self appendUserLog:@"开始搜索频道（全频带 UHF 474–858 MHz）…"];
    [self appendDevLog:@"搜台：严格按频点升序；每频点最多短预览 1 路，避免卡在首个锁定频点"];
    [self.scanner startScan];
    self.scanStatusLabel.stringValue = @"搜台状态: 全频带自 474 MHz 起…";
}

- (void)onScanFrequency:(id)sender {
    if (self.scanner.isScanning) return;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"指定频点搜台";
    alert.informativeText = @"输入中心频率（MHz），例如 554。结果只更新列表，不会自动保存；确认后请点「保存频道」与已有结果合并。";
    [alert addButtonWithTitle:@"开始搜台"];
    [alert addButtonWithTitle:@"取消"];

    NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 200, 24)];
    input.placeholderString = @"474–858";
    input.stringValue = @"";
    alert.accessoryView = input;
    [alert layout];
    [[alert window] makeFirstResponder:input];

    if ([alert runModal] != NSAlertFirstButtonReturn)
        return;

    NSString *raw = [input.stringValue stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    raw = [raw stringByReplacingOccurrencesOfString:@"," withString:@"."];
    double mhz = raw.doubleValue;
    if (mhz < 100.0 || mhz > 900.0) {
        [self alert:@"请输入有效频率（约 474–858 MHz）"];
        return;
    }
    /* Snap to nearest 8 MHz UHF center if within 1 MHz of a table entry. */
    uint32_t freqHz = (uint32_t)(mhz * 1e6 + 0.5);
    uint32_t bw = 8000000;
    NSString *path = [[NSBundle mainBundle] pathForResource:@"Frequencies" ofType:@"json"];
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (data) {
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (json[@"bandwidth_hz"])
            bw = [json[@"bandwidth_hz"] unsignedIntValue];
        NSArray *table = json[@"frequencies_hz"];
        uint32_t best = 0;
        uint32_t bestDelta = UINT32_MAX;
        for (NSNumber *n in table) {
            uint32_t f = n.unsignedIntValue;
            uint32_t d = (f > freqHz) ? (f - freqHz) : (freqHz - f);
            if (d < bestDelta) { bestDelta = d; best = f; }
        }
        if (best > 0 && bestDelta <= 1000000)
            freqHz = best;
        (void)bw;
    }

    [self.player stop];
    /* Keep existing list; only this mux will be added/replaced. */
    self.pendingUnsavedScanMerge = YES;
    [self appendUserLog:[NSString stringWithFormat:
                         @"开始指定频点搜台：%.0f MHz（完成后需手动保存）",
                         freqHz / 1e6]];
    [self.scanner startScanAtFrequencyHz:freqHz];
    self.scanStatusLabel.stringValue =
        [NSString stringWithFormat:@"搜台状态: 指定 %.0f MHz…", freqHz / 1e6];
}

- (void)onStopScan:(id)sender {
    [self appendUserLog:@"已停止搜索"];
    [self appendDevLog:@"用户请求停止搜台（含预览中断）"];
    [self.scanner stopScan];
}

- (void)onSave:(id)sender {
    if (self.pendingUnsavedScanMerge) {
        /* Merge displayed muxes into the persistent store by frequency. */
        for (FrequencyMux *mux in self.displayMuxes)
            [self.channelStore addOrUpdateMux:mux];
        /* Also keep any store mux not currently shown (should not happen if we
         * never cleared the list — refresh display from store after save). */
    } else {
        [self.channelStore replaceAllMuxes:self.displayMuxes];
    }
    if ([self.channelStore save]) {
        self.displayMuxes = self.channelStore.muxes;
        self.pendingUnsavedScanMerge = NO;
        [self reloadOutline];
        self.scanStatusLabel.stringValue =
            [NSString stringWithFormat:@"已保存 %lu 个频点 / %lu 个频道",
             (unsigned long)self.displayMuxes.count,
             (unsigned long)[self totalChannelCount]];
        [self appendUserLog:self.scanStatusLabel.stringValue];
        [self appendDevLog:[NSString stringWithFormat:@"保存路径: %@", self.channelStore.storeURL.path]];
    } else {
        [self alert:@"保存失败"];
    }
}

- (void)onPlay:(id)sender {
    Channel *ch = [self selectedChannel];
    if (!ch) {
        [self alert:@"请先选择一个频道（展开频点后点选频道）"];
        return;
    }
    [self appendUserLog:[NSString stringWithFormat:@"正在播放：%@（%@）",
                         ch.name, ch.frequencyMHzString]];
    [self appendDevLog:[NSString stringWithFormat:@"playChannel %@ SID=%u vPID=%u aPID=%u pmt=%u",
                        ch.name, ch.serviceId, ch.videoPid, ch.audioPid, ch.pmtPid]];
    [self.player playChannel:ch];
}

- (void)onStopPlay:(id)sender {
    [self appendUserLog:@"已停止播放"];
    [self.player stop];
    [self updateRecordButton];
}

- (void)onRecord:(id)sender {
    (void)sender;
    if (self.player.isRecording) {
        [self.player stopRecording];
        [self updateRecordButton];
        return;
    }
    if (!self.player.isPlaying) {
        [self alert:@"请先播放频道，再开始录像"];
        return;
    }
    NSError *err = nil;
    if (![self.player startRecording:&err]) {
        [self alert:err.localizedDescription ?: @"无法开始录像"];
        return;
    }
    [self updateRecordButton];
}

- (void)updateRecordButton {
    BOOL rec = self.player.isRecording;
    self.recordButton.title = rec ? @"停止录像" : @"录像";
    self.recordButton.enabled = self.player.isPlaying || rec;
}

- (void)updateVolumeControls {
    BOOL on = self.player.isPlaying;
    self.volumeSlider.enabled = on;
    self.volumeLabel.enabled = on;
    self.volumeSlider.doubleValue = self.player.volume;
}

- (void)onVolumeChanged:(id)sender {
    (void)sender;
    self.player.volume = (float)self.volumeSlider.doubleValue;
}

- (void)videoViewDidRequestStop:(VideoView *)view {
    (void)view;
    [self onStopPlay:nil];
}

- (void)videoViewWillEnterFullscreen:(VideoView *)view {
    (void)view;
    /* Snapshot current divider sizes before video leaves the split (which
     * would otherwise expand the channel list and overwrite prefs). */
    [self captureSplitPreferencesFromViews];
    self.layoutFrozenForFullscreen = YES;
    [self appendDevLog:[NSString stringWithFormat:
                        @"进入全屏前布局 list=%.0f log=%.0f",
                        self.preferredListWidth, self.preferredLogHeight]];
}

- (void)videoViewDidExitFullscreen:(VideoView *)view {
    (void)view;
    [self appendDevLog:@"退出全屏，恢复分栏"];
    /* Layout may still be settling after re-insert; restore a couple of times. */
    dispatch_async(dispatch_get_main_queue(), ^{
        [self applyPreferredSplitPositions];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self applyPreferredSplitPositions];
            self.layoutFrozenForFullscreen = NO;
            [self persistLayoutPreferences];
            [self.videoView setNeedsDisplay:YES];
        });
    });
}

- (void)onPrev:(id)sender {
    NSArray<Channel *> *flat = [self flatChannels];
    if (flat.count == 0) return;
    if (self.flatChannelIndex < 0) self.flatChannelIndex = 0;
    else self.flatChannelIndex = (self.flatChannelIndex + (NSInteger)flat.count - 1) % (NSInteger)flat.count;
    Channel *ch = flat[(NSUInteger)self.flatChannelIndex];
    [self selectChannelInOutline:ch];
    [self.player playChannel:ch];
}

- (void)onNext:(id)sender {
    NSArray<Channel *> *flat = [self flatChannels];
    if (flat.count == 0) return;
    if (self.flatChannelIndex < 0) self.flatChannelIndex = 0;
    else self.flatChannelIndex = (self.flatChannelIndex + 1) % (NSInteger)flat.count;
    Channel *ch = flat[(NSUInteger)self.flatChannelIndex];
    [self selectChannelInOutline:ch];
    [self.player playChannel:ch];
}

- (Channel *)selectedChannel {
    id item = [self.outlineView itemAtRow:self.outlineView.selectedRow];
    if ([item isKindOfClass:[Channel class]]) {
        Channel *ch = (Channel *)item;
        NSArray<Channel *> *flat = [self flatChannels];
        NSUInteger idx = [flat indexOfObjectIdenticalTo:ch];
        if (idx == NSNotFound) {
            idx = [flat indexOfObjectPassingTest:^BOOL(Channel *obj, NSUInteger i, BOOL *stop) {
                return obj.frequencyHz == ch.frequencyHz && obj.serviceId == ch.serviceId;
            }];
        }
        if (idx != NSNotFound)
            self.flatChannelIndex = (NSInteger)idx;
        return ch;
    }
    /* Mux selected: play first channel if any */
    if ([item isKindOfClass:[FrequencyMux class]]) {
        FrequencyMux *mux = (FrequencyMux *)item;
        return mux.channels.firstObject;
    }
    return nil;
}

- (void)alert:(NSString *)msg {
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"DTVPlayer";
    a.informativeText = msg;
    [a addButtonWithTitle:@"确定"];
    [a runModal];
}

#pragma mark - Outline

- (NSInteger)outlineView:(NSOutlineView *)outlineView numberOfChildrenOfItem:(id)item {
    if (!item)
        return (NSInteger)self.displayMuxes.count;
    if ([item isKindOfClass:[FrequencyMux class]])
        return (NSInteger)((FrequencyMux *)item).channels.count;
    return 0;
}

- (id)outlineView:(NSOutlineView *)outlineView child:(NSInteger)index ofItem:(id)item {
    if (!item) {
        if (index < 0 || index >= (NSInteger)self.displayMuxes.count) return nil;
        return self.displayMuxes[(NSUInteger)index];
    }
    if ([item isKindOfClass:[FrequencyMux class]]) {
        FrequencyMux *mux = (FrequencyMux *)item;
        if (index < 0 || index >= (NSInteger)mux.channels.count) return nil;
        return mux.channels[(NSUInteger)index];
    }
    return nil;
}

- (BOOL)outlineView:(NSOutlineView *)outlineView isItemExpandable:(id)item {
    return [item isKindOfClass:[FrequencyMux class]];
}

- (id)outlineView:(NSOutlineView *)outlineView
objectValueForTableColumn:(NSTableColumn *)tableColumn
           byItem:(id)item {
    NSString *col = tableColumn.identifier;
    if ([item isKindOfClass:[FrequencyMux class]]) {
        FrequencyMux *mux = (FrequencyMux *)item;
        if ([col isEqualToString:@"name"]) return mux.displayTitle;
        if ([col isEqualToString:@"info"]) return mux.locked ? @"锁定" : @"—";
        if ([col isEqualToString:@"signal"]) return mux.signalPercentString;
        if ([col isEqualToString:@"snr"]) return [NSString stringWithFormat:@"%u", mux.snr];
    } else if ([item isKindOfClass:[Channel class]]) {
        Channel *c = (Channel *)item;
        if ([col isEqualToString:@"name"]) {
            NSString *kind = c.mediaKindLabel;
            if (kind.length > 0 && ![c.name containsString:kind])
                return [NSString stringWithFormat:@"[%@] %@", kind, c.name];
            return c.name;
        }
        if ([col isEqualToString:@"info"]) {
            if (c.isRadio) {
                if (c.audioPid)
                    return [NSString stringWithFormat:@"广播 A%u", c.audioPid];
                return [NSString stringWithFormat:@"广播 SID %u", c.serviceId];
            }
            if (c.videoPid || c.audioPid)
                return [NSString stringWithFormat:@"电视 V%u A%u", c.videoPid, c.audioPid];
            return [NSString stringWithFormat:@"SID %u", c.serviceId];
        }
        if ([col isEqualToString:@"signal"]) return c.signalPercentString;
        if ([col isEqualToString:@"snr"]) return [NSString stringWithFormat:@"%u", c.snr];
    }
    return @"";
}

- (BOOL)outlineView:(NSOutlineView *)outlineView isGroupItem:(id)item {
    return NO;
}

- (void)outlineViewSelectionDidChange:(NSNotification *)notification {
    id item = [self.outlineView itemAtRow:self.outlineView.selectedRow];
    if ([item isKindOfClass:[Channel class]]) {
        Channel *ch = (Channel *)item;
        NSArray<Channel *> *flat = [self flatChannels];
        NSUInteger idx = [flat indexOfObjectIdenticalTo:ch];
        if (idx != NSNotFound)
            self.flatChannelIndex = (NSInteger)idx;
    }
}

- (void)viewDidAppear {
    [super viewDidAppear];
    self.outlineView.target = self;
    self.outlineView.doubleAction = @selector(onPlay:);
    [self installWindowGeometryObservers];
}

- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [self uninstallWindowGeometryObservers];
}

#pragma mark - Delegates

- (void)deviceManagerDidUpdate:(DeviceManager *)manager {
    self.deviceLabel.stringValue = [NSString stringWithFormat:@"设备: %@", manager.statusText];
    [self appendUserLog:manager.statusText];
}

- (void)scanner:(ChannelScanner *)scanner didUpdateProgress:(double)progress
    frequencyHz:(uint32_t)freqHz
         status:(NSString *)status
          locked:(BOOL)locked
        strength:(uint16_t)strength
             snr:(uint16_t)snr {
    self.progress.doubleValue = progress;
    /* User label: drop parenthetical diagnostics after " (" */
    NSString *shortStatus = status;
    NSRange paren = [status rangeOfString:@" ("];
    if (paren.location != NSNotFound)
        shortStatus = [status substringToIndex:paren.location];
    self.scanStatusLabel.stringValue = [NSString stringWithFormat:@"搜台: %.0f MHz — %@", freqHz / 1e6, shortStatus];
    unsigned pct = (unsigned)((strength * 100u) / 65535u);
    self.signalLabel.stringValue = [NSString stringWithFormat:@"信号: %@  %u%%  SNR %u",
                                    locked ? @"锁定" : @"未锁定", pct, snr];
    [self appendDevLog:[NSString stringWithFormat:
                        @"scan %.0f MHz progress=%.0f%% status=%@ lock=%@ strength=%u%% snr=%u",
                        freqHz / 1e6, progress * 100.0, status,
                        locked ? @"YES" : @"NO", pct, snr]];
}

- (void)scanner:(ChannelScanner *)scanner didFindMux:(FrequencyMux *)mux {
    NSMutableArray<FrequencyMux *> *m = [self.displayMuxes mutableCopy] ?: [NSMutableArray array];
    NSUInteger idx = [m indexOfObjectPassingTest:^BOOL(FrequencyMux *obj, NSUInteger i, BOOL *stop) {
        (void)i; (void)stop;
        return obj.frequencyHz == mux.frequencyHz;
    }];
    if (idx == NSNotFound)
        [m addObject:mux];
    else
        m[idx] = mux;
    [m sortUsingComparator:^NSComparisonResult(FrequencyMux *a, FrequencyMux *b) {
        if (a.frequencyHz < b.frequencyHz) return NSOrderedAscending;
        if (a.frequencyHz > b.frequencyHz) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    self.displayMuxes = m;
    [self reloadOutline];
    [self appendUserLog:[NSString stringWithFormat:@"找到频点 %@，共 %lu 个节目",
                         mux.frequencyMHzString, (unsigned long)mux.channelCount]];
    for (Channel *ch in mux.channels) {
        [self appendUserLog:[NSString stringWithFormat:@"  · %@", ch.name]];
        [self appendDevLog:[NSString stringWithFormat:
                            @"  service %@ SID=%u pmt=%u vPID=%u aPID=%u",
                            ch.name, ch.serviceId, ch.pmtPid, ch.videoPid, ch.audioPid]];
    }
}

- (void)scanner:(ChannelScanner *)scanner willPreviewChannel:(Channel *)channel {
    [self selectChannelInOutline:channel];
    self.playerStatusLabel.stringValue = [NSString stringWithFormat:@"播放: 搜台预览 %@", channel.name ?: @""];
    [self appendUserLog:[NSString stringWithFormat:@"预览：%@（%@）",
                         channel.name, channel.frequencyMHzString]];
}

- (void)scannerDidFinish:(ChannelScanner *)scanner muxes:(NSArray<FrequencyMux *> *)allMuxes {
    self.progress.doubleValue = 1.0;
    NSUInteger chCount = 0;
    for (FrequencyMux *mux in allMuxes)
        chCount += mux.channelCount;

    if (scanner.isSingleFrequencyScan) {
        /* displayMuxes already updated in didFindMux; do not auto-save. */
        self.pendingUnsavedScanMerge = YES;
        [self reloadOutline];
        if (allMuxes.count == 0) {
            self.scanStatusLabel.stringValue = @"指定频点搜台完成：未找到节目（未保存）";
        } else {
            self.scanStatusLabel.stringValue =
                [NSString stringWithFormat:
                 @"指定频点完成：%lu 个节目（未保存，请点「保存频道」合并）",
                 (unsigned long)chCount];
        }
        [self appendUserLog:self.scanStatusLabel.stringValue];
        [self appendDevLog:@"single-freq scan finished — waiting for explicit save"];
        return;
    }

    self.pendingUnsavedScanMerge = NO;
    self.displayMuxes = allMuxes;
    [self.channelStore replaceAllMuxes:allMuxes];
    [self.channelStore save];
    [self reloadOutline];
    self.scanStatusLabel.stringValue =
        [NSString stringWithFormat:@"搜台完成：%lu 个频点 / %lu 个频道（已自动保存）",
         (unsigned long)allMuxes.count, (unsigned long)chCount];
    [self appendUserLog:self.scanStatusLabel.stringValue];
    [self appendDevLog:[NSString stringWithFormat:@"scan finished, store=%@",
                        self.channelStore.storeURL.path]];
}

- (void)scanner:(ChannelScanner *)scanner didFail:(NSError *)error {
    self.scanStatusLabel.stringValue = [NSString stringWithFormat:@"搜台失败: %@", error.localizedDescription];
    [self appendUserLog:self.scanStatusLabel.stringValue];
    [self alert:error.localizedDescription];
}

- (void)syncMediaOverlaysToHost {
    NSRect bounds = self.mediaHost.bounds;
    self.videoView.frame = bounds;
    self.radioPane.frame = bounds;
}

- (void)updateMediaPane {
    Channel *ch = self.player.currentChannel;
    BOOL playing = self.player.isPlaying;
    BOOL isRadio = ch.isRadio;
    BOOL showVideo = playing && ch && !isRadio;
    BOOL showRadio = playing && ch && isRadio;

    [self syncMediaOverlaysToHost];

    self.radioPane.hidden = !showRadio;
    self.videoView.hidden = !showVideo;
    if (showRadio)
        self.radioLabel.stringValue = ch.name.length > 0 ? ch.name : @"广播节目";

    if (showVideo) {
        /* Ensure video is above the (now hidden) radio pane and fills the host. */
        [self.mediaHost addSubview:self.videoView positioned:NSWindowAbove relativeTo:nil];
        [self syncMediaOverlaysToHost];
        [self.videoView setNeedsDisplay:YES];
    } else if (showRadio) {
        [self.mediaHost addSubview:self.radioPane positioned:NSWindowAbove relativeTo:nil];
        [self syncMediaOverlaysToHost];
    }
}

- (void)player:(TSPlayer *)player didChangePlaying:(BOOL)playing {
    [self updateMediaPane];
    [self updateRecordButton];
    [self updateVolumeControls];
    if (self.scanner.isScanning) {
        self.playerStatusLabel.stringValue = playing ? @"播放: 搜台预览中" : @"播放: 预览结束，继续搜台";
        [self appendDevLog:playing ? @"preview session start" : @"preview session end"];
        return;
    }
    self.playerStatusLabel.stringValue = playing ? @"播放: 进行中" : @"播放: 停止";
    [self appendUserLog:playing ? @"播放中" : @"播放已停止"];
    [self appendDevLog:playing ? @"playback state → playing (FFmpeg soft decode)"
                               : @"playback state → stopped"];
}

- (void)player:(TSPlayer *)player didChangeRecording:(BOOL)recording path:(NSString *)path {
    [self updateRecordButton];
    if (recording && path.length)
        self.playerStatusLabel.stringValue = [NSString stringWithFormat:@"录像中: %@", path.lastPathComponent];
    else if (!recording && self.player.isPlaying)
        self.playerStatusLabel.stringValue = @"播放: 进行中";
}

- (void)player:(TSPlayer *)player didFail:(NSError *)error {
    [self appendUserLog:[NSString stringWithFormat:@"播放失败: %@", error.localizedDescription]];
    if (!self.scanner.isScanning) {
        [self alert:error.localizedDescription];
    }
}

- (void)player:(TSPlayer *)player statusMessage:(NSString *)message {
    self.playerStatusLabel.stringValue = [NSString stringWithFormat:@"播放: %@", message];
}

- (void)player:(TSPlayer *)player didAppendLog:(NSString *)line level:(DTVLogLevel)level {
    [self appendLog:line level:level];
}

- (void)player:(TSPlayer *)player
didUpdateServiceInfo:(NSDictionary<NSNumber *, NSDictionary *> *)info
    frequencyHz:(uint32_t)frequencyHz {
    if (info.count == 0 || frequencyHz == 0) return;

    NSUInteger updated = 0;
    NSMutableArray<FrequencyMux *> *muxes =
        [self.displayMuxes mutableCopy] ?: [NSMutableArray array];
    for (FrequencyMux *mux in muxes) {
        if (mux.frequencyHz != frequencyHz) continue;
        for (Channel *ch in mux.channels) {
            NSDictionary *sdt = info[@(ch.serviceId)];
            if (![sdt isKindOfClass:[NSDictionary class]]) continue;
            NSString *name = sdt[@"name"];
            uint8_t typ = (uint8_t)[sdt[@"type"] unsignedIntValue];
            BOOL changed = NO;
            if (name.length > 0 &&
                ([TSPATParser isPlaceholderChannelName:ch.name] ||
                 ![ch.name isEqualToString:name])) {
                ch.name = name;
                changed = YES;
            }
            if (typ > 0) {
                /* Keep audio-only as radio even if SDT says TV. */
                if (ch.videoPid == 0 && ch.audioPid > 0) {
                    if (ch.serviceType != 0x02 && ch.serviceType != 0x07 &&
                        ch.serviceType != 0x0A) {
                        ch.serviceType = 0x02;
                        changed = YES;
                    }
                } else if (ch.serviceType != typ) {
                    ch.serviceType = typ;
                    changed = YES;
                }
            }
            if (changed) updated++;
        }
        break;
    }
    if (updated == 0) return;

    self.displayMuxes = muxes;
    [self.channelStore replaceAllMuxes:muxes];
    [self.channelStore save];
    [self reloadOutline];
    [self appendUserLog:[NSString stringWithFormat:
                         @"已根据播放中 SDT 更新 %lu 个台名（%.0f MHz）",
                         (unsigned long)updated, frequencyHz / 1e6]];
}

@end
