#import "QIQoderSSO.h"
#import "QIQoderWeb.h"
#import <WebKit/WebKit.h>

static NSString *const QISSOEntryURL =
    @"https://qoder.cn/sso/login/aliyun?oauth_callback=https%3A%2F%2Fqoder.cn%2Faccount%2Fusage";
static NSString *const QIUsageURL = @"https://qoder.cn/account/usage";
static NSTimeInterval const QISSOTimeout = 180;

static QIQoderSSO *QISSOCurrent = nil;

@interface QIQoderSSO () <WKNavigationDelegate, NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) WKWebView *web;
@property (nonatomic, copy) void (^completion)(BOOL ok, NSString *message);
@property (nonatomic, strong) NSTimer *timeout;
@property (nonatomic, assign) BOOL done;
@end

@implementation QIQoderSSO

+ (NSURL *)reloginURL { return [NSURL URLWithString:QISSOEntryURL]; }

+ (void)beginReloginWithCompletion:(void (^)(BOOL ok, NSString *message))completion {
    if (QISSOCurrent) {   // 已有窗口：置前，不叠窗
        [QISSOCurrent.window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        return;
    }
    QIQoderSSO *s = [QIQoderSSO new];
    QISSOCurrent = s;
    s.completion = completion;
    [s startWithURL:[NSURL URLWithString:QISSOEntryURL] injectSession:nil];
}

+ (void)probeHarvestWithSessionValue:(NSString *)value
                          completion:(void (^)(BOOL ok))completion {
    QIQoderSSO *s = [QIQoderSSO new];
    QISSOCurrent = s;
    s.completion = ^(BOOL ok, NSString *msg) { completion(ok); };
    [s startWithURL:[NSURL URLWithString:QIUsageURL] injectSession:value];
}

- (void)startWithURL:(NSURL *)url injectSession:(NSString *)sessionValue {
    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    cfg.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];  // 零凭据残留
    self.web = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 480, 640) configuration:cfg];
    self.web.navigationDelegate = self;

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 480, 640)
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Qoder 官网会话续期";
    self.window.contentView = self.web;
    self.window.delegate = self;
    self.window.releasedWhenClosed = NO;
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    self.timeout = [NSTimer scheduledTimerWithTimeInterval:QISSOTimeout
        target:self selector:@selector(onTimeout) userInfo:nil repeats:NO];

    void (^load)(void) = ^{ [self.web loadRequest:[NSURLRequest requestWithURL:url]]; };
    if (sessionValue.length) {
        NSHTTPCookie *c = [NSHTTPCookie cookieWithProperties:@{
            NSHTTPCookieName: @"qoder_session_cookie",
            NSHTTPCookieValue: sessionValue,
            NSHTTPCookieDomain: @".qoder.cn",
            NSHTTPCookiePath: @"/",
            NSHTTPCookieSecure: @"TRUE",
            NSHTTPCookieExpires: [NSDate dateWithTimeIntervalSinceNow:86400],
        }];
        [cfg.websiteDataStore.httpCookieStore setCookie:c completionHandler:load];
    } else {
        load();
    }
}

#pragma mark - 收割

/// 导航回 qoder 域（登录成功的 oauth_callback 落点）即尝试收割会话 Cookie。
- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    NSString *host = webView.URL.host ?: @"";
    NSString *path = webView.URL.path ?: @"";
    BOOL backOnQoder = ([host hasSuffix:@"qoder.cn"] || [host hasSuffix:@"qoder.com.cn"]) &&
                       ![path hasPrefix:@"/users/sign-in"] && ![path hasPrefix:@"/sso/"];
    if (!backOnQoder) return;   // 仍在阿里云登录页：等用户输入/滑块
    [self harvest];
}

- (void)harvest {
    __weak QIQoderSSO *weak = self;
    [self.web.configuration.websiteDataStore.httpCookieStore
        getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
        dispatch_async(dispatch_get_main_queue(), ^{
            QIQoderSSO *s = weak;
            if (!s || s.done) return;
            NSMutableArray *parts = [NSMutableArray array];
            NSDate *sessionExp = nil;
            BOOL hasSession = NO;
            for (NSHTTPCookie *c in cookies) {
                if (![c.domain containsString:@"qoder"]) continue;
                [parts addObject:[NSString stringWithFormat:@"%@=%@", c.name, c.value]];
                if ([c.name isEqualToString:@"qoder_session_cookie"]) {
                    hasSession = YES;
                    sessionExp = c.expiresDate;
                }
            }
            if (!hasSession) return;   // 登录尚未完成，等下一次导航
            [QIQoderWeb adoptSessionCookieHeader:[parts componentsJoinedByString:@"; "]
                                          expiry:sessionExp];
            [s finish:YES message:@"已收割新会话 · 看板自动恢复"];
        });
    }];
}

#pragma mark - 收尾

- (void)onTimeout { [self finish:NO message:@"续期窗口超时 · 登录完成后可手动刷新"]; }

- (void)windowWillClose:(NSNotification *)n {
    if (!self.done) [self finish:NO message:@"续期窗口已关闭"];
}

- (void)finish:(BOOL)ok message:(NSString *)message {
    if (self.done) return;
    self.done = YES;
    [self.timeout invalidate];
    self.timeout = nil;
    self.web.navigationDelegate = nil;
    [self.window close];
    QISSOCurrent = nil;
    void (^cb)(BOOL, NSString *) = self.completion;
    self.completion = nil;
    if (cb) cb(ok, message);
}

@end