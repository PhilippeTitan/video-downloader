#import "BrowserViewController.h"
#import "AppDelegate.h"
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <errno.h>

static NSString *const kVDHandler = @"vd";
static const NSInteger kMaxTabs = 10;          // Q016
static NSString *const kJobMetaDefaultsKey = @"vd.jobmeta";   // Stage E: job title/ext/url across relaunch
static NSString *const kBackgroundSessionID = @"com.maurinex.videodownloader.bg";
// Real iPad Safari identifies as desktop Mac Safari (iPadOS desktop-class
// browsing) â€” YouTube then serves the desktop layout without the sticky
// mini-player. Matches the Expo shell's SAFARI_UA.
static NSString *const kSafariDesktopUA =
    @"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
    @"(KHTML, like Gecko) Version/17.7 Safari/605.1.15";
// In-app local debug API port (PC <-> iPad over the LAN). GET /state, GET /logs,
// POST /log, POST /eval, POST /navigate.
static NSInteger const kVDLocalAPIPort = 8123;

@interface BrowserViewController () <WKNavigationDelegate, WKScriptMessageHandler, NSURLSessionDownloadDelegate, WKDownloadDelegate, AVAssetDownloadDelegate>
@property (nonatomic, strong) NSMutableArray<WKWebView *> *tabs;
// Chrome tab id -> its browsing WKWebView. The web UI is the source of truth
// for the tab list and pushes it via `syncTabs`; this map keeps each tab's
// live page (and its playback) alive across switches.
@property (nonatomic, strong) NSMutableDictionary<NSString *, WKWebView *> *tabViewsById;
// Page-context analysis: the innertube POST must run INSIDE the loaded
// YouTube page so it carries that page's session (see runPageAnalysisâ€¦).
// videoId -> requestId for requests that arrive before the page is ready.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *pendingAnalyze;
@property (nonatomic, assign) BOOL analyzeRetryActive;
// Detached youtube.com page used ONLY as the fetch context for analysis. The
// browsing tab cannot be used: a YouTube link opens the youtube-nocookie.com
// embed, and a fetch from that origin to www.youtube.com is cross-site. This
// view shares the default data store, so it carries the same session.
@property (nonatomic, strong) WKWebView *extractWeb;
@property (nonatomic, assign) BOOL extractReady;
// Which path produced the last analyze result ("page" / "native" / "none").
// Relayed to the UI so a failure says WHICH attempt failed.
@property (nonatomic, copy) NSString *analyzeVia;
// What the page path answered before falling back (e.g. "page:LOGIN_REQUIRED").
// Folded into `via` so one build tells us which gate failed.
@property (nonatomic, copy) NSString *analyzePageStatus;
@property (nonatomic, assign) NSInteger activeTabIndex;
@property (nonatomic, strong) ChromeWebView *chrome;
@property (nonatomic, strong) NSURLSession *downloadSession;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *taskJobMap;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSURLSessionDownloadTask *> *jobTaskMap;
// Stage E: per-job metadata (title, ext, url, resumeData) kept across relaunches.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *jobMetaMap;
// Jobs the UI asked to pause â€” progress events are suppressed for these.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *pausedJobs;
// Speed estimation (EMA) per job.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *lastTickAt;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *lastTickBytes;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *lastSpeed;
@property (nonatomic, strong) NSMutableSet<NSString *> *hlsCancelled;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *jobWKDownloadKey; // jobId -> download pointer key
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *wkDownloadJobMap; // pointerKey -> jobId
@property (nonatomic, strong) AVAssetDownloadURLSession *avDownloadSession;
@property (nonatomic, strong) NSMutableDictionary<NSString *, AVAssetDownloadTask *> *jobAVTaskMap;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *avTaskJobMap;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *capturedPlaybackURLs;
// Framed browsing pane helpers â€” implemented below, called from the tab code.
- (void)resetPaneForWebView:(WKWebView *)web;
- (void)applyBrowserPane:(NSDictionary *)payload;
- (void)setPaneVisible:(BOOL)visible onView:(UIView *)view animated:(BOOL)animated;
// Clip container for the static-frame wipe (holds the browsing WebView at its
// full-slot frame while the container itself follows the clipped pane rect).
@property (nonatomic, strong) UIView *paneContainer;
// YES while the placed pane is revealed to the user (fade-in done, not yet faded).
@property (nonatomic, assign) BOOL paneRevealed;
// Chevron enablement + live URL per tab, relayed to the chrome as `navState`.
- (void)relayNavStateForWebView:(WKWebView *)web;
// On-device analysis: the shipped app has no HTTP server, so the shell asks the
// LOADED page for the player response (that page's session is what YouTube
// accepts) and hands it to the UI's TS extractor.
- (void)analyzeURLString:(NSString *)urlString requestId:(NSString *)requestId;
- (void)analyzeWithNativeRequest:(NSString *)videoId requestId:(NSString *)requestId;
- (void)runPageAnalysisInWebView:(WKWebView *)web
                         videoId:(NSString *)videoId
                       requestId:(NSString *)requestId;
- (void)flushPendingAnalyze;
- (void)ensureExtractWeb;
- (void)scheduleAnalyzeRetry:(NSInteger)tick;
// Tab mirror: the chrome pushes its tab list (source of truth) via `syncTabs`.
- (void)applySyncTabs:(NSDictionary *)payload;
- (void)sendAnalyzeResult:(NSString *)requestId
                       ok:(BOOL)ok
             videoDetails:(NSDictionary *)details
            streamingData:(NSDictionary *)streaming
                  status:(NSString *)status;
// Native nav rail + magnet FAB (Expo-harness parity): left chip column above
// every WebView layer, auto-hiding on page interaction with a > restore handle;
// draggable download FAB stuck to the right edge.
@property (nonatomic, strong) UIView *rail;
@property (nonatomic, strong) UIView *railHomeBtn;
@property (nonatomic, strong) UIView *railDownBtn;
@property (nonatomic, strong) UIView *railLibBtn;
@property (nonatomic, strong) CAShapeLayer *railHomeIcon;
@property (nonatomic, strong) CAShapeLayer *railDownIcon;
@property (nonatomic, strong) CAShapeLayer *railLibIcon;
@property (nonatomic, strong) UILabel *railBadge;
@property (nonatomic, strong) UIView *railLibDot;
@property (nonatomic, strong) UIView *railHandle;
@property (nonatomic, strong) CAShapeLayer *railHandleIcon;
@property (nonatomic, strong) UIView *fab;
@property (nonatomic, strong) CAShapeLayer *fabIcon;
@property (nonatomic, strong) UIView *fabDot;
@property (nonatomic, assign) BOOL railHidden;
@property (nonatomic, copy) NSString *railScreen;   // 'browse' | 'down' | 'lib'
@property (nonatomic, assign) NSInteger railDlActive;
@property (nonatomic, assign) BOOL railDlFailed;
@property (nonatomic, assign) BOOL railLibNew;
@property (nonatomic, assign) BOOL railDlDot;
// FAB drag state: base position (right:20, bottom:200) + current Y offset.
@property (nonatomic, assign) CGPoint fabBaseCenter;
@property (nonatomic, assign) CGFloat fabOffsetY;
@property (nonatomic, assign) CGPoint fabDragOrigin;
@property (nonatomic, assign) BOOL fabMoved;
// In-app loopback debug API (tiny socket server so a PC-side client can read
// state / push logs / eval JS in the packaged app over the LAN).
@property (nonatomic, assign) int localServerFd;
@property (nonatomic, assign) BOOL localServerStopped;
@property (nonatomic, strong) NSMutableArray<NSString *> *nativeLogs;
// Pending /eval round-trip: fd + serialized response written when the page
// call's promise resolves.
@property (nonatomic, assign) int localEvalFd;
// On-device debug terminal overlay (so logs are visible without a PC link).
@property (nonatomic, strong) UIView *debugPanel;
@property (nonatomic, strong) UITextView *debugTextView;
@property (nonatomic, strong) UIButton *debugToggleBtn;
@property (nonatomic, assign) BOOL debugVisible;
- (void)setupRailAndFab;
- (void)hideRail;
- (void)showRail;
- (void)bringRailToFront;
- (void)applyRailState:(NSDictionary *)payload;
- (void)refreshRailChrome;
- (void)startLocalAPI;
- (void)stopLocalAPI;
- (BOOL)localServeClientFd:(int)clientFd;
- (void)localWriteResponse:(int)fd status:(NSString *)status body:(NSData *)body;
- (NSDictionary *)localHandleMethod:(NSString *)method path:(NSString *)path body:(NSString *)body;
- (void)localEvalInWebView:(WKWebView *)web code:(NSString *)code;
- (NSDictionary *)localStateJSON;
- (void)localPushLog:(NSString *)msg;
- (void)setupDebugConsole;
- (void)toggleDebugConsole;
- (void)refreshDebugConsole;
- (NSString *)localDeviceIP;
+ (UIBezierPath *)globeIconPath;
+ (UIBezierPath *)railDownloadIconPath;
+ (UIBezierPath *)libraryIconPath;
+ (UIBezierPath *)fabDownloadIconPath;
+ (UIBezierPath *)chevronIconPath;
@end

@implementation BrowserViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.tabs = [NSMutableArray array];
    self.tabViewsById = [NSMutableDictionary dictionary];
    self.pendingAnalyze = [NSMutableDictionary dictionary];
    self.activeTabIndex = 0;
    self.taskJobMap = [NSMutableDictionary dictionary];
    self.jobTaskMap = [NSMutableDictionary dictionary];
    self.jobMetaMap = [NSMutableDictionary dictionary];
    self.pausedJobs = [NSMutableDictionary dictionary];
    self.lastTickAt = [NSMutableDictionary dictionary];
    self.lastTickBytes = [NSMutableDictionary dictionary];
    self.lastSpeed = [NSMutableDictionary dictionary];
    self.hlsCancelled = [NSMutableSet set];
    self.jobWKDownloadKey = [NSMutableDictionary dictionary];
    self.wkDownloadJobMap = [NSMutableDictionary dictionary];
    self.jobAVTaskMap = [NSMutableDictionary dictionary];
    self.avTaskJobMap = [NSMutableDictionary dictionary];
    self.capturedPlaybackURLs = [NSMutableArray array];
    NSURLSessionConfiguration *avCfg = [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:@"com.maurinex.videodownloader.avbg"];
    avCfg.allowsCellularAccess = YES;
    self.avDownloadSession = [AVAssetDownloadURLSession sessionWithConfiguration:avCfg assetDownloadDelegate:self delegateQueue:[NSOperationQueue mainQueue]];

    NSDictionary *savedMeta = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kJobMetaDefaultsKey];
    if (savedMeta) {
        [self.jobMetaMap addEntriesFromDictionary:savedMeta];
    }

    // Foreground session for downloads (more compatible with signed media URLs;
    // background session caused 403 on googlevideo direct downloads).
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
    config.allowsCellularAccess = YES;
    config.HTTPShouldSetCookies = YES;
    config.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyAlways;
    // Rebind surviving tasks after relaunch so progress and file
    // moves keep working (D048 rehydration).
    __weak typeof(self) weakSelf = self;
    self.downloadSession = [NSURLSession sessionWithConfiguration:config
                                                         delegate:self
                                                    delegateQueue:[NSOperationQueue mainQueue]];
    [self.downloadSession getAllTasksWithCompletionHandler:^(NSArray<__kindof NSURLSessionTask *> *tasks) {
        dispatch_async(dispatch_get_main_queue(), ^{
            for (NSURLSessionTask *task in tasks) {
                NSString *jobId = task.taskDescription;
                if (!jobId.length) continue;
                weakSelf.taskJobMap[@(task.taskIdentifier)] = jobId;
                weakSelf.jobTaskMap[jobId] = (NSURLSessionDownloadTask *)task;
                if (task.state == NSURLSessionTaskStateSuspended) {
                    [task resume];
                }
                if (!weakSelf.pausedJobs[jobId]) {
                    [weakSelf sendToChrome:@{
                        @"source": @"vd-native",
                        @"type": @"download-progress",
                        @"payload": @{ @"id": jobId, @"status": @"downloading" },
                    }];
                }
            }
        });
    }];

    [self setupBrowsingTab];
    [self setupChrome];
    [self setupRailAndFab];
    [self setupDebugConsole];
    [self startLocalAPI];
}

#pragma mark - Setup

- (WKWebViewConfiguration *)browsingConfiguration {
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.allowsInlineMediaPlayback = YES;
    config.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    // Every tab shares the default data store, so cookies / cache / logins are
    // common to all tabs (a tab switch never starts cold). NOTE: WKProcessPool
    // is deprecated since iOS 15 and the build runs -Werror, so the process
    // pool is left to WebKit (it already reuses one content process).
    config.websiteDataStore = [WKWebsiteDataStore defaultDataStore];

    NSString *snifferPath = [NSBundle.mainBundle pathForResource:@"Sniffer" ofType:@"js"];
    NSString *sniffer = snifferPath ? [NSString stringWithContentsOfFile:snifferPath
                                                               encoding:NSUTF8StringEncoding
                                                                  error:NULL] : nil;
    if (sniffer.length) {
        WKUserScript *script = [[WKUserScript alloc] initWithSource:sniffer
                                                      injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                   forMainFrameOnly:YES];
        [config.userContentController addUserScript:script];
    }

    NSString *pullPath = [NSBundle.mainBundle pathForResource:@"Pull" ofType:@"js"];
    NSString *pull = pullPath ? [NSString stringWithContentsOfFile:pullPath
                                                          encoding:NSUTF8StringEncoding
                                                             error:NULL] : nil;
    if (pull.length) {
        WKUserScript *script = [[WKUserScript alloc] initWithSource:pull
                                                      injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                   forMainFrameOnly:YES];
        [config.userContentController addUserScript:script];
    }
    // Block YouTube app-opening redirects: override window.open and
    // location.assign/href for youtube:// and similar custom schemes so the
    // in-app browser never jumps out to the native YouTube app.
    NSString *blockAppOpen =
        @"(function(){if(window.__vdBlockAppOpen)return;window.__vdBlockAppOpen=true;"
        @"var BAD=/^(youtube|vnd\\.youtube|itms-apps|intent):/i;"
        @"var origOpen=window.open;"
        @"window.open=function(u,t,n){if(typeof u==='string'&&BAD.test(u)){return null;}"
        @"return origOpen.apply(window,arguments);};"
        @"try{var d=Object.getOwnPropertyDescriptor(Location.prototype,'href');"
        @"if(d&&d.set){Object.defineProperty(Location.prototype,'href',{"
        @"set:function(v){if(typeof v==='string'&&BAD.test(v)){console.log('[vd] Blocked app redirect: '+v);return;}"
        @"d.set.call(this,v);},get:d.get});}}catch(e){}"
        // location.replace()/assign() are separate methods, NOT the href setter â€”
        // overriding href alone leaves them wide open to youtube:// handoffs.
        @"try{var lr=Location.prototype.replace,la=Location.prototype.assign;"
        @"if(typeof lr==='function'){Location.prototype.replace=function(u){"
        @"if(typeof u==='string'&&BAD.test(u)){console.log('[vd] Blocked app redirect (replace): '+u);return;}"
        @"return lr.call(this,u);};}"
        @"if(typeof la==='function'){Location.prototype.assign=function(u){"
        @"if(typeof u==='string'&&BAD.test(u)){console.log('[vd] Blocked app redirect (assign): '+u);return;}"
        @"return la.call(this,u);};}}catch(e){}"
        @"})();";
    WKUserScript *blockScript = [[WKUserScript alloc] initWithSource:blockAppOpen
                                                       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                    forMainFrameOnly:YES];
    [config.userContentController addUserScript:blockScript];
    // Capture real player videoplayback requests (solved n/pot) for downloads.
    NSString *capturePlayback =
        @"(function(){if(window.__vdCap)return;window.__vdCap=true;"
        @"function send(u,m){try{if(!u||String(u).indexOf('googlevideo.com/videoplayback')<0)return;"
        @"window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.vd&&window.webkit.messageHandlers.vd.postMessage({type:'playbackCapture',payload:{url:String(u),method:String(m||'GET')}});}catch(e){}}"
        @"var of=window.fetch; if(of){window.fetch=function(i,init){try{var u=(typeof i==='string')?i:(i&&i.url); send(u,(init&&init.method)||'GET');}catch(e){} return of.apply(this,arguments);};}"
        @"var oo=XMLHttpRequest.prototype.open; XMLHttpRequest.prototype.open=function(m,u){try{send(u,m);}catch(e){} return oo.apply(this,arguments);};"
        @"})();";
    WKUserScript *captureScript = [[WKUserScript alloc] initWithSource:capturePlayback
                                                         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                      forMainFrameOnly:NO];
    [config.userContentController addUserScript:captureScript];
    // Handler removed in dealloc per webview (cycle break).
    [config.userContentController addScriptMessageHandler:self name:kVDHandler];
    return config;
}

- (void)setupBrowsingTab {
    WKWebView *web = [[WKWebView alloc] initWithFrame:self.view.bounds
                                        configuration:[self browsingConfiguration]];
    web.navigationDelegate = self;
    web.customUserAgent = kSafariDesktopUA;
    web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:web];
    [self.tabs addObject:web];
    [web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"about:blank"]]];
}

- (void)setupChrome {
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    [config.userContentController addScriptMessageHandler:self name:kVDHandler];

    // Full-screen chrome OVER the browsing webview (S001 / v1-spec Â§1:
    // "browsing WKWebView sits under transparent native chrome"). The page
    // area clears itself via body.is-browsing when a search session runs.
    self.chrome = [[ChromeWebView alloc] initWithFrame:self.view.bounds configuration:config];

    NSString *wwwIndex = [NSBundle.mainBundle pathForResource:@"index" ofType:@"html" inDirectory:@"www"];
    if (!wwwIndex) {
        wwwIndex = [NSBundle.mainBundle pathForResource:@"index" ofType:@"html"];
    }
    if (wwwIndex) {
        [self.chrome loadFileURL:[NSURL fileURLWithPath:wwwIndex]
       allowingReadAccessToURL:[NSURL fileURLWithPath:wwwIndex.stringByDeletingLastPathComponent]];
    }

    self.chrome.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.chrome];
    [NSLayoutConstraint activateConstraints:@[
        [self.chrome.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.chrome.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.chrome.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.chrome.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}

- (void)dealloc {
    for (WKWebView *web in _tabs) {
        [web.configuration.userContentController removeScriptMessageHandlerForName:kVDHandler];
        [web stopLoading];
    }
    [_chrome.configuration.userContentController removeScriptMessageHandlerForName:kVDHandler];
}

#pragma mark - Native rail + magnet FAB (Expo-harness parity)

static UIColor *VDHexRGB(unsigned hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xff) / 255.0
                           green:((hex >> 8) & 0xff) / 255.0
                            blue:(hex & 0xff) / 255.0
                           alpha:1.0];
}
static UIColor *VDHexRGBA(unsigned hex, CGFloat a) {
    return [UIColor colorWithRed:((hex >> 16) & 0xff) / 255.0
                           green:((hex >> 8) & 0xff) / 255.0
                            blue:(hex & 0xff) / 255.0
                           alpha:a];
}

// Icon paths in the 24-unit SVG viewBox (same `d` strings as the Expo shell).
+ (UIBezierPath *)globeIconPath {
    UIBezierPath *p = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 3, 18, 18)];
    [p moveToPoint:CGPointMake(3, 12)];
    [p addLineToPoint:CGPointMake(21, 12)];
    [p moveToPoint:CGPointMake(12, 3)];
    [p addCurveToPoint:CGPointMake(12, 21) controlPoint1:CGPointMake(15, 6) controlPoint2:CGPointMake(15, 18)];
    [p moveToPoint:CGPointMake(12, 3)];
    [p addCurveToPoint:CGPointMake(12, 21) controlPoint1:CGPointMake(9, 6) controlPoint2:CGPointMake(9, 18)];
    return p;
}
+ (UIBezierPath *)railDownloadIconPath {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(12, 4)];
    [p addLineToPoint:CGPointMake(12, 16)];
    [p moveToPoint:CGPointMake(12, 16)];
    [p addLineToPoint:CGPointMake(7, 11)];
    [p moveToPoint:CGPointMake(12, 16)];
    [p addLineToPoint:CGPointMake(17, 11)];
    [p moveToPoint:CGPointMake(5, 20)];
    [p addLineToPoint:CGPointMake(19, 20)];
    return p;
}
+ (UIBezierPath *)libraryIconPath {
    UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(3, 5, 18, 14) cornerRadius:3];
    UIBezierPath *tri = [UIBezierPath bezierPath];
    [tri moveToPoint:CGPointMake(10, 9.5)];
    [tri addLineToPoint:CGPointMake(10, 14.5)];
    [tri addLineToPoint:CGPointMake(14.5, 12)];
    [tri closePath];
    [p appendPath:tri];
    return p;
}
+ (UIBezierPath *)fabDownloadIconPath {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(12, 3)];
    [p addLineToPoint:CGPointMake(12, 15)];
    [p moveToPoint:CGPointMake(7, 10)];
    [p addLineToPoint:CGPointMake(12, 15)];
    [p addLineToPoint:CGPointMake(17, 10)];
    UIBezierPath *tray = [UIBezierPath bezierPath];
    [tray moveToPoint:CGPointMake(4, 16.5)];
    [tray addLineToPoint:CGPointMake(4, 19)];
    [tray addArcWithCenter:CGPointMake(6, 19) radius:2 startAngle:M_PI endAngle:M_PI / 2 clockwise:NO];
    [tray addLineToPoint:CGPointMake(18, 21)];
    [tray addArcWithCenter:CGPointMake(18, 19) radius:2 startAngle:M_PI / 2 endAngle:0 clockwise:NO];
    [tray addLineToPoint:CGPointMake(20, 16.5)];
    [p appendPath:tray];
    return p;
}
+ (UIBezierPath *)chevronIconPath {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(9, 6)];
    [p addLineToPoint:CGPointMake(15, 12)];
    [p addLineToPoint:CGPointMake(9, 18)];
    return p;
}

/** Stroke-only CAShapeLayer for one icon, scaled from the 24 viewBox to `size`. */
- (CAShapeLayer *)makeIconLayer:(UIBezierPath *)path24
                            size:(CGFloat)size
                      strokeWidth:(CGFloat)sw
                           color:(UIColor *)color {
    CGFloat s = size / 24.0;
    UIBezierPath *scaled = [path24 copy];
    [scaled applyTransform:CGAffineTransformMakeScale(s, s)];
    CAShapeLayer *layer = [CAShapeLayer layer];
    layer.frame = CGRectMake(0, 0, size, size);
    layer.path = scaled.CGPath;
    layer.strokeColor = color.CGColor;
    layer.fillColor = UIColor.clearColor.CGColor;
    layer.lineWidth = sw;
    layer.lineCap = kCALineCapRound;
    layer.lineJoin = kCALineJoinRound;
    layer.contentsScale = UIScreen.mainScreen.scale;
    return layer;
}

/** 56x56 omnicolor chip: translucent dark card + hairline border + shadow. */
- (UIView *)makeChipWithTag:(NSInteger)tag {
    UIView *chip = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 56, 56)];
    chip.layer.cornerRadius = 18;
    chip.layer.shadowColor = UIColor.blackColor.CGColor;
    chip.layer.shadowOpacity = 0.8;
    chip.layer.shadowRadius = 3;
    chip.layer.shadowOffset = CGSizeMake(0, 2);
    chip.userInteractionEnabled = YES;
    chip.tag = tag;
    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(railChipTapped:)];
    [chip addGestureRecognizer:tap];
    return chip;
}

- (void)applyChip:(UIView *)chip icon:(CAShapeLayer *)icon active:(BOOL)active {
    chip.backgroundColor = active ? VDHexRGB(0x3a2f78) : VDHexRGBA(0x161822, 0.78);
    chip.layer.borderColor = (active ? VDHexRGBA(0xb7a6ff, 0.5) : VDHexRGBA(0xffffff, 0.14)).CGColor;
    icon.strokeColor = (active ? VDHexRGB(0xd7ccff) : VDHexRGB(0xc9cfdb)).CGColor;
}

- (void)setupRailAndFab {
    self.railScreen = @"browse";

    self.rail = [[UIView alloc] initWithFrame:CGRectZero];
    self.rail.backgroundColor = UIColor.clearColor;

    self.railHomeBtn = [self makeChipWithTag:0];
    self.railHomeIcon = [self makeIconLayer:[BrowserViewController globeIconPath]
                                       size:26 strokeWidth:1.8 color:VDHexRGB(0xc9cfdb)];
    self.railHomeIcon.frame = CGRectMake(15, 15, 26, 26);
    [self.railHomeBtn.layer addSublayer:self.railHomeIcon];

    self.railDownBtn = [self makeChipWithTag:1];
    self.railDownIcon = [self makeIconLayer:[BrowserViewController railDownloadIconPath]
                                       size:26 strokeWidth:1.8 color:VDHexRGB(0xc9cfdb)];
    self.railDownIcon.frame = CGRectMake(15, 15, 26, 26);
    [self.railDownBtn.layer addSublayer:self.railDownIcon];
    self.railBadge = [[UILabel alloc] initWithFrame:CGRectZero];
    self.railBadge.font = [UIFont boldSystemFontOfSize:12];
    self.railBadge.textColor = VDHexRGB(0x06130d);
    self.railBadge.textAlignment = NSTextAlignmentCenter;
    self.railBadge.layer.cornerRadius = 10;
    self.railBadge.layer.masksToBounds = YES;
    self.railBadge.hidden = YES;
    [self.railDownBtn addSubview:self.railBadge];

    self.railLibBtn = [self makeChipWithTag:2];
    self.railLibIcon = [self makeIconLayer:[BrowserViewController libraryIconPath]
                                     size:26 strokeWidth:1.8 color:VDHexRGB(0xc9cfdb)];
    self.railLibIcon.frame = CGRectMake(15, 15, 26, 26);
    [self.railLibBtn.layer addSublayer:self.railLibIcon];
    self.railLibDot = [[UIView alloc] initWithFrame:CGRectMake(38, 8, 10, 10)];
    self.railLibDot.layer.cornerRadius = 5;
    self.railLibDot.backgroundColor = VDHexRGB(0x7c5cff);
    self.railLibDot.hidden = YES;
    [self.railLibBtn addSubview:self.railLibDot];

    [self.rail addSubview:self.railHomeBtn];
    [self.rail addSubview:self.railDownBtn];
    [self.rail addSubview:self.railLibBtn];
    [self.view addSubview:self.rail];

    // `>` restore handle â€” visible (and tappable) only while the rail is tucked.
    self.railHandle = [[UIView alloc] initWithFrame:CGRectZero];
    self.railHandle.backgroundColor = VDHexRGBA(0x161822, 0.82);
    self.railHandle.layer.cornerRadius = 16;
    self.railHandle.layer.maskedCorners = kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner;
    self.railHandle.layer.borderColor = VDHexRGBA(0xffffff, 0.14).CGColor;
    self.railHandle.layer.borderWidth = 1;
    self.railHandle.layer.shadowColor = UIColor.blackColor.CGColor;
    self.railHandle.layer.shadowOpacity = 0.8;
    self.railHandle.layer.shadowRadius = 3;
    self.railHandle.layer.shadowOffset = CGSizeMake(2, 2);
    self.railHandleIcon = [self makeIconLayer:[BrowserViewController chevronIconPath]
                                         size:18 strokeWidth:2.4 color:VDHexRGB(0xe8eaf0)];
    self.railHandleIcon.frame = CGRectMake(6, 27, 18, 18);
    [self.railHandle.layer addSublayer:self.railHandleIcon];
    self.railHandle.alpha = 0;
    self.railHandle.userInteractionEnabled = NO;
    self.railHandle.hidden = YES;
    UITapGestureRecognizer *handleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(showRail)];
    [self.railHandle addGestureRecognizer:handleTap];
    [self.view addSubview:self.railHandle];

    // Magnet FAB â€” 70x70 card, draggable vertically, X snaps back to the edge.
    self.fab = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 70, 70)];
    self.fab.userInteractionEnabled = YES;
    self.fab.layer.cornerRadius = 20;
    self.fab.backgroundColor = VDHexRGB(0x6c47eb);
    self.fab.layer.borderColor = VDHexRGBA(0xffffff, 0.22).CGColor;
    self.fab.layer.borderWidth = 1;
    self.fab.layer.shadowColor = VDHexRGB(0x7c5cff).CGColor;
    self.fab.layer.shadowOpacity = 0.45;
    self.fab.layer.shadowRadius = 12;
    self.fab.layer.shadowOffset = CGSizeMake(0, 8);
    self.fabIcon = [self makeIconLayer:[BrowserViewController fabDownloadIconPath]
                                  size:30 strokeWidth:2.2 color:UIColor.whiteColor];
    self.fabIcon.frame = CGRectMake(20, 20, 30, 30);
    [self.fab.layer addSublayer:self.fabIcon];
    self.fabDot = [[UIView alloc] initWithFrame:CGRectMake(60, -2, 12, 12)];
    self.fabDot.layer.cornerRadius = 6;
    self.fabDot.layer.borderColor = VDHexRGB(0x0e0f14).CGColor;
    self.fabDot.layer.borderWidth = 2;
    self.fabDot.backgroundColor = VDHexRGB(0x34d399);
    self.fabDot.hidden = YES;
    [self.fab addSubview:self.fabDot];
    UIPanGestureRecognizer *fabPan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(fabPanned:)];
    [self.fab addGestureRecognizer:fabPan];
    // A pan recognizer never fires on a stationary touch (it stays `possible`
    // until movement, then fails on touch-up) â€” the tap needs its own recognizer.
    UITapGestureRecognizer *fabTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(fabTapped)];
    [self.fab addGestureRecognizer:fabTap];
    [self.view addSubview:self.fab];

    [self refreshRailChrome];
    [self.view setNeedsLayout];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    if (self.rail) {
        CGFloat colH = 56 * 3 + 14 * 2;   // three chips, 14pt gap
        // bounds+center, not frame â€” the rail carries a hide transform.
        self.rail.bounds = CGRectMake(0, 0, 56, colH);
        self.rail.center = CGPointMake(20 + 28, floor((h - colH) / 2) + colH / 2);
        self.railHomeBtn.frame = CGRectMake(0, 0, 56, 56);
        self.railDownBtn.frame = CGRectMake(0, 70, 56, 56);
        self.railLibBtn.frame = CGRectMake(0, 140, 56, 56);
    }
    if (self.railHandle) {
        self.railHandle.frame = CGRectMake(0, floor((h - 72) / 2), 30, 72);
    }
    if (self.fab) {
        self.fabBaseCenter = CGPointMake(w - 20 - 35, h - 200 - 35);
        CGFloat minY = 47;          // 12pt margin + half button
        CGFloat maxY = h - 47;
        CGFloat y = self.fabBaseCenter.y + self.fabOffsetY;
        if (y < minY) y = minY;
        if (y > maxY) y = maxY;
        self.fabOffsetY = y - self.fabBaseCenter.y;
        self.fab.center = CGPointMake(self.fabBaseCenter.x, y);
    }
}

- (void)railChipTapped:(UITapGestureRecognizer *)gesture {
    NSInteger tag = gesture.view.tag;
    NSString *item = tag == 0 ? @"home" : (tag == 1 ? @"down" : @"lib");
    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"rail",
        @"payload": @{ @"item": item },
    }];
}

- (void)hideRail {
    if (self.railHidden || !self.rail) return;
    self.railHidden = YES;
    [UIView animateWithDuration:0.26
                          delay:0
                        options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.rail.transform = CGAffineTransformMakeTranslation(-90, 0);
        self.railHandle.alpha = 1;
        self.railHandle.hidden = NO;
        self.railHandle.userInteractionEnabled = YES;
    } completion:nil];
}

- (void)showRail {
    if (!self.railHidden || !self.rail) return;
    self.railHidden = NO;
    [UIView animateWithDuration:0.45
                          delay:0
         usingSpringWithDamping:0.75
          initialSpringVelocity:0.3
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.rail.transform = CGAffineTransformIdentity;
        self.railHandle.alpha = 0;
        self.railHandle.userInteractionEnabled = NO;
    } completion:^(BOOL finished) {
        // Interrupted by a re-tuck â€” leave the handle visible for that state.
        if (!self.railHidden) self.railHandle.hidden = YES;
    }];
}

/** The pane container is brought to front on every browserPane message â€” the
 *  rail/handle/FAB must stay above it. */
- (void)bringRailToFront {
    if (self.rail) [self.view bringSubviewToFront:self.rail];
    if (self.railHandle) [self.view bringSubviewToFront:self.railHandle];
    if (self.fab) [self.view bringSubviewToFront:self.fab];
    if (self.debugPanel && !self.debugPanel.hidden) [self.view bringSubviewToFront:self.debugPanel];
    if (self.debugToggleBtn) [self.view bringSubviewToFront:self.debugToggleBtn];
}

/** Rail state pushed by the web UI (`sendNativeAction('rail', ...)`). */
- (void)applyRailState:(NSDictionary *)payload {
    if ([payload[@"screen"] isKindOfClass:NSString.class]) self.railScreen = payload[@"screen"];
    if ([payload[@"dlActive"] isKindOfClass:NSNumber.class]) self.railDlActive = [payload[@"dlActive"] integerValue];
    if ([payload[@"dlFailed"] isKindOfClass:NSNumber.class]) self.railDlFailed = [payload[@"dlFailed"] boolValue];
    if ([payload[@"libNew"] isKindOfClass:NSNumber.class]) self.railLibNew = [payload[@"libNew"] boolValue];
    if ([payload[@"dlDot"] isKindOfClass:NSNumber.class]) self.railDlDot = [payload[@"dlDot"] boolValue];
    [self refreshRailChrome];
}

- (void)refreshRailChrome {
    if (!self.rail) return;
    [self applyChip:self.railHomeBtn icon:self.railHomeIcon active:[self.railScreen isEqualToString:@"browse"]];
    [self applyChip:self.railDownBtn icon:self.railDownIcon active:[self.railScreen isEqualToString:@"down"]];
    [self applyChip:self.railLibBtn icon:self.railLibIcon active:[self.railScreen isEqualToString:@"lib"]];
    self.railBadge.hidden = self.railDlActive <= 0;
    if (self.railDlActive > 0) {
        self.railBadge.text = [@(self.railDlActive) stringValue];
        self.railBadge.backgroundColor = self.railDlFailed ? VDHexRGB(0xff7a9c) : VDHexRGB(0x3ecf8e);
        [self.railBadge sizeToFit];
        CGRect f = self.railBadge.frame;
        CGFloat bw = MAX(20, ceil(f.size.width) + 8);
        self.railBadge.frame = CGRectMake(56 - bw, 0, bw, 20);
    }
    self.railLibDot.hidden = !self.railLibNew;
    self.fabDot.hidden = !self.railDlDot;
}

/** Magnet drag: free Y (clamped 12pt from the edges), X springs back on
 *  release; a still tap forwards `download` like the Expo FAB. */
- (void)fabPanned:(UIPanGestureRecognizer *)g {
    switch (g.state) {
        case UIGestureRecognizerStateBegan: {
            self.fabDragOrigin = self.fab.center;
            self.fabMoved = NO;
            break;
        }
        case UIGestureRecognizerStateChanged: {
            CGPoint t = [g translationInView:self.view];
            if (fabs(t.x) > 4 || fabs(t.y) > 4) self.fabMoved = YES;
            CGFloat minY = 47;
            CGFloat maxY = self.view.bounds.size.height - 47;
            CGFloat y = self.fabDragOrigin.y + t.y;
            if (y < minY) y = minY;
            if (y > maxY) y = maxY;
            self.fab.center = CGPointMake(self.fabDragOrigin.x + t.x, y);
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            self.fabOffsetY = self.fab.center.y - self.fabBaseCenter.y;
            [UIView animateWithDuration:0.45
                                  delay:0
                 usingSpringWithDamping:0.72
                  initialSpringVelocity:0.4
                                options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                self.fab.center = CGPointMake(self.fabBaseCenter.x, self.fab.center.y);
            } completion:nil];
            break;
        }
        default:
            break;
    }
}

- (void)fabTapped {
    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"rail",
        @"payload": @{ @"item": @"download" },
    }];
}

#pragma mark - Tabs (Q016, Q046)

- (WKWebView *)activeTab {
    if (self.activeTabIndex < 0 || self.activeTabIndex >= (NSInteger)self.tabs.count) {
        return self.tabs.firstObject;
    }
    return self.tabs[self.activeTabIndex];
}

- (void)selectTabAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.tabs.count || index == self.activeTabIndex) return;
    WKWebView *previous = self.tabs[self.activeTabIndex];
    WKWebView *next = self.tabs[index];
    // Alpha, never removal: detaching a WKWebView destroys its render surface
    // and forces a full repaint when it comes back.
    [self resetPaneForWebView:previous];
    if (!previous.superview) [self.view insertSubview:previous belowSubview:self.chrome];
    previous.frame = self.view.bounds;
    previous.alpha = 0.0;
    previous.userInteractionEnabled = NO;
    // Tab switches always resume the fullscreen-behind-chrome layout; the UI
    // re-sends browserPane for the pane window if it still wants one.
    [self resetPaneForWebView:next];
    [self.view insertSubview:next belowSubview:self.chrome];
    next.frame = self.view.bounds;
    next.alpha = 1.0;
    next.userInteractionEnabled = YES;
    self.activeTabIndex = index;
    [self relayNavStateForWebView:next];
}

/**
 * Mirror the chrome's tab list. The web UI owns tab ids/order/active index and
 * pushes the whole list via `syncTabs`; this keeps ONE live WKWebView per tab,
 * so switching back restores that tab's page (and playback) instead of showing
 * the previous tab's content. Before this the shell only ever had one browsing
 * WebView â€” every tab switch either navigated it or left it on the old page.
 */
- (void)applySyncTabs:(NSDictionary *)payload {
    NSArray *list = [payload[@"tabs"] isKindOfClass:NSArray.class] ? payload[@"tabs"] : nil;
    if (!list.count) return;

    WKWebView *previousActive = [self activeTab];
    NSMutableArray<WKWebView *> *next = [NSMutableArray arrayWithCapacity:list.count];
    NSMutableDictionary<NSString *, WKWebView *> *nextById = [NSMutableDictionary dictionaryWithCapacity:list.count];
    BOOL adoptedInitial = NO;

    for (NSDictionary *item in list) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        id rawId = item[@"id"];
        NSString *tabId = [rawId isKindOfClass:NSString.class] ? rawId : (rawId ? [rawId description] : @"");
        if (!tabId.length) continue;

        WKWebView *web = self.tabViewsById[tabId];
        if (!web && !adoptedInitial && self.tabs.count == 1 && self.tabViewsById.count == 0) {
            // First sync: adopt the shell's initial empty browsing view instead
            // of creating (and immediately discarding) a brand-new WebView.
            web = self.tabs.firstObject;
            adoptedInitial = YES;
        }
        if (!web) {
            web = [[WKWebView alloc] initWithFrame:self.view.bounds
                                    configuration:[self browsingConfiguration]];
            web.navigationDelegate = self;
            web.customUserAgent = kSafariDesktopUA;
            web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [self.view insertSubview:web belowSubview:self.chrome];
            NSString *urlString = [item[@"url"] isKindOfClass:NSString.class] ? item[@"url"] : nil;
            NSURL *url = urlString.length ? [NSURL URLWithString:urlString] : nil;
            if (url) [web loadRequest:[NSURLRequest requestWithURL:url]];
        }
        if ([next containsObject:web]) continue;   // duplicate id â€” keep the first
        [next addObject:web];
        nextById[tabId] = web;
    }
    if (!next.count) return;

    // Destroy browsing views for tabs the chrome closed.
    for (WKWebView *web in self.tabs) {
        if ([next containsObject:web]) continue;
        [web stopLoading];
        [web.configuration.userContentController removeScriptMessageHandlerForName:kVDHandler];
        [web removeFromSuperview];
    }

    self.tabs = next;
    self.tabViewsById = nextById;

    NSInteger active = [payload[@"activeIndex"] isKindOfClass:NSNumber.class]
        ? [payload[@"activeIndex"] integerValue]
        : self.activeTabIndex;
    active = MAX(0, MIN((NSInteger)next.count - 1, active));
    WKWebView *current = next[(NSUInteger)active];
    BOOL switched = (current != previousActive);
    self.activeTabIndex = active;

    // EVERY tab view stays in the hierarchy. Removing a WKWebView from its
    // superview tears down its render surface, so the next insert has to
    // repaint the whole page â€” that was the blank "loading" flash on every
    // tab switch. Visibility is alpha only: inactive tabs keep their live
    // pages (and playback) mounted and come back instantly, like Safari.
    //
    // If the page slot is open, the switch is a CUT inside it: the incoming
    // page takes the outgoing page's frame in the same container, so there is
    // no reset + fade-through-blank (that read as "the visuals dropped").
    BOOL paneUp = (self.paneContainer != nil && self.paneRevealed && !self.paneContainer.hidden);
    CGRect paneFrame = CGRectZero;
    if (paneUp && previousActive && previousActive.superview == self.paneContainer) {
        paneFrame = previousActive.frame;
    }

    for (WKWebView *web in next) {
        if (!web.superview) {
            web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [self.view insertSubview:web belowSubview:self.chrome];
            web.frame = self.view.bounds;
        }
        BOOL on = (web == current);
        web.alpha = on ? 1.0 : 0.0;
        web.userInteractionEnabled = on;
    }

    if (switched && paneUp && paneFrame.size.width > 0) {
        current.autoresizingMask = UIViewAutoresizingNone;
        current.layer.cornerRadius = 0;   // the container clips
        current.layer.masksToBounds = NO;
        [self.paneContainer addSubview:current];
        current.frame = paneFrame;
        [self.paneContainer bringSubviewToFront:current];
        [self.view bringSubviewToFront:self.paneContainer];
        current.alpha = 1.0;
        current.userInteractionEnabled = YES;
        self.paneRevealed = YES;
    } else if (switched || !current.superview) {
        [self resetPaneForWebView:current];
        current.frame = self.view.bounds;
        [self.view insertSubview:current belowSubview:self.chrome];
        current.alpha = 1.0;
        current.userInteractionEnabled = YES;
    }
    if (switched) [self relayNavStateForWebView:current];
}

- (void)addTabWithURL:(NSString *)urlString {
    if ((NSInteger)self.tabs.count >= kMaxTabs) return;
    WKWebView *web = [[WKWebView alloc] initWithFrame:self.view.bounds
                                        configuration:[self browsingConfiguration]];
    web.navigationDelegate = self;
    web.customUserAgent = kSafariDesktopUA;
    web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view insertSubview:web belowSubview:self.chrome];
    [self.tabs addObject:web];
    [self selectTabAtIndex:(NSInteger)self.tabs.count - 1];
    if (urlString.length) {
        [web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:urlString]]];
    }
}

- (void)closeTabAtIndex:(NSInteger)index {
    if (self.tabs.count <= 1 || index < 0 || index >= (NSInteger)self.tabs.count) return;
    BOOL wasActive = (index == self.activeTabIndex);
    WKWebView *target = self.tabs[index];
    [target stopLoading];
    [target.configuration.userContentController removeScriptMessageHandlerForName:kVDHandler];
    [target removeFromSuperview];
    [self.tabs removeObjectAtIndex:index];

    if (index < self.activeTabIndex) {
        self.activeTabIndex -= 1;
    }
    if (self.activeTabIndex >= (NSInteger)self.tabs.count) {
        self.activeTabIndex = self.tabs.count - 1;
    }
    if (wasActive) {
        WKWebView *next = self.tabs[self.activeTabIndex];
        [self resetPaneForWebView:next];
        next.frame = self.view.bounds;
        [self.view insertSubview:next belowSubview:self.chrome];
    }
}

#pragma mark - Native -> chrome (bridge.ts envelope)

- (void)sendToChrome:(NSDictionary *)envelope {
    NSData *data = [NSJSONSerialization dataWithJSONObject:envelope options:0 error:NULL];
    if (!data) return;
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSString *js = [NSString stringWithFormat:@"window.postMessage(%@, '*');", json];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.chrome evaluateJavaScript:js completionHandler:nil];
    });
}

- (void)forwardDetection:(NSDictionary *)body fromWebView:(WKWebView *)web {
    if (web != [self activeTab]) return; // Q046: active tab only
    NSDictionary *payload = body[@"payload"];
    if (![payload isKindOfClass:NSDictionary.class]) return;
    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"detect",
        @"payload": payload,
    }];
}

#pragma mark - On-device analysis (the .ipa ships NO HTTP server)

/** Pull an 11-char YouTube video id out of any youtube URL shape
 *  (watch?v=, youtu.be/, /shorts/, /embed/, /live/). Returns nil if the
 *  URL is not a YouTube watchable-video link. */
static NSString *VDVideoIdFromURL(NSString *urlString) {
    if (![urlString isKindOfClass:NSString.class]) return nil;
    static NSRegularExpression *re = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // (?:(?:www|m)\.)?youtube\.com/... or youtu.be/...
        re = [NSRegularExpression
            regularExpressionWithPattern:@"(?:youtu\\.be/|youtube\\.com/(?:watch\\?(?:[^#]*&)?v=|shorts/|embed/|live/|v/))([A-Za-z0-9_-]{11})"
                                 options:0
                                   error:NULL];
    });
    NSRange all = NSMakeRange(0, urlString.length);
    NSTextCheckingResult *m = [re firstMatchInString:urlString options:0 range:all];
    if (!m || m.numberOfRanges < 2) return nil;
    return [urlString substringWithRange:[m rangeAtIndex:1]];
}

/** The ANDROID_VR innertube client is the one client YouTube still answers
 *  with plain, un-ciphered `url` fields on every format. The WEB client (what
 *  a desktop browser asks for) returns streamingData with NO urls at all â€”
 *  only `serverAbrStreamingUrl` and a signatureCipher on the single muxed
 *  format â€” so a watch-page scrape can never yield a downloadable stream.
 *  Verified: 27/27 formats with direct urls, Range requests serve real MP4. */
static NSString *const kVDPlayerEndpoint =
    @"https://www.youtube.com/youtubei/v1/player?prettyPrint=false";
static NSString *const kVDPlayerUA =
    @"com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12; en_US) gzip";

/**
 * Entry point from the chrome's `analyze` action.
 *
 * The reason the app used to report `Login required` is NOT the network: the
 * same innertube call that answers LOGIN_REQUIRED from NSURLSession returns
 * `status: OK` with 27 plain, un-ciphered URLs when it runs INSIDE the loaded
 * YouTube page, because then it carries that page's cookies/session. So the
 * page is asked first; the native POST is only a fallback.
 */
- (void)analyzeURLString:(NSString *)urlString requestId:(NSString *)requestId {
    NSString *videoId = VDVideoIdFromURL(urlString);
    [self localPushLog:[NSString stringWithFormat:@"analyze: req=%@ videoId=%@ url=%@", requestId ?: @"?", videoId ?: @"(none)", urlString ?: @""]];
    if (!videoId.length) {
        // Not a YouTube watchable URL â€” the UI falls back to treating the
        // link as a direct media stream.
        self.analyzeVia = @"none";
        [self sendAnalyzeResult:requestId ok:NO videoDetails:nil streamingData:nil status:nil];
        return;
    }
    // The UI asks for analysis at the START of the search animation, before
    // the page has loaded, so this usually queues and resolves once the
    // detached extract page is up.
    self.analyzePageStatus = nil;
    self.pendingAnalyze[videoId] = requestId;
    [self ensureExtractWeb];
    [self flushPendingAnalyze];
    if (self.pendingAnalyze.count) [self scheduleAnalyzeRetry:0];
}

/** Load the detached youtube.com page that hosts the analysis fetch. */
- (void)ensureExtractWeb {
    if (self.extractWeb) return;
    // Deliberately NOT browsingConfiguration: that one installs the `vd`
    // message handler (a retain cycle per view) and the page sniffer, which
    // would report the extract page's own videos as detections. Only the data
    // store matters here â€” it is what carries the YouTube session cookies.
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
    config.allowsInlineMediaPlayback = YES;
    config.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    WKWebView *web = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 1024, 768)
                                        configuration:config];
    web.navigationDelegate = self;
    web.customUserAgent = kSafariDesktopUA;
    self.extractWeb = web;   // never added to the view hierarchy: invisible
    [web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/"]]];
}

/** Run every queued analysis through the extract page, once it is ready. */
- (void)flushPendingAnalyze {
    if (!self.pendingAnalyze.count) return;
    NSDictionary *queued = [self.pendingAnalyze copy];
    NSMutableDictionary *remaining = [NSMutableDictionary dictionary];
    [queued enumerateKeysAndObjectsUsingBlock:^(NSString *vid, NSString *reqId, BOOL *stop) {
        (void)stop;
        // Prefer the active browsing tab when it's already on this watch page â€”
        // the page's own player has the resolved, session-valid streams.
        WKWebView *active = [self activeTab];
        NSString *activeUrl = active.URL.absoluteString ?: @"";
        BOOL activeHasVideo = (vid.length > 0 && [activeUrl containsString:vid]);
        if (activeHasVideo) {
            [self runPageAnalysisInWebView:active videoId:vid requestId:reqId];
            return;
        }
        if (self.extractReady && self.extractWeb) {
            [self runPageAnalysisInWebView:self.extractWeb videoId:vid requestId:reqId];
            return;
        }
        remaining[vid] = reqId;
    }];
    self.pendingAnalyze = remaining;
}

/** Run any queued analysis whose page is now loaded and showing that video. */

/** Poll for the page to land (SPA navigations never fire didFinish), then give
 *  up on the page path and fall back to the native POST so the UI still gets a
 *  named YouTube status instead of a silent timeout. */
- (void)scheduleAnalyzeRetry:(NSInteger)tick {
    if (tick == 0) {
        if (self.analyzeRetryActive) return;
        self.analyzeRetryActive = YES;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf flushPendingAnalyze];
        if (!strongSelf.pendingAnalyze.count) {
            strongSelf.analyzeRetryActive = NO;
            return;
        }
        // Keep retrying longer; the active watch tab may become ready later.
        // The native fallback is last resort (often LOGIN_REQUIRED).
        if (tick >= 25) {
            strongSelf.analyzeRetryActive = NO;
            NSDictionary *left = [strongSelf.pendingAnalyze copy];
            [strongSelf.pendingAnalyze removeAllObjects];
            [left enumerateKeysAndObjectsUsingBlock:^(NSString *vid, NSString *reqId, BOOL *stop) {
                (void)stop;
                [strongSelf localPushLog:[NSString stringWithFormat:@"analyze: retries exhausted for %@, falling back to native", vid]];
                [strongSelf analyzeWithNativeRequest:vid requestId:reqId];
            }];
            return;
        }
        [strongSelf scheduleAnalyzeRetry:tick + 1];
    });
}

/** Ask the loaded page for the player response. Runs in the page's own world so
 *  `fetch(..., credentials:'include')` sends the YouTube session cookies. */
- (void)runPageAnalysisInWebView:(WKWebView *)web
                         videoId:(NSString *)videoId
                       requestId:(NSString *)requestId {
    if (!web) {
        [self analyzeWithNativeRequest:videoId requestId:requestId];
        return;
    }
    NSString *script =
        @"return await (async function(){"
         "  function pick(pr, via){"
         "    if(!pr || !pr.streamingData) return null;"
         "    var sd = pr.streamingData;"
         "    var fmts = (sd.formats||[]).concat(sd.adaptiveFormats||[]);"
         "    if(!fmts.length) return null;"
         "    var ps = pr.playabilityStatus || {};"
         "    return JSON.stringify({ status: ps.status || 'OK', videoDetails: pr.videoDetails || null, streamingData: sd, via: via });"
         "  }"
         "  for (var i=0;i<20;i++){"
         "    try { var p=document.getElementById('movie_player'); if(p && typeof p.getPlayerResponse==='function'){ var r=pick(p.getPlayerResponse(),'player'); if(r) return r; } } catch(e) {}"
         "    try { var r2=pick(window.ytInitialPlayerResponse,'initial'); if(r2) return r2; } catch(e) {}"
         "    await new Promise(function(res){ setTimeout(res, 500); });"
         "  }"
         "  try {"
         "    const res = await fetch('https://www.youtube.com/youtubei/v1/player?prettyPrint=false', {"
         "      method: 'POST', credentials: 'include',"
         "      headers: { 'Content-Type': 'application/json' },"
         "      body: JSON.stringify({ context: { client: { clientName: 'WEB', clientVersion: '2.20240101', hl: 'en', gl: 'US' } }, videoId: videoId, contentCheckOk: true, racyCheckOk: true })"
         "    });"
         "    if (!res.ok) return JSON.stringify({ http: res.status, via: 'web' });"
         "    const j = await res.json();"
         "    const ps = j.playabilityStatus || {};"
         "    return JSON.stringify({ status: ps.status || null, reason: ps.reason || null, videoDetails: j.videoDetails || null, streamingData: j.streamingData || null, via: 'web' });"
         "  } catch(e) {"
         "    return JSON.stringify({ err: String(e), via: 'web' });"
         "  }"
         "})();";
    __weak typeof(self) weakSelf = self;
    [web callAsyncJavaScript:script
                   arguments:@{ @"videoId": videoId }
                     inFrame:nil
              inContentWorld:WKContentWorld.pageWorld
           completionHandler:^(id result, NSError *error) {
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        (void)error;
        NSString *json = [result isKindOfClass:NSString.class] ? (NSString *)result : nil;
        NSDictionary *parsed = nil;
        if (json.length) {
            parsed = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                     options:0 error:NULL];
        }
        NSDictionary *streaming = [parsed[@"streamingData"] isKindOfClass:NSDictionary.class]
            ? parsed[@"streamingData"] : nil;
        NSString *status = [parsed[@"status"] isKindOfClass:NSString.class]
            ? parsed[@"status"] : nil;
        NSString *reason = [parsed[@"reason"] isKindOfClass:NSString.class]
            ? parsed[@"reason"] : nil;
        // Remember what the page path said even if we end up on the fallback:
        // that is the difference between "the session trick failed" and "the
        // page never loaded at all", and it costs nothing to carry.
        if (status.length || reason.length) {
            strongSelf.analyzePageStatus = status.length
                ? [NSString stringWithFormat:@"page:%@", status]
                : [NSString stringWithFormat:@"page:err %@", reason];
        }
        if (streaming) {
            NSDictionary *details = [parsed[@"videoDetails"] isKindOfClass:NSDictionary.class]
                ? parsed[@"videoDetails"] : nil;
            strongSelf.analyzeVia = @"page";
            [strongSelf sendAnalyzeResult:requestId
                                       ok:YES
                             videoDetails:details
                            streamingData:streaming
                                  status:status];
            return;
        }
        // Page refused or the script failed â€” still try the native POST.
        [strongSelf localPushLog:[NSString stringWithFormat:@"analyze: page path no stream (status=%@ reason=%@ err=%@) -> native", status ?: @"nil", reason ?: @"nil", error.localizedDescription ?: @"nil"]];
        [strongSelf analyzeWithNativeRequest:videoId requestId:requestId];
    }];
}

- (void)analyzeWithNativeRequest:(NSString *)videoId requestId:(NSString *)requestId {
    self.analyzeVia = @"native";
    if (!videoId.length) {
        [self sendAnalyzeResult:requestId ok:NO videoDetails:nil streamingData:nil status:nil];
        return;
    }
    NSDictionary *body = @{
        @"context": @{
            @"client": @{
                @"clientName": @"ANDROID_VR",
                @"clientVersion": @"1.60.19",
                @"androidSdkVersion": @34,
                @"hl": @"en",
                @"gl": @"US",
            },
        },
        @"videoId": videoId,
        @"contentCheckOk": @YES,
        @"racyCheckOk": @YES,
    };
    NSError *jsonErr = nil;
    NSData *postData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jsonErr];
    if (!postData || jsonErr) {
        [self sendAnalyzeResult:requestId ok:NO videoDetails:nil streamingData:nil status:nil];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kVDPlayerEndpoint]];
    req.HTTPMethod = @"POST";
    req.HTTPBody = postData;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:kVDPlayerUA forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"28" forHTTPHeaderField:@"X-Youtube-Client-Name"];
    [req setValue:@"1.60.19" forHTTPHeaderField:@"X-Youtube-Client-Version"];
    [req setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
    [req setValue:[NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@", videoId]
   forHTTPHeaderField:@"Referer"];
    [req setTimeoutInterval:25];

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task =
        [NSURLSession.sharedSession dataTaskWithRequest:req
                                      completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSDictionary *details = nil, *streaming = nil;
        NSString *statusStr = nil;
        if (data && !err) {
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([json isKindOfClass:NSDictionary.class]) {
                if ([json[@"videoDetails"] isKindOfClass:NSDictionary.class]) details = json[@"videoDetails"];
                if ([json[@"streamingData"] isKindOfClass:NSDictionary.class]) streaming = json[@"streamingData"];
                id ps = [json[@"playabilityStatus"] isKindOfClass:NSDictionary.class] ? json[@"playabilityStatus"][@"status"] : nil;
                if ([ps isKindOfClass:[NSString class]]) statusStr = (NSString *)ps;
            }
        }
        [weakSelf sendAnalyzeResult:requestId
                                 ok:(streaming != nil)
                       videoDetails:details
                      streamingData:streaming
                            status:statusStr];
    }];
    [task resume];
}

- (void)sendAnalyzeResult:(NSString *)requestId
                       ok:(BOOL)ok
             videoDetails:(NSDictionary *)details
            streamingData:(NSDictionary *)streaming
                  status:(NSString *)status {
    if (!requestId.length) return;
    NSMutableDictionary *payload = [NSMutableDictionary dictionaryWithCapacity:4];
    payload[@"id"] = requestId;
    payload[@"ok"] = @(ok);
    if (status) payload[@"status"] = status;
    NSString *via = self.analyzeVia;
    if ([via isEqualToString:@"native"] && self.analyzePageStatus.length) {
        // The page path ran first and got a definite answer â€” say so, otherwise
        // a native LOGIN_REQUIRED hides the fact that the session attempt was
        // made and what it returned.
        via = [NSString stringWithFormat:@"native after %@", self.analyzePageStatus];
    }
    if (via.length) payload[@"via"] = via;
    [self localPushLog:[NSString stringWithFormat:@"analyze: result req=%@ ok=%@ status=%@ via=%@", requestId, ok ? @"YES" : @"NO", status ?: @"(nil)", via ?: @"(nil)"]];
    if (details) payload[@"videoDetails"] = details;
    if (streaming) payload[@"streamingData"] = streaming;

    NSString *hls = [streaming[@"hlsManifestUrl"] isKindOfClass:NSString.class] ? streaming[@"hlsManifestUrl"] : nil;
    if (ok && hls.length) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            __strong typeof(self) self2 = weakSelf;
            if (!self2) return;
            NSString *manifest = [NSString stringWithContentsOfURL:[NSURL URLWithString:hls] encoding:NSUTF8StringEncoding error:nil];
            if (!manifest.length) {
                NSData *d = [NSData dataWithContentsOfURL:[NSURL URLWithString:hls]];
                if (d) manifest = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            }
            if (manifest.length) payload[@"hlsManifest"] = manifest;
            dispatch_async(dispatch_get_main_queue(), ^{ [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"analyze-result", @"payload": payload }]; });
        });
        return;
    }

    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"analyze-result",
        @"payload": payload,
    }];
}

#pragma mark - Framed browsing pane (v1-spec Â§1, browser-slot)

/** Undo the pane treatment on a browsing view that is going away from the slot. */
- (void)resetPaneForWebView:(WKWebView *)web {
    if (!web) return;
    if (web.superview == _paneContainer) [web removeFromSuperview];
    web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    web.layer.cornerRadius = 0;
    web.layer.masksToBounds = NO;
    // Fullscreen behind the chrome: visible, untransformed, touchable.
    self.paneRevealed = NO;
    [web.layer removeAllAnimations];
    web.alpha = 1.0;
    web.transform = CGAffineTransformIdentity;
    web.userInteractionEnabled = YES;
    if (_paneContainer) {
        [_paneContainer.layer removeAllAnimations];
        _paneContainer.transform = CGAffineTransformIdentity;
        _paneContainer.alpha = 1.0;
        _paneContainer.hidden = YES;
        _paneContainer.userInteractionEnabled = YES;
    }
}

/**
 * Reveal/hide the placed pane, mirroring the UI's animation (fade + 16pt
 * slide-in, 350 ms in / 220 ms out). The page keeps loading while hidden â€”
 * alpha, not `hidden`, so WebKit never suspends rendering.
 */
- (void)setPaneVisible:(BOOL)visible onView:(UIView *)view animated:(BOOL)animated {
    if (!view) return;
    if (self.paneRevealed == visible) {
        // Already there: pin the resting state (mid-flight frame changes can't drift).
        view.alpha = visible ? 1.0 : 0.0;
        view.hidden = NO;
        view.userInteractionEnabled = visible;
        return;
    }
    self.paneRevealed = visible;
    view.hidden = NO;
    view.userInteractionEnabled = visible;
    if (!animated) {
        [view.layer removeAllAnimations];
        view.alpha = visible ? 1.0 : 0.0;
        view.transform = visible ? CGAffineTransformIdentity : CGAffineTransformMakeTranslation(0, 16);
        return;
    }
    // Start from the far end so the slide always reads as motion.
    view.transform = visible ? CGAffineTransformMakeTranslation(0, 16) : CGAffineTransformIdentity;
    [UIView animateWithDuration:(visible ? 0.35 : 0.22)
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        view.alpha = visible ? 1.0 : 0.0;
        view.transform = visible ? CGAffineTransformIdentity : CGAffineTransformMakeTranslation(0, 16);
    } completion:nil];
}

/**
 * Lifts the ACTIVE browsing WebView ABOVE the transparent chrome and pins it
 * to the rect the web UI reports for its `.browser-slot` element, so a search
 * opens its page inside our own shell instead of full-bleed behind it.
 *
 * The slot is reported in CSS pixels; with a width=device-width page one CSS
 * pixel is one point, and the chrome WebView has no content inset, so its
 * viewport origin equals self.view's origin.
 *
 * payload == nil (the UI outside the load window) drops the view back to
 * fullscreen BEHIND the chrome.
 */
- (void)applyBrowserPane:(NSDictionary *)payload {
    WKWebView *web = [self activeTab];
    if (!web) return;

    NSNumber *x = payload[@"x"];
    NSNumber *y = payload[@"y"];
    NSNumber *w = payload[@"w"];
    NSNumber *h = payload[@"h"];
    BOOL frameable = [x isKindOfClass:NSNumber.class] && [y isKindOfClass:NSNumber.class]
        && [w isKindOfClass:NSNumber.class] && [h isKindOfClass:NSNumber.class]
        && w.doubleValue >= 1 && h.doubleValue >= 1;

    if (!frameable) {
        [self resetPaneForWebView:web];
        if (web.superview) [self.view insertSubview:web belowSubview:self.chrome];
        web.frame = self.view.bounds;
        // Home screen: nothing of this page is on screen, so stop it painting.
        // Leaving it at alpha 1 kept a full-screen (often video-playing) page
        // compositing underneath the animated chrome â€” the lag when going
        // home with YouTube in the background. alpha, not `hidden`: the page
        // stays alive, keeps its playback, and comes back without a reload.
        web.alpha = 0.0;
        web.userInteractionEnabled = NO;
        [self showRail];   // pane gone (home) â€” the rail returns
        return;
    }

    // `visible` false = placed but hidden (page loads behind the animation);
    // missing = legacy UI, which always wanted the pane shown.
    BOOL visible = ![payload[@"visible"] isKindOfClass:NSNumber.class]
        || [payload[@"visible"] boolValue];

    // Static-frame wipe: `frame` is the full slot â€” the WebView keeps that
    // size for the whole sweep (WK relayouts are what made the wipe lag and
    // reload Google pages). x/y/w/h is the currently visible clip rect that
    // the container follows; legacy payloads without `frame` fill it exactly.
    NSDictionary *frame = [payload[@"frame"] isKindOfClass:NSDictionary.class] ? payload[@"frame"] : nil;
    double fx = [frame[@"x"] isKindOfClass:NSNumber.class] ? [frame[@"x"] doubleValue] : x.doubleValue;
    double fy = [frame[@"y"] isKindOfClass:NSNumber.class] ? [frame[@"y"] doubleValue] : y.doubleValue;
    double fw = [frame[@"w"] isKindOfClass:NSNumber.class] ? [frame[@"w"] doubleValue] : w.doubleValue;
    double fh = [frame[@"h"] isKindOfClass:NSNumber.class] ? [frame[@"h"] doubleValue] : h.doubleValue;

    if (!self.paneContainer) {
        self.paneContainer = [[UIView alloc] initWithFrame:CGRectZero];
        self.paneContainer.backgroundColor = UIColor.clearColor;
    }
    if (!self.paneContainer.superview) [self.view addSubview:self.paneContainer];
    self.paneContainer.frame = CGRectMake(x.doubleValue, y.doubleValue, w.doubleValue, h.doubleValue);
    self.paneContainer.layer.cornerRadius = 18;
    self.paneContainer.layer.masksToBounds = YES;

    if (web.superview != self.paneContainer) {
        [self.paneContainer addSubview:web];
        web.autoresizingMask = UIViewAutoresizingNone;
        web.layer.cornerRadius = 0;   // the container clips â€” the webview never does
        web.layer.masksToBounds = NO;
        web.alpha = 1.0;             // the container fades, not the webview
        web.transform = CGAffineTransformIdentity;
        web.userInteractionEnabled = YES;
    }
    // Re-showing a page that went home parked it at alpha 0 (see the
    // non-frameable branch); the container's fade is the only visibility
    // animation, so the webview itself is always fully opaque here.
    web.alpha = 1.0;
    web.userInteractionEnabled = YES;
    web.frame = CGRectMake(fx - x.doubleValue, fy - y.doubleValue, fw, fh);
    [self.view bringSubviewToFront:self.paneContainer]; // over the chrome, clipped to the rect
    [self setPaneVisible:visible onView:self.paneContainer animated:YES];
    [self bringRailToFront];   // overlays always above the pane
    if (!visible) [self showRail];   // pane leaving (home sweep) â€” rail returns
}

#pragma mark - Page-load relay (drives the UI's load -> done gate)

/** Tell the chrome this browsing tab changed load state. */
- (void)relayPageLoadState:(NSString *)state
                       url:(NSString *)url
                   message:(NSString *)message {
    NSMutableDictionary *payload = [NSMutableDictionary dictionary];
    payload[@"tabIndex"] = @(self.activeTabIndex);
    payload[@"state"] = state;
    if (url.length) payload[@"url"] = url;
    if (message.length) payload[@"message"] = message;
    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"pageLoad",
        @"payload": payload,
    }];
}

/** Tell the chrome the active tab's history state (chevron enablement). */
- (void)relayNavStateForWebView:(WKWebView *)web {
    if (!web || web != [self activeTab]) return;
    NSUInteger idx = [self.tabs indexOfObject:web];
    if (idx == NSNotFound) return;
    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"navState",
        @"payload": @{
            @"tabIndex": @(idx),
            @"url": web.URL.absoluteString ?: @"",
            @"canGoBack": @(web.canGoBack),
            @"canGoForward": @(web.canGoForward),
        },
    }];
}

/** Only the visible tab's loads matter; about:blank is the shell's own
 *  placeholder and must not flip the UI's gate before a search starts. */
- (BOOL)shouldRelayLoadForWebView:(WKWebView *)webView {
    if (webView != [self activeTab]) return NO;
    NSString *url = webView.URL.absoluteString;
    return !(url.length == 0 || [url isEqualToString:@"about:blank"]);
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
    if (![self shouldRelayLoadForWebView:webView]) return;
    [self relayPageLoadState:@"start" url:webView.URL.absoluteString message:nil];
}

// canGoBack/canGoForward flip at commit â€” relay before the page finishes
// loading so the chevrons respond right after a back/forward tap.
- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
    if (webView != [self activeTab]) return;
    [self relayNavStateForWebView:webView];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    // The detached extract page just came up: queued analyses can run now.
    if (webView == self.extractWeb) {
        self.extractReady = YES;
        [self localPushLog:[NSString stringWithFormat:@"extractWeb: ready (%@)", webView.URL.absoluteString ?: @""]];
        [self flushPendingAnalyze];
        return;
    }
    if (![self shouldRelayLoadForWebView:webView]) return;
    [self relayPageLoadState:@"end" url:webView.URL.absoluteString message:nil];
    [self relayNavStateForWebView:webView];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation
      withError:(NSError *)error {
    [self relayLoadFailure:error forWebView:webView];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation
      withError:(NSError *)error {
    [self relayLoadFailure:error forWebView:webView];
}

/** Cancelled (-999) is not a failure â€” it fires on redirects, stop, and on
 *  every superseded provisional load (meta-refresh pages hit it constantly). */
- (void)relayLoadFailure:(NSError *)error forWebView:(WKWebView *)webView {
    if (![self shouldRelayLoadForWebView:webView]) return;
    if (error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) return;
    [self relayPageLoadState:@"error"
                         url:webView.URL.absoluteString
                     message:error.localizedDescription];
}

/** Block HTTP redirects that try to open the YouTube app (302 â†’ youtube://
 *  or itms-apps://). Without this, tapping a YouTube link can jump out of
 *  the in-app browser into the native YouTube app. */
- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse
                    decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    // Allow non-HTTP responses (file://, about:blank, etc.)
    if (![navigationResponse isKindOfClass:NSHTTPURLResponse.class]) {
        decisionHandler(WKNavigationResponsePolicyAllow);
        return;
    }
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)navigationResponse.response;
    NSInteger code = http.statusCode;
    // Only inspect redirects (3xx) â€” the Location header carries the target
    if (code >= 300 && code < 400) {
        NSString *location = http.allHeaderFields[@"Location"] ?: http.allHeaderFields[@"location"];
        if (location.length) {
            NSString *lower = location.lowercaseString;
            // YouTube app custom scheme, Apple app-store scheme, or YouTube's
            // own app-redirector URL patterns
            if ([lower hasPrefix:@"youtube://"] ||
                [lower hasPrefix:@"vnd.youtube://"] ||
                [lower hasPrefix:@"itms-apps://"] ||
                [lower containsString:@"intent://"] ||
                ([lower containsString:@"youtube.com"] && [lower containsString:@"app="])) {
                NSLog(@"[vd] Blocked YouTube app redirect: %@", location);
                decisionHandler(WKNavigationResponsePolicyCancel);
                return;
            }
        }
    }
    decisionHandler(WKNavigationResponsePolicyAllow);
}

/** m.youtube.com serves the mobile site (sticky mini-player and all) no
 *  matter the UA â€” rewrite top-level loads to www, like the Expo shell.
 *  Custom schemes (youtube://, vnd.youtube://, itms-apps:// â€¦) are CANCELLED:
 *  allowing them hands the URL to the system and iOS yanks the user out into
 *  the native app â€” an in-app browser must swallow those deep links. */
- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = navigationAction.request.URL;
    NSString *scheme = url.scheme.lowercaseString;
    static NSSet<NSString *> *webSchemes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        webSchemes = [NSSet setWithObjects:@"http", @"https", @"about", @"blob", @"data", nil];
    });
    if (scheme.length && ![webSchemes containsObject:scheme]) {
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    if (navigationAction.targetFrame.isMainFrame) {
        if ([url.host.lowercaseString isEqualToString:@"m.youtube.com"]) {
            NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
            comps.host = @"www.youtube.com";
            NSURL *fixed = comps.URL;
            if (fixed) {
                [webView loadRequest:[NSURLRequest requestWithURL:fixed]];
                decisionHandler(WKNavigationActionPolicyCancel);
                return;
            }
        }
    }
    // Universal-link handoff guard. A USER TAP on a plain https://www.youtube.com
    // link can be handed off to the native YouTube app by iOS â€” the link's
    // associated domain belongs to YouTube â€” so no youtube:// scheme ever
    // appears and the scheme filter above never fires. Cancelling the tap and
    // re-issuing it as a PROGRAMMATIC load keeps the URL inside this web view:
    // iOS only performs the handoff for user-initiated link activations, and a
    // loadRequest arrives as WKNavigationTypeOther, so it cannot loop.
    // Main-frame only: a subframe (iframe) re-issue would be wrong.
    if (navigationAction.navigationType == WKNavigationTypeLinkActivated
        && navigationAction.targetFrame.isMainFrame) {
        NSString *host = url.host.lowercaseString;
        BOOL isYouTube = [host isEqualToString:@"youtube.com"] || [host hasSuffix:@".youtube.com"] ||
                         [host isEqualToString:@"youtu.be"]   || [host hasSuffix:@".youtu.be"];
        if (isYouTube) {
            decisionHandler(WKNavigationActionPolicyCancel);
            [webView loadRequest:[NSURLRequest requestWithURL:url]];
            return;
        }
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

#pragma mark - Storage & Downloads (Q013, Q020, Q031, Q042, Q070)

- (NSString *)privateDownloadDirectory {
    // Q031-B: Private container (Library/), not Files-app Documents
    NSString *libDir = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    NSString *downloads = [libDir stringByAppendingPathComponent:@"Downloads"];
    if (![NSFileManager.defaultManager fileExistsAtPath:downloads]) {
        [NSFileManager.defaultManager createDirectoryAtPath:downloads withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    return downloads;
}

#pragma mark Job metadata (Stage E)

- (void)persistJobMeta {
    [[NSUserDefaults standardUserDefaults] setObject:self.jobMetaMap forKey:kJobMetaDefaultsKey];
}

- (void)setJobMeta:(NSDictionary *)meta forID:(NSString *)jobId {
    if (!jobId) return;
    if (meta) {
        self.jobMetaMap[jobId] = meta;
    } else {
        [self.jobMetaMap removeObjectForKey:jobId];
    }
    [self persistJobMeta];
}

- (NSString *)extensionForJob:(NSString *)jobId {
    NSString *ext = self.jobMetaMap[jobId][@"ext"];
    return ext.length ? ext : @"mp4";
}

- (void)clearJobTracking:(NSString *)jobId {
    [self.pausedJobs removeObjectForKey:jobId];
    [self.lastTickAt removeObjectForKey:jobId];
    [self.lastTickBytes removeObjectForKey:jobId];
    [self.lastSpeed removeObjectForKey:jobId];
    [self setJobMeta:nil forID:jobId];
}

#pragma mark Start / pause / resume / cancel / remove

- (void)startAVHLSDownloadWithID:(NSString *)jobId urlString:(NSString *)urlString title:(NSString *)title ext:(NSString *)ext {
    [self localPushLog:[NSString stringWithFormat:@"av: start job=%@ url=%@", jobId, [urlString substringToIndex:MIN((NSUInteger)120, urlString.length)]]];
    NSMutableDictionary *meta = [NSMutableDictionary dictionaryWithDictionary:self.jobMetaMap[jobId] ?: @{}];
    meta[@"url"] = urlString;
    meta[@"ext"] = @"movpkg";
    if (title.length) meta[@"title"] = title;
    [self setJobMeta:meta forID:jobId];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        [self sendToChrome:@{@"source":@"vd-native",@"type":@"download-progress",@"payload":@{@"id":jobId,@"status":@"error",@"error":@"Bad URL"}}];
        return;
    }
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSString *name = title.length ? title : @"video";
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    AVAssetDownloadTask *task = [self.avDownloadSession assetDownloadTaskWithURLAsset:asset assetTitle:name assetArtworkData:nil options:nil];
#pragma clang diagnostic pop
    if (!task) {
        [self localPushLog:[NSString stringWithFormat:@"av: failed to create task job=%@", jobId]];
        [self sendToChrome:@{@"source":@"vd-native",@"type":@"download-progress",@"payload":@{@"id":jobId,@"status":@"error",@"error":@"Could not create AV download task"}}];
        return;
    }
    task.taskDescription = jobId;
    self.avTaskJobMap[@(task.taskIdentifier)] = jobId;
    self.jobAVTaskMap[jobId] = task;
    [task resume];
    [self sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"downloading", @"stage": @"downloading", @"receivedBytes": @0, @"totalBytes": @0 } }];
}

- (void)startHLSDownloadWithID:(NSString *)jobId urlString:(NSString *)urlString title:(NSString *)title ext:(NSString *)ext {
    [self.hlsCancelled removeObject:jobId];
    [self localPushLog:[NSString stringWithFormat:@"hls: start job=%@ url=%@", jobId, [urlString substringToIndex:MIN((NSUInteger)120, urlString.length)]]];
    NSMutableDictionary *meta = [NSMutableDictionary dictionaryWithDictionary:self.jobMetaMap[jobId] ?: @{}];
    meta[@"url"] = urlString;
    meta[@"ext"] = ext.length ? ext : @"ts";
    if (title.length) meta[@"title"] = title;
    [self setJobMeta:meta forID:jobId];
    [self sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress",
        @"payload": @{ @"id": jobId, @"status": @"downloading", @"stage": @"downloading", @"receivedBytes": @0, @"totalBytes": @0 } }];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        __strong typeof(self) self2 = weakSelf;
        if (!self2) return;
        NSError *err = nil;
        NSString *playlist = [NSString stringWithContentsOfURL:[NSURL URLWithString:urlString] encoding:NSUTF8StringEncoding error:&err];
        if (!playlist.length) {
            NSData *d = [NSData dataWithContentsOfURL:[NSURL URLWithString:urlString] options:0 error:&err];
            if (d) playlist = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        }
        if (!playlist.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self2 localPushLog:[NSString stringWithFormat:@"hls: playlist fetch failed job=%@ err=%@", jobId, err.localizedDescription ?: @"unknown"]];
                [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"error", @"error": err.localizedDescription ?: @"Failed to fetch HLS playlist" } }];
            });
            return;
        }

        NSURL *baseURL = [NSURL URLWithString:urlString];
        NSArray<NSString *> *lines = [playlist componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        // If this is a master playlist, pick best RESOLUTION variant.
        BOOL isMaster = [playlist containsString:@"#EXT-X-STREAM-INF"];
        NSString *mediaURLString = urlString;
        if (isMaster) {
            int bestH = -1; int bestBW = -1; NSString *best = nil;
            for (NSUInteger i = 0; i < lines.count; i++) {
                NSString *l = [lines[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                if (![l hasPrefix:@"#EXT-X-STREAM-INF"]) continue;
                NSString *next = (i + 1 < lines.count) ? [lines[i+1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
                if (next.length == 0 || [next hasPrefix:@"#"]) continue;
                NSRegularExpression *reH = [NSRegularExpression regularExpressionWithPattern:@"RESOLUTION=\\d+x(\\d+)" options:0 error:nil];
                NSTextCheckingResult *mH = [reH firstMatchInString:l options:0 range:NSMakeRange(0, l.length)];
                int h = mH ? [[l substringWithRange:[mH rangeAtIndex:1]] intValue] : 0;
                NSRegularExpression *reB = [NSRegularExpression regularExpressionWithPattern:@"BANDWIDTH=(\\d+)" options:0 error:nil];
                NSTextCheckingResult *mB = [reB firstMatchInString:l options:0 range:NSMakeRange(0, l.length)];
                int bw = mB ? [[l substringWithRange:[mB rangeAtIndex:1]] intValue] : 0;
                if (h > bestH || (h == bestH && bw > bestBW)) { bestH = h; bestBW = bw; best = next; }
            }
            if (best.length) {
                NSURL *u = [NSURL URLWithString:best relativeToURL:baseURL];
                mediaURLString = u.absoluteString ?: best;
            }
            err = nil;
            NSString *media = [NSString stringWithContentsOfURL:[NSURL URLWithString:mediaURLString] encoding:NSUTF8StringEncoding error:&err];
            if (!media.length) { NSData *d=[NSData dataWithContentsOfURL:[NSURL URLWithString:mediaURLString] options:0 error:&err]; if(d) media=[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]; }
            if (!media.length) { dispatch_async(dispatch_get_main_queue(), ^{ [self2 localPushLog:[NSString stringWithFormat:@"hls: media playlist fetch failed job=%@ err=%@", jobId, err.localizedDescription ?: @"unknown"]]; [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"error", @"error": @"Failed to fetch HLS media playlist" } }]; }); return; }
            playlist = media;
            baseURL = [NSURL URLWithString:mediaURLString];
            lines = [playlist componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        }

        NSMutableArray<NSURL *> *segments = [NSMutableArray array];
        for (NSString *raw in lines) {
            NSString *l = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (l.length == 0 || [l hasPrefix:@"#"]) continue;
            NSURL *u = [NSURL URLWithString:l relativeToURL:baseURL];
            if (u) [segments addObject:u];
        }
        if (segments.count == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self2 localPushLog:[NSString stringWithFormat:@"hls: no segments job=%@", jobId]];
                [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"error", @"error": @"No HLS segments found" } }];
            });
            return;
        }
        [self2 localPushLog:[NSString stringWithFormat:@"hls: segments=%lu job=%@", (unsigned long)segments.count, jobId]];

        NSString *destDir = [self2 privateDownloadDirectory];
        NSString *useExt = ext.length ? ext : @"ts";
        NSString *destPath = [destDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", jobId, useExt]];
        NSString *tmpPath = [destDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.part", jobId]];
        [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
        [[NSFileManager defaultManager] createFileAtPath:tmpPath contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:tmpPath];
        if (!fh) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self2 localPushLog:[NSString stringWithFormat:@"hls: output file create failed job=%@", jobId]];
                [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"error", @"error": @"Could not create output file" } }];
            });
            return;
        }

        long long received = 0;
        NSUInteger total = segments.count;
        BOOL failed = NO;
        for (NSUInteger i = 0; i < total; i++) {
            if ([self2.hlsCancelled containsObject:jobId]) { failed = YES; break; }
            @autoreleasepool {
                NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:segments[i]];
                [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.7 Safari/605.1.15" forHTTPHeaderField:@"User-Agent"];
                if ([self2 activeTab].URL.absoluteString) { [req setValue:[self2 activeTab].URL.absoluteString forHTTPHeaderField:@"Referer"]; }
                __block NSData *data = nil;
                __block NSError *segErr = nil;
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e){ data=d; segErr=e; dispatch_semaphore_signal(sem);} ] resume];
                dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60*NSEC_PER_SEC)));
                if (!data.length) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self2 localPushLog:[NSString stringWithFormat:@"hls: segment failed job=%@ i=%lu/%lu err=%@", jobId, (unsigned long)i, (unsigned long)total, segErr.localizedDescription ?: @"unknown"]];
                        [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"error", @"error": segErr.localizedDescription ?: @"Failed to download HLS segment" } }];
                    });
                    failed = YES;
                } else {
                    [fh writeData:data];
                    received += (long long)data.length;
                    if (i % 3 == 0 || i == total - 1) {
                        long long totalBytes = (long long)((double)received / (double)(i + 1) * (double)total);
                        dispatch_async(dispatch_get_main_queue(), ^{ [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"downloading", @"stage": @"downloading", @"receivedBytes": @(received), @"totalBytes": @(totalBytes) } }]; });
                    }
                }
            }
            if (failed) break;
        }
        [fh closeFile];
        if (failed) {
            if ([self2.hlsCancelled containsObject:jobId]) {
                [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
                [self2.hlsCancelled removeObject:jobId];
            }
            return;
        }
        if ([[NSFileManager defaultManager] fileExistsAtPath:destPath]) { [[NSFileManager defaultManager] removeItemAtPath:destPath error:nil]; }
        [[NSFileManager defaultManager] moveItemAtPath:tmpPath toPath:destPath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self2 localPushLog:[NSString stringWithFormat:@"hls: complete job=%@ bytes=%lld segments=%lu", jobId, received, (unsigned long)total]];
            [self2 clearJobTracking:jobId];
            [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"complete", @"filePath": destPath, @"receivedBytes": @(received), @"totalBytes": @(received) } }];
            [self2 sendStorageInfo];
        });
    });
}

- (void)startNativeDownloadWithID:(NSString *)jobId urlString:(NSString *)urlString title:(NSString *)title ext:(NSString *)ext {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || !jobId) return;

    // HLS (.m3u8/manifest) - use AVAssetDownloadTask so iOS handles the stream.
    NSString *lower = urlString.lowercaseString;
    if ([lower containsString:@".m3u8"] || [lower containsString:@"hls_playlist"] || [lower containsString:@"hls_manifest"] || [lower containsString:@"hls_variant"]) {
        [self startAVHLSDownloadWithID:jobId urlString:urlString title:title ext:ext];
        return;
    }

    NSString *useExt = ext.length ? ext : @"mp4";

    // Surviving metadata from a previous attempt (relaunch or retry) keeps its
    // resumeData; everything else is refreshed from this request.
    NSMutableDictionary *meta = [NSMutableDictionary dictionaryWithDictionary:self.jobMetaMap[jobId] ?: @{}];
    meta[@"url"] = urlString;
    meta[@"ext"] = useExt;
    if (title.length) meta[@"title"] = title;
    [self setJobMeta:meta forID:jobId];
    [self.pausedJobs removeObjectForKey:jobId];

    NSURLSessionDownloadTask *task = nil;
    NSData *resumeData = meta[@"resumeData"];
    if ([resumeData isKindOfClass:NSData.class] && resumeData.length) {
        // D006: pick up where the failed attempt stopped.
        task = [self.downloadSession downloadTaskWithResumeData:resumeData];
        [meta removeObjectForKey:@"resumeData"];
        [self setJobMeta:meta forID:jobId];
    } else {
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        // Forward Safari UA and Referer per Q059
        [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.7 Safari/605.1.15" forHTTPHeaderField:@"User-Agent"];
        if ([self activeTab].URL.absoluteString) {
            [req setValue:[self activeTab].URL.absoluteString forHTTPHeaderField:@"Referer"];
        }
        WKWebView *wv = [self activeTab] ?: self.extractWeb;
        if (wv && [wv respondsToSelector:@selector(startDownloadUsingRequest:completionHandler:)]) {
            __weak typeof(self) weakSelf = self;
            [wv startDownloadUsingRequest:req completionHandler:^(WKDownload *download) {
                __strong typeof(self) self2 = weakSelf;
                if (!self2) return;
                if (!download) {
                    [self2 localPushLog:[NSString stringWithFormat:@"dl: wkdownload nil id=%@", jobId]];
                    [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"error", @"error": @"Could not start download" } }];
                    return;
                }
                download.delegate = self2;
                NSNumber *key = @((uintptr_t)download);
                self2.wkDownloadJobMap[key] = jobId;
                self2.jobWKDownloadKey[jobId] = key;
                [self2 localPushLog:[NSString stringWithFormat:@"dl: wkdownload started id=%@ ext=%@", jobId, useExt]];
            }];
            return;
        }
        NSURLSessionDownloadTask *t = [self.downloadSession downloadTaskWithRequest:req];
        task = t;
    }

    task.taskDescription = jobId;   // survives relaunch for rehydration
    self.taskJobMap[@(task.taskIdentifier)] = jobId;
    self.jobTaskMap[jobId] = task;
    self.lastTickAt[jobId] = nil;
    self.lastTickBytes[jobId] = nil;
    self.lastSpeed[jobId] = nil;
    [self localPushLog:[NSString stringWithFormat:@"dl: task started id=%@ ext=%@ hasResume=YES", jobId, useExt]];
    [task resume];
}

- (void)pauseNativeDownloadWithID:(NSString *)jobId {
    if (!jobId) return;
    self.pausedJobs[jobId] = @YES;
    NSURLSessionDownloadTask *task = self.jobTaskMap[jobId];
    if (task && task.state == NSURLSessionTaskStateRunning) {
        [task suspend];
    }
}

- (void)resumeNativeDownloadWithID:(NSString *)jobId {
    if (!jobId) return;
    [self.pausedJobs removeObjectForKey:jobId];

    NSURLSessionDownloadTask *task = self.jobTaskMap[jobId];
    if (task && task.state != NSURLSessionTaskStateCompleted) {
        [task resume];
        [self sendToChrome:@{
            @"source": @"vd-native",
            @"type": @"download-progress",
            @"payload": @{ @"id": jobId, @"status": @"downloading" },
        }];
        return;
    }

    // Task is gone (relaunch/eviction) â€” restart from stored metadata.
    NSDictionary *meta = self.jobMetaMap[jobId];
    NSString *url = meta[@"url"];
    if (url.length) {
        [self startNativeDownloadWithID:jobId urlString:url title:meta[@"title"] ext:meta[@"ext"]];
        [self sendToChrome:@{
            @"source": @"vd-native",
            @"type": @"download-progress",
            @"payload": @{ @"id": jobId, @"status": @"downloading" },
        }];
    }
}

- (void)cancelNativeDownloadWithID:(NSString *)jobId {
    [self.hlsCancelled addObject:jobId];
    NSURLSessionDownloadTask *task = self.jobTaskMap[jobId];
    if (task) {
        // Drop the mapping first so didCompleteWithError ignores the cancel.
        [self.taskJobMap removeObjectForKey:@(task.taskIdentifier)];
        [task cancel];
        [self.jobTaskMap removeObjectForKey:jobId];
    }
    [self clearJobTracking:jobId];
}

- (void)removeNativeDownloadWithID:(NSString *)jobId {
    if (!jobId) return;
    NSURLSessionDownloadTask *task = self.jobTaskMap[jobId];
    if (task) {
        [self.taskJobMap removeObjectForKey:@(task.taskIdentifier)];
        [task cancel];
        [self.jobTaskMap removeObjectForKey:jobId];
    }
    // Delete the saved file(s): current ext plus the legacy .mp4 name.
    NSString *dir = [self privateDownloadDirectory];
    NSSet *candidates = [NSSet setWithObjects:
                         [NSString stringWithFormat:@"%@.%@", jobId, [self extensionForJob:jobId]],
                         [NSString stringWithFormat:@"%@.mp4", jobId],
                         [NSString stringWithFormat:@"%@.m4a", jobId], nil];
    for (NSString *name in candidates) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) {
            [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
        }
    }
    [self clearJobTracking:jobId];
    [self sendStorageInfo];
}

#pragma mark Storage info (D038 file sweep, D018 free space)

- (void)sendStorageInfo {
    NSString *dir = [self privateDownloadDirectory];
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL] ?: @[];
    NSMutableArray *files = [NSMutableArray arrayWithCapacity:names.count];
    for (NSString *name in names) {
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:[dir stringByAppendingPathComponent:name] error:NULL];
        [files addObject:@{
            @"name": name,
            @"sizeBytes": attrs[NSFileSize] ?: @0,
        }];
    }
    NSNumber *free = nil;
    NSDictionary *fsAttrs = [NSFileManager.defaultManager attributesOfFileSystemForPath:NSHomeDirectory() error:NULL];
    if ([fsAttrs[NSFileSystemFreeSize] isKindOfClass:NSNumber.class]) {
        free = fsAttrs[NSFileSystemFreeSize];
    }
    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"storage-info",
        @"payload": @{
            @"files": files,
            @"freeBytes": free ?: @0,
        }
    }];
}

#pragma mark - NSURLSessionDownloadDelegate (Q013, Q019, Q020)

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask
                                           didWriteData:(int64_t)bytesWritten
                                      totalBytesWritten:(int64_t)totalBytesWritten
                              totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    NSString *jobId = self.taskJobMap[@(downloadTask.taskIdentifier)];
    if (!jobId) return;
    // Paused jobs stay paused in the UI even if suspend() is a no-op for
    // background-session tasks â€” just stop forwarding events.
    if (self.pausedJobs[jobId]) return;

    // Speed: EMA over throttled ticks (>= 250 ms apart).
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSNumber *prevAt = self.lastTickAt[jobId];
    NSNumber *prevBytes = self.lastTickBytes[jobId];
    long long speed = self.lastSpeed[jobId].longLongValue;
    if (prevAt && prevBytes && now - prevAt.doubleValue >= 0.25) {
        double dt = now - prevAt.doubleValue;
        long long raw = (long long)((totalBytesWritten - prevBytes.longLongValue) / dt);
        if (raw < 0) raw = 0;
        speed = (long long)(speed * 0.7 + raw * 0.3);
        self.lastSpeed[jobId] = @(speed);
        self.lastTickAt[jobId] = @(now);
        self.lastTickBytes[jobId] = @(totalBytesWritten);
    } else if (!prevAt) {
        self.lastTickAt[jobId] = @(now);
        self.lastTickBytes[jobId] = @(totalBytesWritten);
    } else {
        // Too soon since the last send â€” skip this callback entirely.
        return;
    }

    long long expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : 0;
    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"download-progress",
        @"payload": @{
            @"id": jobId,
            @"receivedBytes": @(totalBytesWritten),
            @"totalBytes": @(expected),
            @"speedBps": @(speed),
            @"stage": @"downloading",
            @"status": @"downloading",
        }
    }];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask
                              didFinishDownloadingToURL:(NSURL *)location {
    NSString *jobId = self.taskJobMap[@(downloadTask.taskIdentifier)];
    if (!jobId) return;

    NSInteger httpStatus = 0;
    if ([downloadTask.response isKindOfClass:NSHTTPURLResponse.class]) {
        httpStatus = ((NSHTTPURLResponse *)downloadTask.response).statusCode;
    }
    unsigned long long tmpSize = 0;
    NSDictionary *tmpAttrs = [NSFileManager.defaultManager attributesOfItemAtPath:location.path error:nil];
    tmpSize = [tmpAttrs fileSize];

    // Non-2xx (e.g. 403/429/404) or empty body means the download did not produce media.
    if ((httpStatus != 0 && (httpStatus < 200 || httpStatus >= 300)) || tmpSize == 0) {
        [self localPushLog:[NSString stringWithFormat:@"dl: bad response id=%@ http=%ld tmpBytes=%llu", jobId, (long)httpStatus, tmpSize]];
        [self clearJobTracking:jobId];
        [self sendToChrome:@{
            @"source": @"vd-native",
            @"type": @"download-progress",
            @"payload": @{
                @"id": jobId,
                @"status": @"error",
                @"error": [NSString stringWithFormat:@"Download failed (HTTP %ld, %llu bytes)", (long)httpStatus, tmpSize],
            }
        }];
        return;
    }

    NSString *destDir = [self privateDownloadDirectory];
    NSString *filename = [NSString stringWithFormat:@"%@.%@", jobId, [self extensionForJob:jobId]];
    NSString *destPath = [destDir stringByAppendingPathComponent:filename];

    // A retry after a partial move can leave a stale file behind.
    if ([NSFileManager.defaultManager fileExistsAtPath:destPath]) {
        [NSFileManager.defaultManager removeItemAtPath:destPath error:NULL];
    }
    NSError *moveErr = nil;
    [NSFileManager.defaultManager moveItemAtURL:location toURL:[NSURL fileURLWithPath:destPath] error:&moveErr];
    unsigned long long fileSize = 0;
    if (!moveErr) {
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:destPath error:nil];
        fileSize = [attrs fileSize];
    }
    [self localPushLog:[NSString stringWithFormat:@"dl: complete id=%@ bytes=%llu http=%ld file=%@ err=%@", jobId, fileSize, (long)httpStatus, filename, moveErr.localizedDescription ?: @"none"]];

    [self clearJobTracking:jobId];

    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"download-progress",
        @"payload": @{
            @"id": jobId,
            @"status": @"complete",
            @"filePath": destPath,
            @"receivedBytes": @(fileSize),
            @"totalBytes": @(fileSize),
        }
    }];
    // Refresh free space + file-presence sweep right after a save (D018, D038).
    [self sendStorageInfo];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    // AVAssetDownloadTask
    NSString *avJobId = self.avTaskJobMap[@(task.taskIdentifier)];
    if (avJobId) {
        if (!error) return; // success handled by didFinishDownloadingToURL
        [self localPushLog:[NSString stringWithFormat:@"av: error id=%@ code=%ld err=%@", avJobId, (long)error.code, error.localizedDescription ?: @"unknown"]];
        [self.avTaskJobMap removeObjectForKey:@(task.taskIdentifier)];
        [self.jobAVTaskMap removeObjectForKey:avJobId];
        [self clearJobTracking:avJobId];
        [self sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": avJobId, @"status": @"error", @"error": error.localizedDescription ?: @"Download failed" } }];
        return;
    }

    NSString *jobId = self.taskJobMap[@(task.taskIdentifier)];
    if (!jobId || !error) return;
    // User-initiated cancel already reported its own state (or is a pause).
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) return;
    if (self.pausedJobs[jobId]) return;
    [self localPushLog:[NSString stringWithFormat:@"dl: error id=%@ code=%ld err=%@ url=%@", jobId, (long)error.code, error.localizedDescription ?: @"unknown", [self.jobMetaMap[jobId][@"url"] ?: @"" substringToIndex:MIN((NSUInteger)80, ((NSString *)(self.jobMetaMap[jobId][@"url"] ?: @"")).length)]]];

    // Keep resume data so the next retry continues from this byte offset (D006).
    NSData *resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData];
    NSDictionary *meta = self.jobMetaMap[jobId];
    if ([resumeData isKindOfClass:NSData.class] && resumeData.length && meta) {
        NSMutableDictionary *next = [NSMutableDictionary dictionaryWithDictionary:meta];
        next[@"resumeData"] = resumeData;
        [self setJobMeta:next forID:jobId];
    }

    [self sendToChrome:@{
        @"source": @"vd-native",
        @"type": @"download-progress",
        @"payload": @{
            @"id": jobId,
            @"status": @"error",
            @"error": error.localizedDescription ?: @"Download failed",
        }
    }];
}

- (void)URLSessionDidFinishEventsForBackgroundURLSession:(NSURLSession *)session {
    dispatch_async(dispatch_get_main_queue(), ^{
        AppDelegate *app = (AppDelegate *)UIApplication.sharedApplication.delegate;
        if ([app isKindOfClass:AppDelegate.class] && app.backgroundSessionCompletionHandler) {
            app.backgroundSessionCompletionHandler();
            app.backgroundSessionCompletionHandler = nil;
        }
    });
}



#pragma mark - AVAssetDownloadDelegate

- (void)URLSession:(NSURLSession *)session assetDownloadTask:(AVAssetDownloadTask *)assetDownloadTask didFinishDownloadingToURL:(NSURL *)location {
    NSString *jobId = self.avTaskJobMap[@(assetDownloadTask.taskIdentifier)] ?: assetDownloadTask.taskDescription;
    if (!jobId) return;
    NSString *destDir = [self privateDownloadDirectory];
    NSString *filename = [NSString stringWithFormat:@"%@.movpkg", jobId];
    NSString *destPath = [destDir stringByAppendingPathComponent:filename];
    if ([NSFileManager.defaultManager fileExistsAtPath:destPath]) {
        [NSFileManager.defaultManager removeItemAtPath:destPath error:nil];
    }
    NSError *moveErr = nil;
    // movpkg is a directory package; moveItem works.
    [NSFileManager.defaultManager moveItemAtURL:location toURL:[NSURL fileURLWithPath:destPath] error:&moveErr];
    unsigned long long fileSize = 0;
    if (!moveErr) {
        // for package, rough size
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:destPath error:nil];
        fileSize = [attrs fileSize];
    }
    [self localPushLog:[NSString stringWithFormat:@"av: complete id=%@ bytes=%llu err=%@", jobId, fileSize, moveErr.localizedDescription ?: @"none"]];
    [self.avTaskJobMap removeObjectForKey:@(assetDownloadTask.taskIdentifier)];
    [self.jobAVTaskMap removeObjectForKey:jobId];
    [self clearJobTracking:jobId];
    [self sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"complete", @"filePath": destPath, @"receivedBytes": @(fileSize), @"totalBytes": @(fileSize) } }];
    [self sendStorageInfo];
}

- (void)URLSession:(NSURLSession *)session assetDownloadTask:(AVAssetDownloadTask *)assetDownloadTask didLoadTimeRange:(CMTimeRange)timeRange totalTimeRangesLoaded:(NSArray<NSValue *> *)loadedTimeRanges timeRangeExpectedToLoad:(CMTimeRange)timeRangeExpectedToLoad {
    NSString *jobId = self.avTaskJobMap[@(assetDownloadTask.taskIdentifier)] ?: assetDownloadTask.taskDescription;
    if (!jobId) return;
    float total = 0;
    for (NSValue *v in loadedTimeRanges) {
        CMTimeRange r = [v CMTimeRangeValue];
        total += (float)CMTimeGetSeconds(r.duration);
    }
    float expected = (float)CMTimeGetSeconds(timeRangeExpectedToLoad.duration);
    if (expected <= 0) return;
    int pct = (int)MIN(100, (total / expected) * 100.0f);
    static NSMutableDictionary<NSString*, NSNumber*> *lastPct = nil;
    if (!lastPct) lastPct = [NSMutableDictionary dictionary];
    int prev = [lastPct[jobId] intValue];
    if (pct == prev && pct != 100) return;
    lastPct[jobId] = @(pct);
    [self sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"downloading", @"receivedBytes": @(pct), @"totalBytes": @100 } }];
}

#pragma mark - WKDownloadDelegate

- (NSString *)vd_jobIdForDownload:(WKDownload *)download {
    if (!download) return nil;
    NSNumber *key = @((uintptr_t)download);
    return self.wkDownloadJobMap[key];
}

- (void)vd_cleanupWKDownload:(WKDownload *)download jobId:(NSString *)jobId {
    NSNumber *key = @((uintptr_t)download);
    if (key) [self.wkDownloadJobMap removeObjectForKey:key];
    if (jobId) [self.jobWKDownloadKey removeObjectForKey:jobId];
}

- (void)download:(WKDownload *)download decideDestinationUsingResponse:(NSURLResponse *)response suggestedFilename:(NSString *)suggestedFilename completionHandler:(void (^)(NSURL * _Nullable destination))completionHandler {
    NSString *jobId = [self vd_jobIdForDownload:download];
    if (!jobId) { completionHandler(nil); return; }
    NSString *ext = [self extensionForJob:jobId];
    NSString *filename = [NSString stringWithFormat:@"%@.%@", jobId, ext.length ? ext : @"mp4"];
    NSString *destPath = [[self privateDownloadDirectory] stringByAppendingPathComponent:filename];
    if ([NSFileManager.defaultManager fileExistsAtPath:destPath]) {
        [NSFileManager.defaultManager removeItemAtPath:destPath error:nil];
    }
    long long expected = response.expectedContentLength;
    [self localPushLog:[NSString stringWithFormat:@"dl: wkdownload dest id=%@ expected=%lld name=%@", jobId, expected, suggestedFilename ?: @""]];
    completionHandler([NSURL fileURLWithPath:destPath]);
}

- (void)downloadDidFinish:(WKDownload *)download {
    NSString *jobId = [self vd_jobIdForDownload:download];
    if (!jobId) return;
    NSString *ext = [self extensionForJob:jobId];
    NSString *destPath = [[self privateDownloadDirectory] stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", jobId, ext.length ? ext : @"mp4"]];
    unsigned long long fileSize = 0;
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:destPath error:nil];
    fileSize = [attrs fileSize];
    [self localPushLog:[NSString stringWithFormat:@"dl: wkdownload complete id=%@ bytes=%llu", jobId, fileSize]];
    [self vd_cleanupWKDownload:download jobId:jobId];
    [self clearJobTracking:jobId];
    [self sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"complete", @"filePath": destPath, @"receivedBytes": @(fileSize), @"totalBytes": @(fileSize) } }];
    [self sendStorageInfo];
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)resumeData {
    NSString *jobId = [self vd_jobIdForDownload:download];
    if (!jobId) return;
    [self localPushLog:[NSString stringWithFormat:@"dl: wkdownload failed id=%@ err=%@", jobId, error.localizedDescription ?: @"unknown"]];
    [self vd_cleanupWKDownload:download jobId:jobId];
    [self clearJobTracking:jobId];
    [self sendToChrome:@{ @"source": @"vd-native", @"type": @"download-progress", @"payload": @{ @"id": jobId, @"status": @"error", @"error": error.localizedDescription ?: @"Download failed" } }];
}



#pragma mark - YouTube direct resolve (ANDROID_VR/TVHTML5)

- (void)resolveYouTubeURL:(NSString *)urlStr requestId:(NSString *)requestId {
    if (!requestId.length) return;
    NSString *videoId = [self videoIDFromURLString:urlStr];
    if (!videoId.length) {
        [self sendToChrome:@{ @"source": @"vd-native", @"type": @"resolveyt-result", @"payload": @{ @"id": requestId, @"ok": @NO } }];
        return;
    }
    NSArray *clients = @[
        @{ @"name": @"ANDROID_VR", @"version": @"1.60.19", @"xname": @"28", @"ua": @"com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; Quest 3 Build/SQ3A.220605.009.A1) gzip", @"extra": @{ @"androidSdkVersion": @34 } },
        @{ @"name": @"TVHTML5_SIMPLY_EMBEDDED_PLAYER", @"version": @"2.0", @"xname": @"85", @"ua": @"Mozilla/5.0", @"extra": @{} }
    ];
    __block NSInteger pending = (NSInteger)clients.count;
    __block BOOL done = NO;
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *c in clients) {
        NSMutableDictionary *client = [@{ @"clientName": c[@"name"], @"clientVersion": c[@"version"], @"hl": @"en", @"gl": @"US" } mutableCopy];
        [client addEntriesFromDictionary:c[@"extra"]];
        NSDictionary *body = @{ @"context": @{ @"client": client }, @"videoId": videoId, @"contentCheckOk": @YES, @"racyCheckOk": @YES, @"contentPlaybackContext": @{ @"html5Preference": @"HTML5_PREF_WANTS" } };
        NSData *postData = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        if (!postData) { pending--; continue; }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kVDPlayerEndpoint]];
        req.HTTPMethod = @"POST"; req.HTTPBody = postData;
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [req setValue:c[@"ua"] forHTTPHeaderField:@"User-Agent"];
        [req setValue:c[@"xname"] forHTTPHeaderField:@"X-Youtube-Client-Name"];
        [req setValue:c[@"version"] forHTTPHeaderField:@"X-Youtube-Client-Version"];
        [req setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];
        [req setValue:[NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@", videoId] forHTTPHeaderField:@"Referer"];
        [req setTimeoutInterval:20];
        NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            __strong typeof(self) self2 = weakSelf;
            if (!self2) return;
            NSString *found = nil;
            NSString *status = nil;
            if (!done && data && !err) {
                NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                if ([json isKindOfClass:NSDictionary.class]) {
                    id ps = [json[@"playabilityStatus"] isKindOfClass:NSDictionary.class] ? json[@"playabilityStatus"][@"status"] : nil;
                    if ([ps isKindOfClass:NSString.class]) status = ps;
                    NSDictionary *sd = [json[@"streamingData"] isKindOfClass:NSDictionary.class] ? json[@"streamingData"] : nil;
                    NSArray *fmts = [sd[@"formats"] isKindOfClass:NSArray.class] ? sd[@"formats"] : @[];
                    NSArray *af = [sd[@"adaptiveFormats"] isKindOfClass:NSArray.class] ? sd[@"adaptiveFormats"] : @[];
                    for (NSDictionary *f in [fmts arrayByAddingObjectsFromArray:af]) {
                        if (![f isKindOfClass:NSDictionary.class]) continue;
                        NSString *u = [f[@"url"] isKindOfClass:NSString.class] ? f[@"url"] : nil;
                        NSString *cipher = ([f[@"signatureCipher"] isKindOfClass:NSString.class] ? f[@"signatureCipher"] : ([f[@"cipher"] isKindOfClass:NSString.class] ? f[@"cipher"] : nil));
                        if (u.length && !cipher.length && [u hasPrefix:@"http"]) { found = u; break; }
                    }
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (done) return;
                if (found.length) {
                    done = YES;
                    [self2 localPushLog:[NSString stringWithFormat:@"resolveYT: ok client=%@ status=%@", c[@"name"], status ?: @"(nil)"]];
                    [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"resolveyt-result", @"payload": @{ @"id": requestId, @"ok": @YES, @"url": found, @"client": c[@"name"] } }];
                    return;
                }
                pending--;
                [self2 localPushLog:[NSString stringWithFormat:@"resolveYT: miss client=%@ status=%@", c[@"name"], status ?: (err ? err.localizedDescription : @"(nil)")]];
                if (pending <= 0 && !done) {
                    done = YES;
                    [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"resolveyt-result", @"payload": @{ @"id": requestId, @"ok": @NO } }];
                }
            });
        }];
        [task resume];
    }
}

#pragma mark - Cookies export (for backend yt-dlp)

- (void)exportCookiesForRequest:(NSString *)requestId {
    if (!requestId.length) return;
    __weak typeof(self) weakSelf = self;
    WKHTTPCookieStore *store = WKWebsiteDataStore.defaultDataStore.httpCookieStore;
    [store getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
        __strong typeof(self) self2 = weakSelf;
        if (!self2) return;
        NSMutableString *jar = [NSMutableString stringWithString:@"# Netscape HTTP Cookie File\n"];
        for (NSHTTPCookie *c in cookies) {
            if (!c.name.length) continue;
            NSString *domain = c.domain ?: @"";
            // keep youtube/google cookies
            if (!([domain containsString:@"youtube"] || [domain containsString:@"googlevideo"] || [domain containsString:@"google."] || [domain containsString:@"google.com"])) continue;
            NSString *flag = [domain hasPrefix:@"."] ? @"TRUE" : @"FALSE";
            NSString *path = c.path.length ? c.path : @"/";
            NSString *secure = c.isSecure ? @"TRUE" : @"FALSE";
            long long exp = c.expiresDate ? (long long)[c.expiresDate timeIntervalSince1970] : 0;
            NSString *val = c.value ?: @"";
            [jar appendFormat:@"%@\t%@\t%@\t%@\t%lld\t%@\t%@\n", domain, flag, path, secure, exp, c.name, val];
        }
        [self2 sendToChrome:@{ @"source": @"vd-native", @"type": @"cookies-result", @"payload": @{ @"id": requestId, @"ok": @YES, @"cookies": jar } }];
    }];
}

#pragma mark - Share & Export (Q042, Q070)

- (void)shareFileAtPath:(NSString *)path {
    if (!path.length || ![NSFileManager.defaultManager fileExistsAtPath:path]) return;
    NSURL *fileURL = [NSURL fileURLWithPath:path];
    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:nil];
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        activity.popoverPresentationController.sourceView = self.view;
        activity.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width/2, self.view.bounds.size.height/2, 1, 1);
    }
    [self presentViewController:activity animated:YES completion:nil];
}

- (void)exportAllFiles {
    NSString *dir = [self privateDownloadDirectory];
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *file in files) {
        [items addObject:[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:file]]];
    }
    if (items.count == 0) return;
    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:items applicationActivities:nil];
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        activity.popoverPresentationController.sourceView = self.view;
        activity.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width/2, self.view.bounds.size.height/2, 1, 1);
    }
    [self presentViewController:activity animated:YES completion:nil];
}

#pragma mark - Clear Browsing Data (Q055)

- (void)clearBrowsingData {
    NSSet *dataTypes = [WKWebsiteDataStore allWebsiteDataTypes];
    NSDate *dateFrom = [NSDate dateWithTimeIntervalSince1970:0];
    [[WKWebsiteDataStore defaultDataStore] removeDataOfTypes:dataTypes modifiedSince:dateFrom completionHandler:^{
        NSLog(@"Browsing data cleared successfully.");
    }];
}

#pragma mark - On-device debug console

- (void)setupDebugConsole {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.frame = CGRectMake(self.view.bounds.size.width - 62, self.view.bounds.size.height - 140, 52, 34);
    btn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    btn.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.88];
    btn.layer.cornerRadius = 10;
    btn.layer.borderWidth = 1;
    btn.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    [btn setTitle:@"DBG" forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithRed:0.6 green:1.0 blue:0.6 alpha:1] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightBold];
    [btn addTarget:self action:@selector(toggleDebugConsole) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:btn];
    self.debugToggleBtn = btn;

    CGFloat h = self.view.bounds.size.height * 0.45;
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(10, self.view.bounds.size.height - h - 10, self.view.bounds.size.width - 20, h)];
    panel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    panel.backgroundColor = [UIColor colorWithWhite:0.04 alpha:0.94];
    panel.layer.cornerRadius = 14;
    panel.layer.borderWidth = 1;
    panel.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
    panel.hidden = YES;
    [self.view addSubview:panel];
    self.debugPanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 10, 200, 20)];
    title.text = @"DEBUG TERMINAL";
    title.textColor = [UIColor colorWithRed:0.7 green:1.0 blue:0.7 alpha:1];
    title.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightBold];
    [panel addSubview:title];

    UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    copyBtn.frame = CGRectMake(panel.bounds.size.width - 150, 6, 60, 28);
    copyBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [copyBtn setTitle:@"Copy" forState:UIControlStateNormal];
    [copyBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    copyBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [copyBtn addTarget:self action:@selector(copyDebugConsole) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:copyBtn];

    UIButton *clearBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    clearBtn.frame = CGRectMake(panel.bounds.size.width - 86, 6, 60, 28);
    clearBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [clearBtn setTitle:@"Clear" forState:UIControlStateNormal];
    [clearBtn setTitleColor:[UIColor colorWithRed:1 green:0.7 blue:0.7 alpha:1] forState:UIControlStateNormal];
    clearBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [clearBtn addTarget:self action:@selector(clearDebugConsole) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:clearBtn];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(10, 36, panel.bounds.size.width - 20, panel.bounds.size.height - 46)];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.editable = NO;
    tv.selectable = YES;
    tv.backgroundColor = [UIColor clearColor];
    tv.textColor = [UIColor colorWithRed:0.78 green:1.0 blue:0.78 alpha:1];
    tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    tv.text = @"(no logs yet)\n";
    [panel addSubview:tv];
    self.debugTextView = tv;

    [self localPushLog:[NSString stringWithFormat:@"debug console ready  deviceIP=%@", [self localDeviceIP]]];
}

- (void)toggleDebugConsole {
    self.debugVisible = !self.debugVisible;
    self.debugPanel.hidden = !self.debugVisible;
    if (self.debugVisible) {
        [self.view bringSubviewToFront:self.debugPanel];
        [self.view bringSubviewToFront:self.debugToggleBtn];
        [self refreshDebugConsole];
    }
}

- (void)refreshDebugConsole {
    if (!self.debugTextView) return;
    NSString *text = [self.nativeLogs componentsJoinedByString:@"\n"];
    if (text.length == 0) text = @"(no logs yet)";
    self.debugTextView.text = text;
    if (self.debugVisible) {
        NSRange bottom = NSMakeRange(self.debugTextView.text.length > 0 ? self.debugTextView.text.length - 1 : 0, 1);
        [self.debugTextView scrollRangeToVisible:bottom];
    }
}

- (void)copyDebugConsole {
    UIPasteboard.generalPasteboard.string = self.debugTextView.text ?: @"";
    [self localPushLog:@"debug: logs copied to clipboard"];
}

- (void)clearDebugConsole {
    [self.nativeLogs removeAllObjects];
    [self refreshDebugConsole];
}

#pragma mark - In-app local debug API (loopback server for the PC-side client)

- (void)startLocalAPI {
    if (self.localServerFd > 0) return;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { [self localPushLog:[NSString stringWithFormat:@"api: socket() failed errno=%d", errno]]; return; }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    // Bind on all interfaces so the PC can reach the API over Wi-Fi/LAN (the
    // device's IP). Loopback-only would make it unreachable from the PC.
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)kVDLocalAPIPort);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        [self localPushLog:[NSString stringWithFormat:@"api: bind :%ld failed errno=%d", (long)kVDLocalAPIPort, errno]];
        close(fd);
        return;
    }
    if (listen(fd, 8) < 0) {
        [self localPushLog:[NSString stringWithFormat:@"api: listen failed errno=%d", errno]];
        close(fd);
        return;
    }
    struct timeval tv;
    tv.tv_sec = 0;
    tv.tv_usec = 500000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    self.localServerFd = fd;
    self.localServerStopped = NO;
    if (!self.nativeLogs) self.nativeLogs = [NSMutableArray array];
    [self localPushLog:[NSString stringWithFormat:@"api: listening on 0.0.0.0:%ld  deviceIP=%@", (long)kVDLocalAPIPort, [self localDeviceIP]]];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        while (YES) {
            int client = accept(self.localServerFd, NULL, NULL);
            if (client < 0) {
                if (self.localServerStopped) break;
                continue;
            }
            BOOL shouldClose = [self localServeClientFd:client];
            if (shouldClose) close(client);
        }
    });
}

- (void)stopLocalAPI {
    self.localServerStopped = YES;
    int fd = self.localServerFd;
    self.localServerFd = -1;
    if (fd >= 0) close(fd);
}

- (BOOL)localServeClientFd:(int)clientFd {
    NSMutableData *buf = [NSMutableData dataWithCapacity:1024];
    BOOL settled = NO;
    while (!settled) {
        char tmp[4096];
        ssize_t n = recv(clientFd, tmp, sizeof(tmp), 0);
        if (n <= 0) break;
        [buf appendBytes:tmp length:(NSUInteger)n];
        NSString *s = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
        if (!s) break;
        NSString *crlf = [NSString stringWithFormat:@"%c%c", (unichar)13, (unichar)10];
        NSRange sep = [s rangeOfString:[crlf stringByAppendingString:crlf]];
        if (sep.location == NSNotFound) continue;
        NSUInteger headerEnd = sep.location + sep.length;
        NSString *head = [s substringToIndex:headerEnd];
        NSArray *lines = [head componentsSeparatedByString:crlf];
        NSString *requestLine = lines[0];
        NSArray *tokens = [requestLine componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *method = tokens.count > 0 ? tokens[0] : @"";
        NSString *path = tokens.count > 1 ? tokens[1] : @"";
        [self localPushLog:[NSString stringWithFormat:@"api: %@ %@", method, path]];
        NSUInteger contentLength = 0;
        for (NSUInteger i = 1; i < lines.count; i++) {
            NSString *line = lines[i];
            if (line.length == 0) break;
            NSRange colon = [line rangeOfString:@":"];
            if (colon.location == NSNotFound) continue;
            NSString *key = [[line substringToIndex:colon.location] lowercaseString];
            if (![key isEqualToString:@"content-length"]) continue;
            NSString *val = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            contentLength = [(NSNumber *)@([val integerValue]) unsignedIntegerValue];
        }
        if (buf.length < headerEnd + contentLength) continue;
        NSData *bodyData = contentLength > 0 ? [buf subdataWithRange:NSMakeRange(headerEnd, contentLength)] : nil;
        NSString *bodyStr = bodyData ? [[NSString alloc] initWithData:bodyData encoding:NSUTF8StringEncoding] : nil;
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/eval"]) {
            self.localEvalFd = clientFd;
        }
        NSDictionary *resp = [self localHandleMethod:method path:path body:bodyStr];
        if (!resp) return NO;
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:resp[@"json"] options:0 error:NULL];
        [self localWriteResponse:clientFd status:resp[@"status"] body:jsonData];
        settled = YES;
    }
    return YES;
}

- (void)localWriteResponse:(int)fd status:(NSString *)status body:(NSData *)body {
    NSMutableString *r = [NSMutableString string];
    NSString *crlf = [NSString stringWithFormat:@"%c%c", (unichar)13, (unichar)10];
    [r appendString:[NSString stringWithFormat:@"HTTP/1.1 %@", status]];
    [r appendString:crlf];
    [r appendString:@"Content-Type: application/json"];
    [r appendString:crlf];
    [r appendString:[NSString stringWithFormat:@"Content-Length: %lu", (unsigned long)body.length]];
    [r appendString:crlf];
    [r appendString:@"Connection: close"];
    [r appendString:crlf];
    [r appendString:crlf];
    if (body.length > 0) {
        NSString *bodyStr = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
        if (bodyStr.length > 0) [r appendString:bodyStr];
    }
    NSData *d = [r dataUsingEncoding:NSUTF8StringEncoding];
    if (d.length > 0) write(fd, d.bytes, (size_t)d.length);
}

- (NSString *)localDeviceIP {
    struct ifaddrs *interfaces = NULL;
    NSString *result = @"(unknown)";
    if (getifaddrs(&interfaces) == 0) {
        struct ifaddrs *temp = interfaces;
        while (temp != NULL) {
            if (temp->ifa_addr && temp->ifa_addr->sa_family == AF_INET) {
                NSString *name = [NSString stringWithUTF8String:temp->ifa_name];
                if ([name isEqualToString:@"en0"]) {
                    char buf[INET_ADDRSTRLEN];
                    struct sockaddr_in *a = (struct sockaddr_in *)temp->ifa_addr;
                    if (inet_ntop(AF_INET, &a->sin_addr, buf, sizeof(buf))) {
                        result = [NSString stringWithUTF8String:buf];
                    }
                }
            }
            temp = temp->ifa_next;
        }
        freeifaddrs(interfaces);
    }
    return result;
}

- (NSDictionary *)localStateJSON {
    WKWebView *web = [self activeTab];
    NSArray *cap = self.capturedPlaybackURLs ?: @[];
    NSArray *tail = cap.count > 10 ? [cap subarrayWithRange:NSMakeRange(cap.count - 10, 10)] : cap;
    return @{
        @"ok": @YES,
        @"deviceIP": [self localDeviceIP],
        @"tabCount": [NSNumber numberWithInteger:[self.tabs count]],
        @"activeTabIndex": [NSNumber numberWithInteger:self.activeTabIndex],
        @"activeTabUrl": web.URL.absoluteString ?: @"",
        @"extractReady": [NSNumber numberWithBool:self.extractReady],
        @"analyzeVia": self.analyzeVia ?: @"",
        @"captureCount": @(cap.count),
        @"captures": tail,
        @"logs": self.nativeLogs ?: [NSArray array]
    };
}

- (void)localPushLog:(NSString *)msg {
    if (msg.length > 600) msg = [msg substringToIndex:600];
    if (msg.length == 0) return;
    void (^work)(void) = ^{
        if (!self.nativeLogs) self.nativeLogs = [NSMutableArray array];
        NSString *line = [NSString stringWithFormat:@"[%@] %@", [NSDateFormatter localizedStringFromDate:[NSDate date] dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle], msg];
        [self.nativeLogs addObject:line];
        if (self.nativeLogs.count > 300) [self.nativeLogs removeObjectAtIndex:0];
        NSLog(@"[vd] %@", msg);
        [self refreshDebugConsole];
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

- (NSDictionary *)localHandleMethod:(NSString *)method path:(NSString *)path body:(NSString *)body {
    if ([method isEqualToString:@"GET"]) {
        if ([path isEqualToString:@"/state"]) {
            return @{ @"status": @"200 OK", @"json": [self localStateJSON] };
        }
        if ([path isEqualToString:@"/logs"]) {
            return @{
                @"status": @"200 OK",
                @"json": @{ @"logs": self.nativeLogs ?: [NSArray array] }
            };
        }
        return @{ @"status": @"404 Not Found", @"json": @{ @"error": @"not_found" } };
    }
    if ([method isEqualToString:@"POST"]) {
        if ([path isEqualToString:@"/log"]) {
            if (body.length) [self localPushLog:body];
            return @{ @"status": @"200 OK", @"json": @{ @"ok": @YES } };
        }
        if ([path isEqualToString:@"/eval"]) {
            NSString *code = nil;
            if (body.length) {
                NSData *bd = [body dataUsingEncoding:NSUTF8StringEncoding];
                if (bd) {
                    id parsed = [NSJSONSerialization JSONObjectWithData:bd options:0 error:NULL];
                    if ([parsed isKindOfClass:NSDictionary.class]) code = parsed[@"js"];
                }
            }
            [self localEvalInWebView:[self activeTab] code:code];
            return nil;
        }
        if ([path isEqualToString:@"/navigate"]) {
            if (body.length) {
                NSData *bd = [body dataUsingEncoding:NSUTF8StringEncoding];
                if (bd) {
                    id parsed = [NSJSONSerialization JSONObjectWithData:bd options:0 error:NULL];
                    if ([parsed isKindOfClass:NSDictionary.class]) {
                        NSString *url = parsed[@"url"];
                        if ([url isKindOfClass:NSString.class] && [url length]) {
                            NSURL *u = [NSURL URLWithString:url];
                            if (u) {
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    [[self activeTab] loadRequest:[NSURLRequest requestWithURL:u]];
                                });
                            }
                        }
                    }
                }
            }
            return @{ @"status": @"200 OK", @"json": @{ @"ok": @YES } };
        }
    }
    return @{ @"status": @"404 Not Found", @"json": @{ @"error": @"not_found" } };
}

- (void)localEvalInWebView:(WKWebView *)web code:(NSString *)code {
    NSString *evalScript = @"const fn = (src) => eval(src); return await fn(code);";
    NSString *codeArg = code ? code : @"";
    if (!web) {
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:@{@"ok": @NO, @"error": @"no_active_tab"} options:0 error:NULL];
        [self localWriteResponse:self.localEvalFd status:@"200 OK" body:jsonData];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [web callAsyncJavaScript:evalScript
               arguments:@{@"code": codeArg}
                 inFrame:nil
           inContentWorld:WKContentWorld.pageWorld
        completionHandler:^(id result, NSError *error) {
            __strong typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            (void)error;
            NSMutableDictionary *json = [NSMutableDictionary dictionary];
            json[@"ok"] = @YES;
            id val = result;
            if (!val) val = [NSNull null];
            json[@"result"] = val;
            NSData *jsonData = [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL];
            [strongSelf localWriteResponse:strongSelf.localEvalFd status:@"200 OK" body:jsonData];
        }];
}

#pragma mark - chrome -> native

- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.name isEqualToString:kVDHandler]) return;
    NSDictionary *body = [message.body isKindOfClass:NSDictionary.class] ? message.body : nil;
    NSString *type = [body[@"type"] isKindOfClass:NSString.class] ? body[@"type"] : nil;
    NSDictionary *payload = [body[@"payload"] isKindOfClass:NSDictionary.class] ? body[@"payload"] : nil;

    if ([type isEqualToString:@"detect"]) {
        WKWebView *sender = message.webView;
        if (sender && sender == [self activeTab]) {
            [self forwardDetection:body fromWebView:sender];
        }
        return;
    }

    if ([type isEqualToString:@"playbackCapture"]) {
        NSString *u = [payload[@"url"] isKindOfClass:NSString.class] ? payload[@"url"] : nil;
        NSString *m = [payload[@"method"] isKindOfClass:NSString.class] ? payload[@"method"] : @"GET";
        if (u.length && [u containsString:@"googlevideo.com/videoplayback"]) {
            NSDictionary *entry = @{ @"url": u, @"method": m, @"ts": @([[NSDate date] timeIntervalSince1970]) };
            [self.capturedPlaybackURLs addObject:entry];
            if (self.capturedPlaybackURLs.count > 40) [self.capturedPlaybackURLs removeObjectsInRange:NSMakeRange(0, self.capturedPlaybackURLs.count - 40)];
            if ([m.uppercaseString isEqualToString:@"POST"] || self.capturedPlaybackURLs.count < 6) {
                [self localPushLog:[NSString stringWithFormat:@"cap: %@ %@", m, [u substringToIndex:MIN((NSUInteger)140, u.length)]]];
            }
        }
        return;
    }

    if ([type isEqualToString:@"analyze"]) {
        // The shipped app has NO HTTP server, so the chrome's /api/analyze
        // fetch never resolves on device. The shell does the fetch (no CORS
        // from native code) and hands the player data back to the UI's
        // TypeScript extractor.
        NSString *reqId = [payload[@"id"] isKindOfClass:NSString.class] ? payload[@"id"] : nil;
        NSString *urlStr = [payload[@"url"] isKindOfClass:NSString.class] ? payload[@"url"] : nil;
        if (reqId && urlStr) [self analyzeURLString:urlStr requestId:reqId];
        else if (reqId) [self sendAnalyzeResult:reqId ok:NO videoDetails:nil streamingData:nil status:nil];
        return;
    }

    if ([type isEqualToString:@"getCookies"]) {
        NSString *reqId = [payload[@"id"] isKindOfClass:NSString.class] ? payload[@"id"] : nil;
        [self exportCookiesForRequest:reqId];
        return;
    }

    if ([type isEqualToString:@"resolveYouTube"]) {
        NSString *reqId = [payload[@"id"] isKindOfClass:NSString.class] ? payload[@"id"] : nil;
        NSString *urlStr = [payload[@"url"] isKindOfClass:NSString.class] ? payload[@"url"] : nil;
        [self resolveYouTubeURL:urlStr requestId:reqId];
        return;
    }

    if ([type isEqualToString:@"navigate"]) {
        NSString *url = payload[@"url"];
        if ([url isKindOfClass:NSString.class] && url.length) {
            NSURL *parsed = [NSURL URLWithString:url];
            if (!parsed) {
                // NSURL rejects raw spaces / non-ASCII â€” percent-encode the
                // illegal bytes (leaving the RFC3986 set intact) and retry,
                // so a sloppy URL never turns into a silently dropped search.
                static NSCharacterSet *urlLegal;
                static dispatch_once_t urlOnce;
                dispatch_once(&urlOnce, ^{
                    urlLegal = [NSCharacterSet characterSetWithCharactersInString:
                        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
                        @"-._~:/?#[]@!$&'()*+,;=%"];
                });
                NSString *encoded = [url stringByAddingPercentEncodingWithAllowedCharacters:urlLegal];
                parsed = encoded ? [NSURL URLWithString:encoded] : nil;
            }
            if (parsed) {
                [[self activeTab] loadRequest:[NSURLRequest requestWithURL:parsed]];
            } else {
                NSLog(@"[vd] navigate dropped (unparseable URL): %@", url);
            }
        }
    } else if ([type isEqualToString:@"back"] || [type isEqualToString:@"goBack"]) {
        [[self activeTab] goBack];
    } else if ([type isEqualToString:@"forward"] || [type isEqualToString:@"goForward"]) {
        [[self activeTab] goForward];
    } else if ([type isEqualToString:@"reload"]) {
        [[self activeTab] reload];
    } else if ([type isEqualToString:@"pull-refresh"]) {
        // Browsing page pulled down at its top â€” let the chrome run its
        // refresh flow (spinner + reload), same as the Expo shell.
        if (message.webView == [self activeTab]) {
            [self sendToChrome:@{ @"source": @"vd-native", @"type": @"pullRefresh", @"payload": @{} }];
        }
    } else if ([type isEqualToString:@"interact"]) {
        // Touch inside the active page tucks the native nav rail (throttled
        // in Sniffer.js); the > handle slides it back out.
        if (message.webView == [self activeTab]) {
            [self hideRail];
        }
    } else if ([type isEqualToString:@"rail"]) {
        // Rail state push from the chrome (screen + badges).
        [self applyRailState:payload];
    } else if ([type isEqualToString:@"browserPane"]) {
        [self applyBrowserPane:payload];
    } else if ([type isEqualToString:@"newTab"]) {
        NSString *url = payload[@"url"];
        [self addTabWithURL:url];
    } else if ([type isEqualToString:@"closeTab"]) {
        NSNumber *index = [payload[@"index"] isKindOfClass:NSNumber.class] ? payload[@"index"] : nil;
        [self closeTabAtIndex:index ? index.integerValue : self.activeTabIndex];
    } else if ([type isEqualToString:@"syncTabs"]) {
        // The chrome's tab list is the source of truth (ids, order, active).
        [self applySyncTabs:payload];
    } else if ([type isEqualToString:@"switchTab"]) {
        NSNumber *index = [payload[@"index"] isKindOfClass:NSNumber.class] ? payload[@"index"] : nil;
        if (index) [self selectTabAtIndex:index.integerValue];
    } else if ([type isEqualToString:@"startDownload"]) {
        NSString *u = [payload[@"url"] isKindOfClass:NSString.class] ? payload[@"url"] : @"";
        [self localPushLog:[NSString stringWithFormat:@"dl: start id=%@ ext=%@ url=%@", payload[@"id"] ?: @"?", payload[@"ext"] ?: @"?", [u substringToIndex:MIN((NSUInteger)120, u.length)]]];
        [self startNativeDownloadWithID:payload[@"id"] urlString:payload[@"url"] title:payload[@"title"] ext:payload[@"ext"]];
    } else if ([type isEqualToString:@"pauseDownload"]) {
        [self pauseNativeDownloadWithID:payload[@"id"]];
    } else if ([type isEqualToString:@"resumeDownload"]) {
        [self resumeNativeDownloadWithID:payload[@"id"]];
    } else if ([type isEqualToString:@"cancelDownload"]) {
        [self cancelNativeDownloadWithID:payload[@"id"]];
    } else if ([type isEqualToString:@"removeDownload"]) {
        [self removeNativeDownloadWithID:payload[@"id"]];
    } else if ([type isEqualToString:@"useCellular"]) {
        // Cellular is always allowed (config.allowsCellularAccess = YES); the
        // action exists for future Wi-Fi-only gating â€” acknowledge no-op.
    } else if ([type isEqualToString:@"storageInfo"]) {
        [self sendStorageInfo];
    } else if ([type isEqualToString:@"shareFile"]) {
        [self shareFileAtPath:payload[@"filePath"]];
    } else if ([type isEqualToString:@"exportAll"]) {
        [self exportAllFiles];
    } else if ([type isEqualToString:@"clearBrowsingData"]) {
        [self clearBrowsingData];
    } else if ([type isEqualToString:@"log"]) {
        // Debug log push from the web UI (bridge.debugLog) or the PC-side client.
        NSString *msg = [payload[@"msg"] isKindOfClass:NSString.class] ? payload[@"msg"] : nil;
        [self localPushLog:msg];
    }
}

@end

